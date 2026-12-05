part of 'core.dart';

// Selection, ordering and hashing operations behind the PyArrow-style
// Array/ChunkedArray methods (`take`, `filter`, `sort`, `unique`, ...).
// Every kernel works on logical positions and re-encodes through the raw
// value path, so results are freshly packed and O(n) (sorting O(n log n)).

ArrowNotImplementedError _noKernel(String function, List<DataType> types) =>
    ArrowNotImplementedError(
      "Function '$function' has no kernel matching input types "
      '(${types.join(', ')})',
    );

/// Whether [array] counts slot [i] as null the way PyArrow's `null_count`
/// does: unions and run-end encoded arrays have no validity bitmap.
bool _isBitmapNull(Array array, int i) =>
    !_hasLogicalValidity(array._storage) && !array._isValid(i);

bool _hasNestedDictionary(Array array) =>
    array.children.any(_hasDictionaryStorage);

/// A length-[length] all-null array of [type] (PyArrow `nulls`).
Array _nullArray(DataType type, int length) {
  final dt = _dictionaryType(type);
  if (dt == null) {
    if (type is StructType && type.fields.any(_fieldHasDictionary)) {
      return Array._(
        type,
        length,
        0,
        List.unmodifiable([Uint8List((length + 7) ~/ 8).asUnmodifiableView()]),
        List.unmodifiable([
          for (final f in type.fields) _nullArray(f.type, length),
        ]),
        null,
      );
    }
    return _encode(type, List<_Value?>.filled(length, null), null);
  }
  return _encode(
    type,
    List<_Value?>.filled(length, null),
    _nullArray(dt.valueType, 0),
  );
}

bool _fieldHasDictionary(Field f) {
  final t = _physicalType(f.type);
  return t is DictionaryType || _childFields(t).any(_fieldHasDictionary);
}

// ---------------------------------------------------------------- take

/// Selects logical positions of [array]; a null position yields null.
Array _takeArray(Array array, List<int?> indices) {
  final n = array.length;
  for (final i in indices) {
    if (i != null && (i < 0 || i >= n)) {
      throw RangeError('Index $i out of bounds');
    }
  }
  if (!_hasNestedDictionary(array)) {
    return _encode(array.type, [
      for (final i in indices) i == null ? null : array._rawValue(i),
    ], array.dictionary);
  }
  final physical = array._storage;
  if (physical is StructType && array.type is! ExtensionType) {
    final validity = Uint8List((indices.length + 7) ~/ 8);
    var anyNull = false;
    for (var k = 0; k < indices.length; k++) {
      final i = indices[k];
      if (i != null && array._isValid(i)) {
        validity[k >> 3] |= 1 << (k & 7);
      } else {
        anyNull = true;
      }
    }
    return Array._(
      physical,
      indices.length,
      0,
      List.unmodifiable([anyNull ? validity.asUnmodifiableView() : null]),
      List.unmodifiable([
        for (var c = 0; c < array.children.length; c++)
          _takeArray(array.children[c].slice(array.offset, n), indices),
      ]),
      null,
    );
  }
  if (indices.isEmpty) return array.slice(0, 0);
  return concatArrays([
    for (final i in indices)
      i == null ? _nullArray(array.type, 1) : array.slice(i, 1),
  ]);
}

List<int?> _indexList(Object indices, DataType valuesType) {
  if (indices is Array) {
    if (indices._storage is! IntegerType) {
      throw _noKernel('array_take', [valuesType, indices.type]);
    }
    return [
      for (var i = 0; i < indices.length; i++)
        switch (indices._rawValue(i)) {
          null => null,
          final _IntegerValue v => v.value.isValidInt ? v.value.toInt() : -1,
          _ => null,
        },
    ];
  }
  if (indices is Iterable) {
    return [
      for (final v in indices)
        switch (v) {
          null => null,
          final int i => i,
          final BigInt i => i.isValidInt ? i.toInt() : -1,
          _ => throw _noKernel('array_take', [valuesType, float64()]),
        },
    ];
  }
  throw ArrowTypeError('take indices must be an Array or Iterable of int');
}

