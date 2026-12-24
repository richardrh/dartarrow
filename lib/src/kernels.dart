part of 'core.dart';

// Kernels that move values between Arrow buffers without boxing them:
// gathering rows, sort keys, hash keys and host conversion.

/// The integer of [width] bytes (at most 8) in slot [index]. A uint64 beyond
/// int64 comes back negative.
int _intAt(ByteData data, int index, int width, bool signed) => switch (width) {
  1 => signed ? data.getInt8(index) : data.getUint8(index),
  2 =>
    signed
        ? data.getInt16(index * 2, Endian.little)
        : data.getUint16(index * 2, Endian.little),
  4 =>
    signed
        ? data.getInt32(index * 4, Endian.little)
        : data.getUint32(index * 4, Endian.little),
  _ => data.getInt64(index * 8, Endian.little),
};

/// The floating-point value of [width] bytes in slot [index].
double _doubleAt(ByteData data, int index, int width) => switch (width) {
  2 => _halfToDouble(data.getUint16(index * 2, Endian.little)),
  4 => data.getFloat32(index * 4, Endian.little),
  _ => data.getFloat64(index * 8, Endian.little),
};

bool _bitAt(Uint8List bits, int i) => bits[i >> 3] & (1 << (i & 7)) != 0;

// ---------------------------------------------------------------- take

/// Selects logical positions of [array]; a null position yields null.
Array _takeArray(Array array, List<int?> indices) {
  final n = array.length;
  for (final i in indices) {
    if (i != null && (i < 0 || i >= n)) {
      throw RangeError('Index $i out of bounds');
    }
  }
  final type = array._storage;
  if (type is UnionType) return _takeUnion(array, type, indices);
  if (type is RunEndEncodedType) return _takeRunEndEncoded(array, indices);
  final (buffers, children) = type is NullType
      ? (const <Uint8List?>[], const <Array>[])
      : _gather(array, type, indices);
  return Array._(
    array.type,
    indices.length,
    0,
    List.unmodifiable(buffers.map((b) => b?.asUnmodifiableView())),
    List.unmodifiable(children),
    array.dictionary,
  );
}

/// Buffers and children of the rows of [array] at [indices], for the layouts
/// with a validity bitmap.
(List<Uint8List?>, List<Array>) _gather(
  Array array,
  DataType type,
  List<int?> indices,
) {
  final count = indices.length;
  final offset = array.offset;
  final validity = _gatherValidity(array, indices);
  bool valid(int k) => validity == null || _bitAt(validity, k);
  switch (type) {
    case StructType():
      return (
        [validity],
        [
          for (final child in array.children)
            _takeArray(child.slice(offset, array.length), indices),
        ],
      );
    case FixedSizeListType(:final size):
      return (
        [validity],
        [
          _takeArray(array.children.single, [
            for (final i in indices)
              for (var j = 0; j < size; j++)
                i == null ? null : (offset + i) * size + j,
          ]),
        ],
      );
    case ListType() || MapType():
      final starts = <int>[0];
      final sizes = <int>[];
      final rows = <int>[];
      for (var k = 0; k < count; k++) {
        if (valid(k)) {
          final (start, size) = _listRange(array, offset + indices[k]!);
          for (var j = start; j < start + size; j++) {
            rows.add(j);
          }
          sizes.add(size);
        } else {
          sizes.add(0);
        }
        starts.add(rows.length);
      }
      final child = _takeArray(array.children.single, rows);
      final width = _offsetSize(type);
      if (type is ListType && type.view) {
        starts.removeLast();
        return (
          [validity, _offsetsBytes(starts, width), _offsetsBytes(sizes, width)],
          [child],
        );
      }
      return ([validity, _offsetsBytes(starts, width)], [child]);
    case BooleanType():
      final source = array._physicalBuffers[1]!;
      final out = Uint8List((count + 7) ~/ 8);
      for (var k = 0; k < count; k++) {
        if (valid(k) && _bitAt(source, offset + indices[k]!)) {
          out[k >> 3] |= 1 << (k & 7);
        }
      }
      return ([validity, out], const []);
    case Utf8Type() || BinaryType() when _isView(type):
      return (_gatherViews(array, indices, validity), const []);
    case Utf8Type() || BinaryType():
      final width = _offsetSize(type);
      final from = array._data;
      int offsetAt(int i) => width == 4
          ? from.getInt32(i * 4, Endian.little)
          : from.getInt64(i * 8, Endian.little);
      final offsets = Uint8List((count + 1) * width);
      final to = ByteData.sublistView(offsets);
      var total = 0;
      for (var k = 0; k < count; k++) {
        if (valid(k)) {
          final i = offset + indices[k]!;
          total += offsetAt(i + 1) - offsetAt(i);
        }
        _setOffset(to, k + 1, width, total);
      }
      final source = array._physicalBuffers[2]!;
      final bytes = Uint8List(total);
      var position = 0;
      for (var k = 0; k < count; k++) {
        if (!valid(k)) continue;
        final i = offset + indices[k]!;
        final start = offsetAt(i);
        final end = position + offsetAt(i + 1) - start;
        bytes.setRange(position, end, source, start);
        position = end;
      }
      return ([validity, offsets, bytes], const []);
    default:
      return (
        [
          validity,
          _gatherFixed(
            array._physicalBuffers[1]!,
            offset,
            _byteWidth(type),
            indices,
          ),
        ],
        const [],
      );
  }
}

