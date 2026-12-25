part of 'core.dart';

// Selection, ordering and hashing operations behind the PyArrow-style
// Array/ChunkedArray methods (`take`, `filter`, `sort`, `unique`, ...),
// expressed as row positions over the kernels in kernels.dart.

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

/// Whether [type] is or contains a dictionary type.
bool _typeHasDictionary(DataType type) {
  final t = _physicalType(type);
  return t is DictionaryType ||
      _childFields(t).any((f) => _typeHasDictionary(f.type));
}

/// Whether [type] contains a dictionary type below its top level.
bool _typeNestsDictionary(DataType type) {
  final t = _physicalType(type);
  return t is DictionaryType
      ? _typeHasDictionary(t.valueType)
      : _childFields(t).any((f) => _typeHasDictionary(f.type));
}

/// [type] with every dictionary type replaced by its value type.
DataType _decodedType(DataType type) {
  if (!_typeHasDictionary(type)) return type;
  Field decoded(Field f) => f.withType(_decodedType(f.type));
  return switch (type) {
    ExtensionType(:final storageType) => _decodedType(storageType),
    DictionaryType(:final valueType) => _decodedType(valueType),
    ListType() => ListType(
      decoded(type.valueField),
      offsetWidth: type.offsetWidth,
      view: type.view,
    ),
    FixedSizeListType() => FixedSizeListType(
      decoded(type.valueField),
      type.size,
    ),
    StructType() => StructType([for (final f in type.fields) decoded(f)]),
    MapType() => MapType(
      decoded(type.keyField),
      decoded(type.valueField),
      keysSorted: type.keysSorted,
      entriesName: type.entriesName,
      entriesMetadata: type.entriesMetadata,
    ),
    UnionType() => UnionType(
      [for (final f in type.fields) decoded(f)],
      mode: type.mode,
      typeIds: type.typeIds,
    ),
    RunEndEncodedType() => RunEndEncodedType(
      type.runEndsField,
      decoded(type.valuesField),
    ),
    _ => throw StateError('Not a nested type: $type'),
  };
}

/// Encodes [array], of `_decodedType(type)`, as [type].
Array _encodeDictionaries(Array array, DataType type) {
  if (!_typeHasDictionary(type)) return array;
  if (type is ExtensionType) {
    final storage = _encodeDictionaries(array, type.storageType);
    return Array._(
      type,
      storage.length,
      storage.offset,
      storage._physicalBuffers,
      storage.children,
      storage.dictionary,
    );
  }
  if (type is DictionaryType) {
    final encoded = _dictionaryEncode(array, 'mask');
    final codes = encoded.indices.cast(type.indexType);
    return Array._(
      type,
      codes.length,
      codes.offset,
      codes._physicalBuffers,
      const [],
      _encodeDictionaries(encoded.dictionary!, type.valueType),
    );
  }
  final fields = _childFields(type);
  return Array._(
    type,
    array.length,
    array.offset,
    array._physicalBuffers,
    List.unmodifiable([
      for (var c = 0; c < fields.length; c++)
        _encodeDictionaries(array.children[c], fields[c].type),
    ]),
    null,
  );
}

/// Builds [type], which nests a dictionary type, from host [values]. Scalars
/// taken from arrays of [type] keep their storage.
Array _arrayWithNestedDictionaries(
  List<Object?> values,
  DataType type,
  bool safe,
) {
  if (values.isNotEmpty &&
      values.every(
        (v) =>
            v == null ||
            v is Scalar &&
                v.type == type &&
                (!v.isValid || v._source?.type == type),
      )) {
    final none = _nullArray(type, 1);
    return _concatArrays([
      for (final v in values)
        v is Scalar && v.isValid ? v._source!.slice(v._index!, 1) : none,
    ]);
  }
  return _encodeDictionaries(
    array(
      [for (final v in values) v is Scalar ? v.asDart() : v],
      type: _decodedType(type),
      safe: safe,
    ),
    type,
  );
}

/// A length-[length] all-null array of [type] (PyArrow `nulls`).
Array _nullArray(DataType type, int length) {
  if (_typeNestsDictionary(type)) {
    return _encodeDictionaries(_nullArray(_decodedType(type), length), type);
  }
  final dt = _dictionaryType(type);
  if (dt == null) {
    return _encode(type, List<_Value?>.filled(length, null), null);
  }
  return _encode(
    type,
    List<_Value?>.filled(length, null),
    _nullArray(dt.valueType, 0),
  );
}

// ---------------------------------------------------------------- take