// -------------------------------------------------------------- filter

List<bool?> _maskList(Object mask, DataType valuesType) {
  if (mask is Array) {
    if (mask._storage is! BooleanType) {
      throw ArrowNotImplementedError('Filter argument must be boolean type');
    }
    return [
      for (var i = 0; i < mask.length; i++)
        (mask._rawValue(i) as _BooleanValue?)?.value,
    ];
  }
  if (mask is Iterable) {
    return [
      for (final v in mask)
        switch (v) {
          null => null,
          final bool b => b,
          _ => throw ArrowNotImplementedError(
            'Filter argument must be boolean type',
          ),
        },
    ];
  }
  throw ArrowTypeError('filter mask must be an Array or Iterable of bool');
}

bool _emitNulls(String nullSelectionBehavior) =>
    switch (nullSelectionBehavior) {
      'drop' => false,
      'emit_null' => true,
      _ => throw ArgumentError(
        '"$nullSelectionBehavior" is not a valid null selection behavior',
      ),
    };

List<int?> _filterPositions(
  List<bool?> mask,
  int start,
  int length,
  bool emitNulls,
) => [
  for (var i = 0; i < length; i++)
    if (mask[start + i] == true)
      i
    else if (mask[start + i] == null && emitNulls)
      null,
];

Never _lengthMismatch() => throw ArrowInvalid(
  "Arguments for execution of vector kernel function 'array_filter' must all "
  'be the same length',
);

Array _filterArray(Array array, Object mask, String nullSelectionBehavior) {
  final emit = _emitNulls(nullSelectionBehavior);
  if (mask is ChunkedArray) {
    throw ArrowTypeError(
      'Array.filter with a ChunkedArray mask returns a ChunkedArray in '
      'PyArrow; wrap the array with chunkedArray([array]) instead',
    );
  }
  final bits = _maskList(mask, array.type);
  if (bits.length != array.length) _lengthMismatch();
  return _takeArray(array, _filterPositions(bits, 0, array.length, emit));
}

ChunkedArray _filterChunked(
  ChunkedArray values,
  Object mask, {
  String nullSelectionBehavior = 'drop',
}) {
  final emit = _emitNulls(nullSelectionBehavior);
  final bits = mask is ChunkedArray
      ? [for (final c in mask.chunks) ..._maskList(c, values.type)]
      : _maskList(mask, values.type);
  if (bits.length != values.length) _lengthMismatch();
  final out = <Array>[];
  var start = 0;
  for (final chunk in values.chunks) {
    final positions = _filterPositions(bits, start, chunk.length, emit);
    start += chunk.length;
    if (positions.isNotEmpty) out.add(_takeArray(chunk, positions));
  }
  return ChunkedArray._(List.unmodifiable(out), values.type);
}

ChunkedArray _takeChunked(ChunkedArray values, Object indices) {
  final combined = _combine(values);
  if (indices is ChunkedArray) {
    return ChunkedArray._(
      List.unmodifiable([
        for (final c in indices.chunks)
          _takeArray(combined, _indexList(c, values.type)),
      ]),
      values.type,
    );
  }
  return ChunkedArray._(
    List.unmodifiable([_takeArray(combined, _indexList(indices, values.type))]),
    values.type,
  );
}

Array _dropNullArray(Array array) {
  if (array.nullCount == 0) return array;
  return _takeArray(array, [
    for (var i = 0; i < array.length; i++)
      if (!_isBitmapNull(array, i)) i,
  ]);
}

ChunkedArray _dropNullChunked(ChunkedArray values) {
  if (values.nullCount == 0) return values;
  final out = [
    for (final chunk in values.chunks)
      if (chunk.length != chunk.nullCount) _dropNullArray(chunk),
  ];
  return ChunkedArray._(
    List.unmodifiable(out.isEmpty ? [_nullArray(values.type, 0)] : out),
    values.type,
  );
}