/// The bitmap of [array] at [indices], or null when no selected row is null.
Uint8List? _gatherValidity(Array array, List<int?> indices) {
  final bits = array._physicalBuffers[0];
  final out = Uint8List((indices.length + 7) ~/ 8);
  var nulls = false;
  for (var k = 0; k < indices.length; k++) {
    final i = indices[k];
    if (i != null && (bits == null || _bitAt(bits, array.offset + i))) {
      out[k >> 3] |= 1 << (k & 7);
    } else {
      nulls = true;
    }
  }
  return nulls ? out : null;
}

Uint8List _gatherFixed(
  Uint8List source,
  int offset,
  int width,
  List<int?> indices,
) {
  final out = Uint8List(indices.length * width);
  final from = ByteData.sublistView(source);
  final to = ByteData.sublistView(out);
  switch (width) {
    case 1:
      for (var k = 0; k < indices.length; k++) {
        final i = indices[k];
        if (i != null) out[k] = source[offset + i];
      }
    case 2:
      for (var k = 0; k < indices.length; k++) {
        final i = indices[k];
        if (i == null) continue;
        to.setUint16(k * 2, from.getUint16((offset + i) * 2));
      }
    case 4:
      for (var k = 0; k < indices.length; k++) {
        final i = indices[k];
        if (i == null) continue;
        to.setUint32(k * 4, from.getUint32((offset + i) * 4));
      }
    case 8:
      for (var k = 0; k < indices.length; k++) {
        final i = indices[k];
        if (i == null) continue;
        to.setInt64(k * 8, from.getInt64((offset + i) * 8));
      }
    default:
      for (var k = 0; k < indices.length; k++) {
        final i = indices[k];
        if (i == null) continue;
        out.setRange(k * width, (k + 1) * width, source, (offset + i) * width);
      }
  }
  return out;
}

/// String and binary views repacked into fresh data buffers of at most
/// 2 GiB, so that a small selection does not retain the source's data.
List<Uint8List?> _gatherViews(
  Array array,
  List<int?> indices,
  Uint8List? validity,
) {
  final source = array._physicalBuffers[1]!;
  final views = Uint8List(indices.length * 16);
  final data = ByteData.sublistView(views);
  final buffers = <Uint8List>[];
  var payload = BytesBuilder(copy: false);
  for (var k = 0; k < indices.length; k++) {
    if (validity != null && !_bitAt(validity, k)) continue;
    final i = array.offset + indices[k]!;
    views.setRange(k * 16, (k + 1) * 16, source, i * 16);
    final size = data.getInt32(k * 16, Endian.little);
    if (size <= 12) continue;
    if (payload.length + size > 0x7fffffff) {
      buffers.add(payload.takeBytes());
      payload = BytesBuilder(copy: false);
    }
    data.setInt32(k * 16 + 8, buffers.length, Endian.little);
    data.setInt32(k * 16 + 12, payload.length, Endian.little);
    payload.add(_viewBytes(array, i));
  }
  return [validity, views, ...buffers, payload.takeBytes()];
}

