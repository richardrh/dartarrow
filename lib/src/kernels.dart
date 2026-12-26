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
  for (var k = 0; k < indices.length; k++) {
    final i = indices[k];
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
  if (bits == null && indices is List<int>) return null;
  final offset = array.offset;
  final out = Uint8List((indices.length + 7) ~/ 8);
  var nulls = false;
  for (var k = 0; k < indices.length; k++) {
    final i = indices[k];
    if (i != null && (bits == null || _bitAt(bits, offset + i))) {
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
  if ((width == 2 || width == 4 || width == 8) &&
      source.offsetInBytes % width == 0) {
    final from = switch (width) {
      2 => source.buffer.asUint16List(source.offsetInBytes),
      4 => source.buffer.asUint32List(source.offsetInBytes),
      _ => source.buffer.asInt64List(source.offsetInBytes),
    };
    final to = switch (width) {
      2 => out.buffer.asUint16List(),
      4 => out.buffer.asUint32List(),
      _ => out.buffer.asInt64List(),
    };
    for (var k = 0; k < indices.length; k++) {
      final i = indices[k];
      if (i != null) to[k] = from[offset + i];
    }
    return out;
  }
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

  /// Stably sorts `rows[start, end)` (class 0 rows) by this key.
  void sortRows(Int32List rows, int start, int end, bool descending) {
    final ranks = Int32List(end - start);
    for (var j = 0; j < ranks.length; j++) {
      ranks[j] = j;
    }
    final part = Int32List.fromList(Int32List.sublistView(rows, start, end));
    ranks.sort((x, y) {
      final r = compare(part[x], part[y]);
      return r != 0 ? (descending ? -r : r) : x - y;
    });
    for (var j = 0; j < ranks.length; j++) {
      rows[start + j] = part[ranks[j]];
    }
  }
}

/// Sorts `items[start, end)` stably by the signed `keys` next to them,
/// using [keyScratch] and [itemScratch] (at least as long) as room.
void _radixSort(
  Int64List keys,
  Int32List items,
  int start,
  int end,
  Int64List keyScratch,
  Int32List itemScratch,
) {
  final n = end - start;
  if (n < 2) return;
  if (n <= 32) {
    for (var i = start + 1; i < end; i++) {
      final k = keys[i];
      final v = items[i];
      var j = i - 1;
      while (j >= start && keys[j] > k) {
        keys[j + 1] = keys[j];
        items[j + 1] = items[j];
        j--;
      }
      keys[j + 1] = k;
      items[j + 1] = v;
    }
    return;
  }
  // One histogram per byte; the top byte is flipped for signed order.
  final counts = Int32List(8 * 256);
  for (var i = start; i < end; i++) {
    final k = keys[i];
    counts[k & 255]++;
    counts[256 + ((k >> 8) & 255)]++;
    counts[512 + ((k >> 16) & 255)]++;
    counts[768 + ((k >> 24) & 255)]++;
    counts[1024 + ((k >> 32) & 255)]++;
    counts[1280 + ((k >> 40) & 255)]++;
    counts[1536 + ((k >> 48) & 255)]++;
    counts[1792 + (((k >> 56) & 255) ^ 128)]++;
  }
  var fromKeys = keys, fromItems = items, from = start;
  var toKeys = keyScratch, toItems = itemScratch, to = 0;
  for (var pass = 0; pass < 8; pass++) {
    final base = pass * 256;
    final shift = pass * 8;
    final flip = pass == 7 ? 128 : 0;
    if (counts[base + ((((fromKeys[from] >> shift) & 255) ^ flip))] == n) {
      continue;
    }
    var sum = to;
    for (var b = 0; b < 256; b++) {
      final c = counts[base + b];
      counts[base + b] = sum;
      sum += c;
    }
    for (var i = 0; i < n; i++) {
      final k = fromKeys[from + i];
      final slot = counts[base + (((k >> shift) & 255) ^ flip)]++;
      toKeys[slot] = k;
      toItems[slot] = fromItems[from + i];
    }
    (fromKeys, toKeys) = (toKeys, fromKeys);
    (fromItems, toItems) = (toItems, fromItems);
    (from, to) = (to, from);
  }
  if (!identical(fromKeys, keys)) {
    keys.setRange(start, end, fromKeys, from);
    items.setRange(start, end, fromItems, from);
  }
}

/// Radix sorts `rows[start, end)` by `keyOf(row)`, complemented when
/// [descending].
void _radixRows(
  Int32List rows,
  int start,
  int end,
  bool descending,
  int Function(int) keyOf,
) {
  final n = end - start;
  final keys = Int64List(n);
  for (var j = 0; j < n; j++) {
    final k = keyOf(rows[start + j]);
    keys[j] = descending ? ~k : k;
  }
  final items = Int32List.sublistView(rows, start, end);
  _radixSort(keys, items, 0, n, Int64List(n), Int32List(n));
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

  @override
  void sortRows(Int32List rows, int start, int end, bool descending) =>
      _radixRows(rows, start, end, descending, (r) => values[r]);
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

  @override
  void sortRows(Int32List rows, int start, int end, bool descending) {
    final bits = Int64List.view(values.buffer, values.offsetInBytes);
    // IEEE bits ordered as signed integers; -0.0 ties with 0.0.
    _radixRows(rows, start, end, descending, (r) {
      final b = bits[r];
      return b >= 0 ? b : (b == _minInt64 ? 0 : b ^ _maxInt64);
    });
  }
}

const int _minInt64 = -0x8000000000000000;
const int _maxInt64 = 0x7fffffffffffffff;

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

  /// The 8 bytes of row [r] from byte [depth] on, big-endian, zero padded,
  /// mapped from unsigned to signed order.
  int _window(int r, int depth) {
    final s = starts[r] + depth;
    final e = ends[r];
    var k = 0;
    if (e - s >= 8) {
      for (var i = 0; i < 8; i++) {
        k = (k << 8) | bytes[s + i];
      }
    } else {
      for (var i = 0; i < 8; i++) {
        k = (k << 8) | (s + i < e ? bytes[s + i] : 0);
      }
    }
    return k ^ _minInt64;
  }

  @override
  void sortRows(Int32List rows, int start, int end, bool descending) {
    final n = end - start;
    _sortWindows(
      rows,
      start,
      end,
      0,
      descending,
      Int64List(n),
      Int64List(n),
      Int32List(n),
    );
  }

  /// MSD sort by 8-byte windows; rows equal in every window differ only by
  /// trailing zero bytes, so the shorter goes first.
  void _sortWindows(
    Int32List rows,
    int start,
    int end,
    int depth,
    bool descending,
    Int64List keys,
    Int64List keyScratch,
    Int32List itemScratch,
  ) {
    var longer = false;
    for (var j = start; j < end; j++) {
      final r = rows[j];
      final k = _window(r, depth);
      keys[j - start] = descending ? ~k : k;
      if (ends[r] - starts[r] > depth + 8) longer = true;
    }
    final items = Int32List.sublistView(rows, start, end);
    final runKeys = Int64List.sublistView(keys, 0, end - start);
    _radixSort(runKeys, items, 0, end - start, keyScratch, itemScratch);
    var j = start;
    while (j < end) {
      var e = j + 1;
      while (e < end && runKeys[e - start] == runKeys[j - start]) {
        e++;
      }
      if (e - j > 1) {
        if (longer) {
          _sortWindows(
            rows,
            j,
            e,
            depth + 8,
            descending,
            Int64List.sublistView(keys, j - start, e - start),
            keyScratch,
            itemScratch,
          );
        } else {
          _radixRows(rows, j, e, descending, (r) => ends[r] - starts[r]);
        }
      }
      j = e;
    }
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
  final flip = !signed && width == 8 ? _minInt64 : 0;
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
  // Least significant key first; each pass is stable.
  var order = Int32List(length);
  for (var i = 0; i < length; i++) {
    order[i] = i;
  }
  var next = Int32List(length);
  for (var k = keys.length - 1; k >= 0; k--) {
    final key = keys[k];
    final classes = key.classes;
    final counts = [0, 0, 0];
    for (var j = 0; j < length; j++) {
      counts[classes[order[j]]]++;
    }
    final starts = nullsAtStart[k]
        ? [counts[2] + counts[1], counts[2], 0]
        : [0, counts[0], counts[0] + counts[1]];
    final valueStart = starts[0];
    for (var j = 0; j < length; j++) {
      final r = order[j];
      next[starts[classes[r]]++] = r;
    }
    (order, next) = (next, order);
    key.sortRows(order, valueStart, valueStart + counts[0], descending[k]);
  }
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

/// For a string or binary array with offsets: the id of each slot's value,
/// numbered by first occurrence (null takes an id too), and the number of
/// ids. Equal bytes are equal values. Null for other layouts.
(Int32List, int)? _byteValueIds(Array array) {
  final type = array._storage;
  if (!(type is Utf8Type || type is BinaryType) || _isView(type)) return null;
  final n = array.length;
  final bits = array._physicalBuffers[0];
  final bytes = array._physicalBuffers[2]!;
  final starts = Int64List(n + 1);
  for (var i = 0; i <= n; i++) {
    starts[i] = array._offsetAt(array.offset + i);
  }
  var size = 16;
  while (size < 2 * n) {
    size <<= 1;
  }
  final mask = size - 1;
  final slots = Int32List(size)..fillRange(0, size, -1);
  final ids = Int32List(n);
  final firstRow = Int32List(n + 1);
  var count = 0;
  var nullId = -1;
  for (var i = 0; i < n; i++) {
    if (bits != null && !_bitAt(bits, array.offset + i)) {
      if (nullId < 0) nullId = count++;
      ids[i] = nullId;
      continue;
    }
    final s = starts[i];
    final e = starts[i + 1];
    var h = 0x811c9dc5;
    for (var j = s; j < e; j++) {
      h = ((h ^ bytes[j]) * 0x01000193) & 0xffffffff;
    }
    var slot = (h ^ (h >> 15)) & mask;
    while (true) {
      final id = slots[slot];
      if (id < 0) {
        slots[slot] = count;
        firstRow[count] = i;
        ids[i] = count++;
        break;
      }
      final r = firstRow[id];
      final rs = starts[r];
      if (starts[r + 1] - rs == e - s) {
        var j = 0;
        while (j < e - s && bytes[rs + j] == bytes[s + j]) {
          j++;
        }
        if (j == e - s) {
          ids[i] = id;
          break;
        }
      }
      slot = (slot + 1) & mask;
    }
  }
  return (ids, count);
}

// ---------------------------------------------------- host conversion

/// The text of UTF-8 [bytes] from [start] to [end]. Unlike [utf8], it keeps a
/// leading U+FEFF, which is a character of the value and no byte order mark.
String _utf8Text(Uint8List bytes, [int start = 0, int? end]) {
  end ??= bytes.length;
  final marked =
      end - start >= 3 &&
      bytes[start] == 0xEF &&
      bytes[start + 1] == 0xBB &&
      bytes[start + 2] == 0xBF;
  return marked
      ? '\uFEFF${_utf8Text(bytes, start + 3, end)}'
      : const Utf8Decoder().convert(bytes, start, end);
}

/// Physical slot [i] of a UTF-8 array of any layout.
String _stringAt(Array array, int i) => _isView(array._storage)
    ? _utf8Text(_viewBytes(array, i))
    : _utf8Text(
        array._physicalBuffers[2]!,
        array._offsetAt(i),
        array._offsetAt(i + 1),
      );

/// `toDartList` of a list, fixed-size list or map array: the child values
/// each valid row spans are converted once, in one call per run of rows.
List<Object?> _nestedDartList(Array array) {
  final type = array.type;
  final n = array.length;
  final bits = array._physicalBuffers[0];
  final starts = Int64List(n);
  final sizes = Int64List(n);
  for (var k = 0; k < n; k++) {
    final i = array.offset + k;
    if (bits != null && !_bitAt(bits, i)) {
      sizes[k] = -1;
    } else if (type is FixedSizeListType) {
      starts[k] = i * type.size;
      sizes[k] = type.size;
    } else {
      final (start, size) = _listRange(array, i);
      starts[k] = start;
      sizes[k] = size;
    }
  }
  final child = array.children.single;
  final out = List<Object?>.filled(n, null);
  var k = 0;
  while (k < n) {
    if (sizes[k] < 0) {
      k++;
      continue;
    }
    // A run of valid rows whose child ranges follow each other.
    final lo = starts[k];
    var hi = lo + sizes[k];
    var e = k + 1;
    while (e < n && sizes[e] >= 0 && starts[e] == hi) {
      hi += sizes[e++];
    }
    final List<Object?> values;
    if (type is MapType) {
      final keys = child.children[0].slice(child.offset + lo, hi - lo);
      final items = child.children[1].slice(child.offset + lo, hi - lo);
      final keyList = keys.toDartList();
      final itemList = items.toDartList();
      values = [for (var j = 0; j < hi - lo; j++) (keyList[j], itemList[j])];
    } else {
      values = child.slice(lo, hi - lo).toDartList();
    }
    for (; k < e; k++) {
      final s = starts[k] - lo;
      final range = values.getRange(s, s + sizes[k]);
      out[k] = type is MapType
          ? List<(Object?, Object?)>.unmodifiable(range)
          : List<Object?>.unmodifiable(range);
    }
  }
  return out;
}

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
    case StructType(:final fields):
      final columns = [
        for (final child in array.children)
          child.slice(array.offset, array.length).toDartList(),
      ];
      read = (i) {
        final k = i - array.offset;
        return Map<String, Object?>.unmodifiable({
          for (var f = 0; f < fields.length; f++) fields[f].name: columns[f][k],
        });
      };
    case ListType() || FixedSizeListType() || MapType():
      return _nestedDartList(array);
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