// ---------------------------------------------------------------- sort

/// One sort key column: class 0 = value, 1 = NaN, 2 = null.
final class _SortKey {
  _SortKey(this.classes, this.values, this.compare);
  final Uint8List classes;
  final List<Object?> values;
  final int Function(Object?, Object?) compare;
}

int _compareNum(Object? a, Object? b) {
  final x = a as num;
  final y = b as num;
  return x < y ? -1 : (x > y ? 1 : 0);
}

int _compareBig(Object? a, Object? b) => (a as BigInt).compareTo(b as BigInt);

/// UTF-16 comparison adjusted to Unicode code point (UTF-8 byte) order.
int _compareCodePoints(Object? a, Object? b) {
  final x = a as String;
  final y = b as String;
  final n = math.min(x.length, y.length);
  for (var i = 0; i < n; i++) {
    var p = x.codeUnitAt(i);
    var q = y.codeUnitAt(i);
    if (p == q) continue;
    p = p >= 0xd800 && p < 0xe000 ? p + 0x2000 : (p >= 0xe000 ? p - 0x800 : p);
    q = q >= 0xd800 && q < 0xe000 ? q + 0x2000 : (q >= 0xe000 ? q - 0x800 : q);
    return p < q ? -1 : 1;
  }
  return x.length.compareTo(y.length);
}

int _compareBytes(Object? a, Object? b) {
  final x = a as Uint8List;
  final y = b as Uint8List;
  final n = math.min(x.length, y.length);
  for (var i = 0; i < n; i++) {
    if (x[i] != y[i]) return x[i] < y[i] ? -1 : 1;
  }
  return x.length.compareTo(y.length);
}

/// Sort keys for [column]; structs expand to their fields (parent nulls
/// applied), dictionaries sort by their decoded values.
List<_SortKey> _sortKeys(Array column) {
  final type = column._storage;
  if (type is DictionaryType) {
    return _sortKeys(_dictionaryDecode(column));
  }
  if (type is StructType) {
    return [for (final field in _flattenStruct(column)) ..._sortKeys(field)];
  }
  final n = column.length;
  final classes = Uint8List(n);
  final values = List<Object?>.filled(n, null);
  if (type is NullType) {
    classes.fillRange(0, n, 2);
    return [_SortKey(classes, values, _compareNum)];
  }
  final int Function(Object?, Object?) compare;
  switch (type) {
    case BooleanType():
    case FloatingType():
      compare = _compareNum;
    case IntegerType() || DecimalType() || DateType() || TimestampType():
    case DurationType() || TimeType():
      compare = _compareBig;
    case Utf8Type():
      compare = _compareCodePoints;
    case BinaryType() || FixedSizeBinaryType():
      compare = _compareBytes;
    default:
      throw _noKernel('array_sort_indices', [column.type]);
  }
  for (var i = 0; i < n; i++) {
    var raw = column._rawValue(i);
    while (raw is _ExtensionValue) {
      raw = raw.storage;
    }
    switch (raw) {
      case null:
        classes[i] = 2;
      case _BooleanValue(:final value):
        values[i] = value ? 1 : 0;
      case _FloatingValue():
        final d = _floating(raw);
        if (d.isNaN) {
          classes[i] = 1;
        } else {
          values[i] = d;
        }
      case _IntegerValue(:final value) || _TemporalValue(:final value):
        values[i] = value;
      case _DecimalValue(:final unscaled):
        values[i] = unscaled;
      case _StringValue(:final value):
        values[i] = value;
      case _BinaryValue(:final bytes):
        values[i] = bytes;
      default:
        throw _noKernel('array_sort_indices', [column.type]);
    }
  }
  return [_SortKey(classes, values, compare)];
}

bool _descendingOrder(String order) => switch (order) {
  'ascending' => false,
  'descending' => true,
  _ => throw ArgumentError('"$order" is not a valid sort order'),
};