/// Union rows keep their type code even when the selected child is null; a
/// null index becomes a null of the first child.
Array _takeUnion(Array array, UnionType type, List<int?> indices) {
  final codes = Uint8List(indices.length);
  final sparse = type.mode == UnionMode.sparse;
  final offsets = <int>[];
  final positions = [for (final _ in type.fields) <int?>[]];
  for (var k = 0; k < indices.length; k++) {
    final i = indices[k];
    final (child, position) = i == null
        ? (0, null)
        : _unionSlot(array, type, array.offset + i);
    codes[k] = type.typeIds[child];
    if (!sparse) {
      offsets.add(positions[child].length);
      positions[child].add(position);
    }
  }
  return _owned(
    array.type,
    indices.length,
    [null, codes, if (!sparse) _offsetsBytes(offsets, 4)],
    [
      for (var c = 0; c < type.fields.length; c++)
        sparse
            ? _takeArray(
                array.children[c].slice(array.offset, array.length),
                indices,
              )
            : _takeArray(array.children[c], positions[c]),
    ],
  );
}

/// Re-encodes the selected values, merging equal neighbours into one run.
Array _takeRunEndEncoded(Array array, List<int?> indices) {
  if (!_hasNestedDictionary(array)) {
    return _encode(array.type, [
      for (final i in indices) i == null ? null : array._rawValue(i),
    ], null);
  }
  if (indices.isEmpty) return array.slice(0, 0);
  final none = indices.contains(null) ? _nullArray(array.type, 1) : null;
  return _concatArrays([
    for (final i in indices) i == null ? none! : array.slice(i, 1),
  ]);
}

// ---------------------------------------------------------------- sort

/// One sort key column. [classes] holds 0 for a value, 1 for NaN and 2 for
/// null; [compare] orders two rows of class 0.
sealed class _SortKey {
  _SortKey(this.classes);
  final Uint8List classes;
  int compare(int x, int y);
}

final class _IntKey extends _SortKey {
  _IntKey(super.classes, this.values);
  final Int64List values;
  @override
  int compare(int x, int y) {
    final a = values[x];
    final b = values[y];
    return a < b ? -1 : (a > b ? 1 : 0);
  }
}

final class _DoubleKey extends _SortKey {
  _DoubleKey(super.classes, this.values);
  final Float64List values;
  @override
  int compare(int x, int y) {
    final a = values[x];
    final b = values[y];
    return a < b ? -1 : (a > b ? 1 : 0);
  }
}

/// Byte ranges of one buffer. UTF-8 byte order is code point order.
final class _BytesKey extends _SortKey {
  _BytesKey(super.classes, this.bytes, this.starts, this.ends);
  final Uint8List bytes;
  final Int64List starts;
  final Int64List ends;
  @override
  int compare(int x, int y) {
    final a = starts[x];
    final b = starts[y];
    final m = ends[x] - a;
    final n = ends[y] - b;
    final shared = m < n ? m : n;
    for (var i = 0; i < shared; i++) {
      final d = bytes[a + i] - bytes[b + i];
      if (d != 0) return d;
    }
    return m - n;
  }
}

final class _ObjectKey<T extends Object> extends _SortKey {
  _ObjectKey(super.classes, this.values, this.order);
  final List<T?> values;
  final int Function(T, T) order;
  @override
  int compare(int x, int y) => order(values[x]!, values[y]!);
}