List<int?> _indexList(Object indices, DataType valuesType) {
  if (indices is Array) {
    final type = indices._storage;
    if (type is! IntegerType) {
      throw _noKernel('array_take', [valuesType, indices.type]);
    }
    if (type.bitWidth <= 64) {
      final bits = indices._physicalBuffers[0];
      final data = indices._data;
      final width = type.bitWidth ~/ 8;
      final end = indices.offset + indices.length;
      if (bits == null) {
        final out = Int64List(indices.length);
        for (var i = indices.offset; i < end; i++) {
          out[i - indices.offset] = _intAt(data, i, width, type.signed);
        }
        return out;
      }
      return [
        for (var i = indices.offset; i < end; i++)
          _bitAt(bits, i) ? _intAt(data, i, width, type.signed) : null,
      ];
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
  if (indices is List<int>) return indices;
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
    final bits = mask._physicalBuffers[0];
    final values = mask._physicalBuffers[1]!;
    final end = mask.offset + mask.length;
    return [
      for (var i = mask.offset; i < end; i++)
        bits == null || _bitAt(bits, i) ? _bitAt(values, i) : null,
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
  if (mask is Array && mask._storage is BooleanType) {
    if (mask.length != array.length) _lengthMismatch();
    final valid = mask._physicalBuffers[0];
    if (!emit || valid == null) {
      return _takeArray(array, _selectedPositions(mask));
    }
  }
  final bits = _maskList(mask, array.type);
  if (bits.length != array.length) _lengthMismatch();
  return _takeArray(array, _filterPositions(bits, 0, array.length, emit));
}

/// Positions where boolean [mask] is valid and true.
Int32List _selectedPositions(Array mask) {
  final valid = mask._physicalBuffers[0];
  final values = mask._physicalBuffers[1]!;
  final n = mask.length;
  final offset = mask.offset;
  final out = Int32List(n);
  var count = 0;
  var i = 0;
  // Bit by bit up to a byte boundary, then a byte at a time.
  for (; i < n && (offset + i) & 7 != 0; i++) {
    final s = offset + i;
    if (_bitAt(values, s) && (valid == null || _bitAt(valid, s))) {
      out[count++] = i;
    }
  }
  for (; i + 8 <= n; i += 8) {
    final j = (offset + i) >> 3;
    var b = valid == null ? values[j] : values[j] & valid[j];
    for (var k = i; b != 0; k++, b >>= 1) {
      if (b & 1 != 0) out[count++] = k;
    }
  }
  for (; i < n; i++) {
    final s = offset + i;
    if (_bitAt(values, s) && (valid == null || _bitAt(valid, s))) {
      out[count++] = i;
    }
  }
  return Int32List.sublistView(out, 0, count);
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

Array _arrayOf(List<Object?> values, DataType type) =>
    array(values, type: type);

/// Stable sorted row positions over equal-length [columns], as PyArrow
/// `sort_indices` with one sort key per column: [descending] and
/// [nullsAtStart] hold each key's order and null placement.
List<int> _sortPositionsForColumns(
  List<ChunkedArray> columns,
  List<bool> descending,
  List<bool> nullsAtStart,
) {
  final length = columns.isEmpty ? 0 : columns.first.length;
  final keys = <_SortKey>[];
  final keyDescending = <bool>[];
  final keyNullsAtStart = <bool>[];
  for (var c = 0; c < columns.length; c++) {
    for (final key in _sortKeys(_combine(columns[c]))) {
      keys.add(key);
      keyDescending.add(descending[c]);
      keyNullsAtStart.add(nullsAtStart[c]);
    }
  }
  return _sortOrder(length, keys, keyDescending, keyNullsAtStart);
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
    List.filled(keys.length, nullsAtStart),
  );
}

// ------------------------------------------------------------- hashing

/// First-occurrence positions and occurrence counts of distinct values.
(List<int>, List<int>) _distinct(Array array) {
  if (_byteValueIds(array) case (final ids, final count)?) {
    final positions = Int64List(count);
    final counts = Int64List(count);
    for (var i = ids.length - 1; i >= 0; i--) {
      positions[ids[i]] = i;
      counts[ids[i]]++;
    }
    return (positions, counts);
  }
  final keyAt = _hashKeys(array);
  final seen = <Object, int>{};
  final positions = <int>[];
  final counts = <int>[];
  for (var i = 0; i < array.length; i++) {
    final key = keyAt(i);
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
  final encodeNulls =
      _nullEncodingFlag(nullEncoding) || _hasLogicalValidity(array._storage);
  final keyAt = _hashKeys(array);
  final seen = <Object, int>{};
  final positions = <int>[];
  final indices = <int?>[];
  for (var i = 0; i < array.length; i++) {
    final key = keyAt(i);
    if (identical(key, _nullKey) && !encodeNulls) {
      indices.add(null);
      continue;
    }
    indices.add(
      seen.putIfAbsent(key, () {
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
    // Only null indices are filled; null dictionary values stay null.
    final n = array.length;
    final source = _concatArrays([
      _dictionaryDecode(array),
      fillArray == null
          ? _arrayOf([fill!.asDart()], dt.valueType)
          : _dictionaryDecode(fillArray),
    ]);
    final filled = _takeArray(source, [
      for (var i = 0; i < n; i++)
        array._isValid(i) ? i : (fillArray == null ? n : n + i),
    ]);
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
      !_isWideDecimal(type) &&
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