bool _nullsFirst(String nullPlacement) => switch (nullPlacement) {
  'at_end' => false,
  'at_start' => true,
  _ => throw ArgumentError('"$nullPlacement" is not a valid null placement'),
};

/// Stable lexicographic order of [length] rows over [keys].
List<int> _sortOrder(
  int length,
  List<_SortKey> keys,
  List<bool> descending,
  bool nullsAtStart,
) {
  final order = List<int>.generate(length, (i) => i);
  order.sort((x, y) {
    for (var k = 0; k < keys.length; k++) {
      final key = keys[k];
      final cx = key.classes[x];
      final cy = key.classes[y];
      if (cx != cy) return nullsAtStart ? cy - cx : cx - cy;
      if (cx == 0) {
        final r = key.compare(key.values[x], key.values[y]);
        if (r != 0) return descending[k] ? -r : r;
      }
    }
    return x - y;
  });
  return order;
}

Array _uint64Indices(List<int> order) => _arrayOf(order, uint64());

Array _arrayOf(List<Object?> values, DataType type) =>
    array(values, type: type);

/// Stable sort indices (uint64) over equal-length [columns], each with its
/// own [descending] flag, as PyArrow `sort_indices` with sort keys. Used by
/// `Table.sortBy`/`RecordBatch.sortBy` integration.
// ignore: unused_element
Array _sortIndicesForColumns(
  List<ChunkedArray> columns,
  List<bool> descending, {
  bool nullsAtStart = false,
}) {
  if (columns.length != descending.length) {
    throw ArgumentError('One descending flag is required per column');
  }
  final length = columns.isEmpty ? 0 : columns.first.length;
  final keys = <_SortKey>[];
  final flags = <bool>[];
  for (var c = 0; c < columns.length; c++) {
    if (columns[c].length != length) {
      throw ArrowInvalid('Sort columns must have equal lengths');
    }
    for (final key in _sortKeys(_combine(columns[c]))) {
      keys.add(key);
      flags.add(descending[c]);
    }
  }
  return _uint64Indices(_sortOrder(length, keys, flags, nullsAtStart));
}