int _compareBytes(Uint8List x, Uint8List y) {
  final n = math.min(x.length, y.length);
  for (var i = 0; i < n; i++) {
    if (x[i] != y[i]) return x[i] - y[i];
  }
  return x.length - y.length;
}

/// Sort keys for [column]; structs expand to their fields (parent nulls
/// applied), dictionaries sort by their decoded values.
List<_SortKey> _sortKeys(Array column) {
  final type = column._storage;
  if (type is DictionaryType) return _sortKeys(_dictionaryDecode(column));
  if (type is StructType) {
    return [for (final field in _flattenStruct(column)) ..._sortKeys(field)];
  }
  final n = column.length;
  final offset = column.offset;
  final classes = Uint8List(n);
  if (type is NullType) {
    classes.fillRange(0, n, 2);
    return [_IntKey(classes, Int64List(0))];
  }
  final sortable =
      type is BooleanType ||
      type is IntegerType ||
      type is FloatingType ||
      type is DecimalType ||
      type is DateType ||
      type is TimeType ||
      type is TimestampType ||
      type is DurationType ||
      type is Utf8Type ||
      type is BinaryType ||
      type is FixedSizeBinaryType;
  if (!sortable) throw _noKernel('array_sort_indices', [column.type]);
  final bits = column._physicalBuffers[0];
  if (bits != null) {
    for (var i = 0; i < n; i++) {
      if (!_bitAt(bits, offset + i)) classes[i] = 2;
    }
  }
  if (type is BooleanType) {
    final source = column._physicalBuffers[1]!;
    final values = Int64List(n);
    for (var i = 0; i < n; i++) {
      if (_bitAt(source, offset + i)) values[i] = 1;
    }
    return [_IntKey(classes, values)];
  }
  if ((type is Utf8Type || type is BinaryType) && _isView(type)) {
    return [
      _ObjectKey<Uint8List>(classes, [
        for (var i = 0; i < n; i++)
          classes[i] == 0 ? _viewBytes(column, offset + i) : null,
      ], _compareBytes),
    ];
  }
  if (type is Utf8Type || type is BinaryType || type is FixedSizeBinaryType) {
    final starts = Int64List(n);
    final ends = Int64List(n);
    final fixed = type is FixedSizeBinaryType ? type.byteWidth : null;
    for (var i = 0; i < n; i++) {
      final slot = offset + i;
      starts[i] = fixed == null ? column._offsetAt(slot) : slot * fixed;
      ends[i] = fixed == null ? column._offsetAt(slot + 1) : starts[i] + fixed;
    }
    final bytes = column._physicalBuffers[fixed == null ? 2 : 1]!;
    return [_BytesKey(classes, bytes, starts, ends)];
  }
  final data = column._data;
  final width = _byteWidth(type);
  if (type is FloatingType) {
    final values = Float64List(n);
    for (var i = 0; i < n; i++) {
      final value = _doubleAt(data, offset + i, width);
      values[i] = value;
      if (value.isNaN && classes[i] == 0) classes[i] = 1;
    }
    return [_DoubleKey(classes, values)];
  }
  final signed = type is! IntegerType || type.signed;
  if (width > 8) {
    return [
      _ObjectKey<BigInt>(classes, [
        for (var i = 0; i < n; i++)
          classes[i] == 0
              ? _readInteger(data, (offset + i) * width, width, signed)
              : null,
      ], (a, b) => a.compareTo(b)),
    ];
  }
  // Flipping the top bit maps uint64 order onto int64 order.
  final flip = !signed && width == 8 ? 1 << 63 : 0;
  final values = Int64List(n);
  for (var i = 0; i < n; i++) {
    values[i] = _intAt(data, offset + i, width, signed) ^ flip;
  }
  return [_IntKey(classes, values)];
}