List<int> _sortArrayOrder(
  Array array,
  String order,
  String nullPlacement,
  Object? by,
) {
  final descending = _descendingOrder(order);
  final nullsAtStart = _nullsFirst(nullPlacement);
  final Array target;
  if (by == null) {
    target = array;
  } else {
    if (array._storage is! StructType) {
      throw ArrowTypeError("sort() got an unexpected keyword argument 'by'");
    }
    target = _flattenStruct(array)[_structFieldIndex(array, by)];
  }
  final keys = _sortKeys(target);
  return _sortOrder(
    array.length,
    keys,
    List.filled(keys.length, descending),
    nullsAtStart,
  );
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

/// First-occurrence positions and occurrence counts of distinct values.
(List<int>, List<int>) _distinct(Array array) {
  final seen = <Object, int>{};
  final positions = <int>[];
  final counts = <int>[];
  for (var i = 0; i < array.length; i++) {
    final key = _hashKey(array._rawValue(i));
    final slot = seen[key];
    if (slot == null) {
      seen[key] = positions.length;
      positions.add(i);
      counts.add(1);
    } else {
      counts[slot]++;
    }
  }
  return (positions, counts);
}

Array _uniqueArray(Array array) => _takeArray(array, _distinct(array).$1);

Array _valueCounts(Array array) {
  final (positions, counts) = _distinct(array);
  return Array._(
    StructType([Field('values', array.type), Field('counts', int64())]),
    positions.length,
    0,
    const [null],
    List.unmodifiable([
      _takeArray(array, positions),
      _arrayOf(counts, int64()),
    ]),
    null,
  );
}

bool _nullEncodingFlag(String nullEncoding) => switch (nullEncoding) {
  'mask' => false,
  'encode' => true,
  _ => throw ArgumentError('"$nullEncoding" is not a valid null encoding'),
};

Array _dictionaryEncode(Array array, String nullEncoding) {
  if (array._storage is DictionaryType) {
    // PyArrow's DictionaryArray.dictionary_encode() accepts no options.
    if (nullEncoding != 'mask') {
      throw ArrowTypeError(
        'dictionary_encode() of a dictionary array takes no null encoding',
      );
    }
    return array;
  }
  final encodeNulls = _nullEncodingFlag(nullEncoding);
  final seen = <Object, int>{};
  final positions = <int>[];
  final indices = <int?>[];
  for (var i = 0; i < array.length; i++) {
    final raw = array._rawValue(i);
    if (raw == null && !encodeNulls && !_hasLogicalValidity(array._storage)) {
      indices.add(null);
      continue;
    }
    indices.add(
      seen.putIfAbsent(_hashKey(raw), () {
        positions.add(i);
        return positions.length - 1;
      }),
    );
  }
  final codes = _arrayOf(indices, int32());
  return Array._(
    DictionaryType(int32(), array.type),
    codes.length,
    0,
    codes._physicalBuffers,
    const [],
    _takeArray(array, positions),
  );
}

ChunkedArray _dictionaryEncodeChunked(
  ChunkedArray values,
  String nullEncoding,
) {
  if (_physicalType(values.type) is DictionaryType) {
    _nullEncodingFlag(nullEncoding);
    return values;
  }
  final encoded = _dictionaryEncode(_combine(values), nullEncoding);
  final out = <Array>[];
  var start = 0;
  for (final chunk in values.chunks) {
    if (chunk.length != 0) out.add(encoded.slice(start, chunk.length));
    start += chunk.length;
  }
  return ChunkedArray._(List.unmodifiable(out), encoded.type);
}

/// Decoded dictionary values (`dictionary.take(indices)`).
Array _dictionaryDecode(Array array) {
  if (array._storage is! DictionaryType) {
    throw ArrowTypeError('dictionaryDecode requires a dictionary array');
  }
  final dictionary = array.dictionary!;
  return _takeArray(dictionary, [
    for (var i = 0; i < array.length; i++)
      switch (array._rawValue(i)) {
        null => null,
        final _Value raw => _dictionaryIndex(raw),
      },
  ]);
}

int _dictionaryIndex(_Value raw) {
  var storage = raw;
  while (storage is _ExtensionValue) {
    storage = storage.storage;
  }
  return (storage as _DictionaryIndexValue).index.toInt();
}

// ----------------------------------------------------------- fill_null

/// A one-element array holding the fill scalar, coerced like PyArrow.
Scalar _fillScalar(Object? value, DataType type) {
  if (value is Scalar) {
    return value.type == type ? value : scalar(value.asDart(), type: type);
  }
  return scalar(value, type: type);
}

Array _fillNullArray(Array array, Object? value) {
  if (value is ChunkedArray) {
    throw ArrowTypeError(
      'Array.fillNull with a ChunkedArray returns a ChunkedArray in '
      'PyArrow; wrap the array with chunkedArray([array]) instead',
    );
  }
  Array? fillArray;
  Scalar? fill;
  if (value is Array) {
    if (value.length != array.length) {
      throw ArrowInvalid('Array arguments must all be the same length');
    }
    fillArray = value.type == array.type ? value : value.cast(array.type);
  } else {
    fill = _fillScalar(value, array.type);
  }
  if (array.nullCount == 0 || fill != null && !fill.isValid) return array;
  final dt = _dictionaryType(array.type);
  if (dt != null && array.type is! ExtensionType) {
    final decoded = _dictionaryDecode(array);
    final filled = _fillNullArray(
      decoded,
      fillArray == null ? fill!.asDart() : _dictionaryDecode(fillArray),
    );
    final encoded = _dictionaryEncode(filled, 'mask');
    final codes = encoded.indices.cast(dt.indexType);
    return Array._(
      DictionaryType(dt.indexType, dt.valueType, ordered: dt.ordered),
      codes.length,
      codes.offset,
      codes._physicalBuffers,
      const [],
      encoded.dictionary,
    );
  }
  final n = array.length;
  if (!_hasNestedDictionary(array) && array.dictionary == null) {
    final fillRaw = fill?._rawValue;
    return _encode(array.type, [
      for (var i = 0; i < n; i++)
        array._isValid(i)
            ? array._rawValue(i)
            : fillArray == null
            ? fillRaw
            : fillArray._rawValue(i),
    ], null);
  }
  final source = concatArrays([
    array,
    fillArray ?? _arrayOf([fill], array.type),
  ]);
  return _takeArray(source, [
    for (var i = 0; i < n; i++)
      array._isValid(i) ? i : (fillArray == null ? n : n + i),
  ]);
}

ChunkedArray _fillNullChunked(ChunkedArray values, Object? value) {
  final Object? fill = value is ChunkedArray ? _combine(value) : value;
  if (values.chunks.isEmpty) {
    if (fill is! Array) _fillScalar(fill, values.type);
    return values;
  }
  return ChunkedArray._(
    List.unmodifiable([_fillNullArray(_combine(values), fill)]),
    values.type,
  );
}

// --------------------------------------------------------------- index

Scalar _indexOf(Array data, Object? value, int? start, int? end) {
  if (start != null) {
    if (start < 0) throw RangeError('Offset must be non-negative');
    if (end != null && end < start) {
      throw ArgumentError('Length must be non-negative');
    }
    data = end != null ? data.slice(start, end - start) : data.slice(start);
  } else if (end != null) {
    if (end < 0) throw ArgumentError('Length must be non-negative');
    data = data.slice(0, end);
  }
  final target = _fillScalar(value, data.type);
  if (data._storage is DictionaryType) {
    throw _noKernel('index', [data.type]);
  }
  var result = -1;
  final raw = target._rawValue;
  if (raw != null) {
    for (var i = 0; i < data.length; i++) {
      final v = data._rawValue(i);
      if (v != null && _rawEquals(data.type, v, raw)) {
        result = i;
        break;
      }
    }
  }
  if (start != null && result >= 0) result += start;
  return scalar(result, type: int64());
}

// -------------------------------------------------------------- is_nan

Array _isNanArray(Array array) {
  final type = array._storage;
  if (type is! FloatingType &&
      type is! IntegerType &&
      type is! NullType &&
      type is! DecimalType &&
      type is! DurationType) {
    throw _noKernel('is_nan', [array.type]);
  }
  if (type is NullType) {
    return _encode(boolType(), List.filled(array.length, null), null);
  }
  return _encode(boolType(), [
    for (var i = 0; i < array.length; i++)
      switch (array._rawValue(i)) {
        null => null,
        final _FloatingValue f => _BooleanValue(_floating(f).isNaN),
        _ => const _BooleanValue(false),
      },
  ], null);
}

// ------------------------------------------------------ module helpers

/// A [size]-element array of one value, as PyArrow `pa.repeat`.
Array repeat(Object? value, int size) {
  if (size < 0) throw ArrowInvalid('Negative buffer resize: $size');
  final s = value is Scalar ? value : scalar(value);
  if (s.type is NullType) return _nullArray(s.type, size);
  final one = array([s], type: s.type);
  if (size == 0) return one.slice(0, 0);
  if (one.dictionary != null || _hasNestedDictionary(one)) {
    return _takeArray(one, List.filled(size, 0));
  }
  return _encode(s.type, List.filled(size, one._rawValue(0)), null);
}

/// A [size]-element all-null array of [type] (null type by default), as
/// PyArrow `pa.nulls`.
Array nulls(int size, {DataType? type}) {
  if (size < 0) throw ArrowInvalid('Negative array length: $size');
  return _nullArray(type ?? const NullType(), size);
}

/// All chunks as one array; an empty typed array when there are none.
Array _combine(ChunkedArray values) => values.chunks.isEmpty
    ? _nullArray(values.type, 0)
    : concatArrays(values.chunks);