/// Stable lexicographic order of [length] rows over [keys], each with its
/// own [descending] and [nullsAtStart] flag.
List<int> _sortOrder(
  int length,
  List<_SortKey> keys,
  List<bool> descending,
  List<bool> nullsAtStart,
) {
  if (keys.length == 1) {
    final key = keys.single;
    final groups = [<int>[], <int>[], <int>[]];
    for (var i = 0; i < length; i++) {
      groups[key.classes[i]].add(i);
    }
    final reverse = descending.single;
    groups[0].sort((x, y) {
      final r = reverse ? key.compare(y, x) : key.compare(x, y);
      return r != 0 ? r : x - y;
    });
    return [
      for (final group in nullsAtStart.single ? groups.reversed : groups)
        ...group,
    ];
  }
  final order = List<int>.generate(length, (i) => i);
  order.sort((x, y) {
    for (var k = 0; k < keys.length; k++) {
      final key = keys[k];
      final cx = key.classes[x];
      final cy = key.classes[y];
      if (cx != cy) return nullsAtStart[k] ? cy - cx : cx - cy;
      if (cx == 0) {
        final r = key.compare(x, y);
        if (r != 0) return descending[k] ? -r : r;
      }
    }
    return x - y;
  });
  return order;
}

// ------------------------------------------------------------- hashing

final Object _nullKey = Object();
final Object _nanKey = Object();

/// Hash key of a raw value: NaNs collapse, signed zeros stay distinct.
Object _hashKey(_Value? raw) => switch (raw) {
  null => _nullKey,
  _FloatingValue() when _floating(raw).isNaN => _nanKey,
  _ => raw,
};

/// Hash keys of the slots of [array]: equal exactly for the values that
/// `unique` treats as one, and [_nullKey] for nulls.
Object Function(int) _hashKeys(Array array) {
  final type = array._storage;
  final offset = array.offset;
  if (type is Utf8Type) {
    return (i) => array._isValid(i) ? _stringAt(array, offset + i) : _nullKey;
  }
  final primitive =
      type is IntegerType ||
      type is FloatingType ||
      type is DateType ||
      type is TimeType ||
      type is TimestampType ||
      type is DurationType;
  final width = primitive ? _byteWidth(type) : 0;
  if (!primitive || width > 8) return (i) => _hashKey(array._rawValue(i));
  final bits = array._physicalBuffers[0];
  final data = array._data;
  return (i) {
    final slot = offset + i;
    if (bits != null && !_bitAt(bits, slot)) return _nullKey;
    if (type is FloatingType && _doubleAt(data, slot, width).isNaN) {
      return _nanKey;
    }
    return _intAt(data, slot, width, true);
  };
}

// ---------------------------------------------------- host conversion

/// Physical slot [i] of a UTF-8 array of any layout.
String _stringAt(Array array, int i) => utf8.decode(
  _isView(array._storage)
      ? _viewBytes(array, i)
      : Uint8List.sublistView(
          array._physicalBuffers[2]!,
          array._offsetAt(i),
          array._offsetAt(i + 1),
        ),
);

/// `toDartList` for types whose values need no [Scalar], else null.
List<Object?>? _directDartList(Array array) {
  final type = array.type;
  final Object Function(int) read;
  switch (type) {
    case BooleanType():
      final source = array._physicalBuffers[1]!;
      read = (i) => _bitAt(source, i);
    case IntegerType(:final bitWidth, :final signed) when bitWidth <= 64:
      final data = array._data;
      final width = bitWidth ~/ 8;
      read = (i) {
        final value = _intAt(data, i, width, signed);
        return value < 0 && !signed ? BigInt.from(value).toUnsigned(64) : value;
      };
    case FloatingType(:final bitWidth):
      final data = array._data;
      final width = bitWidth ~/ 8;
      read = (i) => _doubleAt(data, i, width);
    case Utf8Type():
      read = (i) => _stringAt(array, i);
    default:
      return null;
  }
  final bits = array._physicalBuffers[0];
  final end = array.offset + array.length;
  return [
    for (var i = array.offset; i < end; i++)
      bits == null || _bitAt(bits, i) ? read(i) : null,
  ];
}
