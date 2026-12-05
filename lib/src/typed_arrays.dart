part of 'core.dart';

// Type-specific accessors and `from_arrays` constructors that PyArrow puts
// on Array subclasses (ListArray, StructArray, MapArray, DictionaryArray,
// RunEndEncodedArray, UnionArray, BinaryArray, BooleanArray). Dart has one
// Array class: calling an accessor on an inapplicable type throws
// [ArrowTypeError].

ArrowTypeError _wrongType(String member, DataType type) =>
    ArrowTypeError('$member is not available on arrays of type $type');

/// A zero-copy primitive view over buffer [slot] of [array].
Array _bufferView(Array array, DataType type, int slot, int length) => Array._(
  type,
  length,
  array.offset,
  List.unmodifiable([null, array._physicalBuffers[slot]]),
  const [],
  null,
  array._owner ?? array,
);

bool _isListLike(DataType t) =>
    t is ListType || t is FixedSizeListType || t is MapType;

// --------------------------------------------------------------- lists

Array _listOffsets(Array array) {
  final t = array._storage;
  if (t is ListType || t is MapType) {
    final large = t is ListType && t.offsetWidth == OffsetWidth.large;
    final view = t is ListType && t.view;
    return _bufferView(
      array,
      large ? int64() : int32(),
      1,
      view ? array.length : array.length + 1,
    );
  }
  if (t is UnionType) {
    if (t.mode == UnionMode.sparse) {
      throw ArrowTypeError('Can only get value offsets for dense arrays');
    }
    return _bufferView(array, int32(), 2, array.length);
  }
  throw _wrongType('offsets', array.type);
}

Array _listSizes(Array array) {
  final t = array._storage;
  if (t is! ListType || !t.view) throw _wrongType('sizes', array.type);
  return _bufferView(
    array,
    t.offsetWidth == OffsetWidth.large ? int64() : int32(),
    2,
    array.length,
  );
}

Array _listValues(Array array) {
  final t = array._storage;
  if (_isListLike(t)) return array.children[0];
  if (t is RunEndEncodedType) return array.children[1];
  throw _wrongType('values', array.type);
}

/// Child start and length of list-like slot [i] (logical index).
(int, int) _childRange(Array array, int i) {
  final t = array._storage;
  final p = array.offset + i;
  if (t is FixedSizeListType) return (p * t.size, t.size);
  return _listRange(array, p);
}

Array _valueLengths(Array array) {
  final t = array._storage;
  if (!_isListLike(t)) throw _wrongType('valueLengths', array.type);
  final large = t is ListType && t.offsetWidth == OffsetWidth.large;
  return _arrayOf([
    for (var i = 0; i < array.length; i++)
      array._isValid(i) ? _childRange(array, i).$2 : null,
  ], large ? int64() : int32());
}

Array _valueParentIndices(Array array) {
  final t = array._storage;
  if (!_isListLike(t)) throw _wrongType('valueParentIndices', array.type);
  final out = <int>[];
  for (var i = 0; i < array.length; i++) {
    if (!array._isValid(i)) continue;
    final (_, size) = _childRange(array, i);
    for (var k = 0; k < size; k++) {
      out.add(i);
    }
  }
  return _arrayOf(out, int64());
}

Array _flattenList(Array array) {
  final t = array._storage;
  if (t is StructType) {
    throw ArrowTypeError('Use flattenFields() to flatten a struct array');
  }
  if (!_isListLike(t)) throw _wrongType('flatten', array.type);
  final child = array.children[0];
  if (array.nullCount == 0 && !(t is ListType && t.view)) {
    if (array.length == 0) return child.slice(0, 0);
    final (start, _) = _childRange(array, 0);
    final (last, size) = _childRange(array, array.length - 1);
    return child.slice(start, last + size - start);
  }
  final positions = <int>[];
  for (var i = 0; i < array.length; i++) {
    if (!array._isValid(i)) continue;
    final (start, size) = _childRange(array, i);
    for (var k = 0; k < size; k++) {
      positions.add(start + k);
    }
  }
  return _takeArray(child, positions);
}

// -------------------------------------------------------------- struct

int _structFieldIndex(Array array, Object indexOrName) {
  final t = array._storage as StructType;
  if (indexOrName is int) {
    final i = indexOrName < 0 ? indexOrName + t.fields.length : indexOrName;
    if (i < 0 || i >= t.fields.length) {
      throw RangeError('index out of bounds');
    }
    return i;
  }
  if (indexOrName is String) {
    var found = -1;
    for (var i = 0; i < t.fields.length; i++) {
      if (t.fields[i].name != indexOrName) continue;
      if (found >= 0) throw ArgumentError.value(indexOrName, 'name');
      found = i;
    }
    if (found < 0) throw ArgumentError.value(indexOrName, 'name');
    return found;
  }
  throw ArrowTypeError('Expected integer or string index');
}

/// Struct children over the parent's logical range, parent nulls applied.
List<Array> _flattenStruct(Array array) {
  if (array._storage is! StructType) {
    throw _wrongType('flattenFields', array.type);
  }
  final hasNulls = array.nullCount != 0;
  final positions = hasNulls
      ? [for (var i = 0; i < array.length; i++) array._isValid(i) ? i : null]
      : null;
  return [
    for (final child in array.children)
      positions == null
          ? child.slice(array.offset, array.length)
          : _takeArray(child.slice(array.offset, array.length), positions),
  ];
}

Array _fieldOf(Array array, Object indexOrName) {
  final t = array._storage;
  if (t is StructType) {
    return array.children[_structFieldIndex(array, indexOrName)].slice(
      array.offset,
      array.length,
    );
  }
  if (t is UnionType) {
    if (indexOrName is! int) {
      throw ArrowTypeError('Union fields are selected by position');
    }
    if (indexOrName < 0 || indexOrName >= t.fields.length) {
      throw ArgumentError('UnionArray does not have child $indexOrName');
    }
    final child = array.children[indexOrName];
    return t.mode == UnionMode.sparse
        ? child.slice(array.offset, array.length)
        : child;
  }
  throw _wrongType('field', array.type);
}

// ----------------------------------------------------------------- map

Array _mapEntriesField(Array array, int index, String member) {
  if (array._storage is! MapType) throw _wrongType(member, array.type);
  final entries = array.children[0];
  return entries.children[index].slice(entries.offset, entries.length);
}

// ---------------------------------------------- dictionary / run-end

Array _dictionaryIndices(Array array) {
  final t = array._storage;
  if (t is! DictionaryType) throw _wrongType('indices', array.type);
  return Array._(
    t.indexType,
    array.length,
    array.offset,
    List.unmodifiable([array._physicalBuffers[0], array._physicalBuffers[1]]),
    const [],
    null,
    array._owner ?? array,
  );
}

RunEndEncodedType _reeType(Array array, String member) {
  final t = array._storage;
  if (t is! RunEndEncodedType) throw _wrongType(member, array.type);
  return t;
}

int _findPhysicalOffset(Array array) {
  final t = _reeType(array, 'findPhysicalOffset');
  if (array.children[0].length == 0) return 0;
  return _runIndex(array, t, array.offset);
}

int _findPhysicalLength(Array array) {
  final t = _reeType(array, 'findPhysicalLength');
  if (array.length == 0) return 0;
  return _runIndex(array, t, array.offset + array.length - 1) -
      _runIndex(array, t, array.offset) +
      1;
}

// ------------------------------------------------- binary / boolean

int _totalValuesLength(Array array) {
  final t = array._storage;
  if (t is! BinaryType || t.offsetWidth == OffsetWidth.view) {
    throw _wrongType('totalValuesLength', array.type);
  }
  if (array.length == 0) return 0;
  return array._offsetAt(array.offset + array.length) -
      array._offsetAt(array.offset);
}

int _countBooleans(Array array, bool value, String member) {
  if (array._storage is! BooleanType) throw _wrongType(member, array.type);
  var count = 0;
  for (var i = 0; i < array.length; i++) {
    if ((array._rawValue(i) as _BooleanValue?)?.value == value) count++;
  }
  return count;
}

// ------------------------------------------------- from_arrays inputs

/// PyArrow `asarray`: Arrays are cast to [type] when it differs; other
/// iterables are converted.
Array _asArray(Object values, [DataType? type]) {
  if (values is Array) {
    return type == null || values.type == type ? values : values.cast(type);
  }
  if (values is Iterable) return array(values, type: type);
  throw ArrowTypeError(
    'Expected an Array or Iterable, got ${values.runtimeType}',
  );
}

/// Validity bitmap from a PyArrow-style mask (`true` = null), or null.
Uint8List? _maskValidity(Object? mask, int length) {
  if (mask == null) return null;
  final bits = mask is Array
      ? (mask._storage is BooleanType
            ? [
                for (var i = 0; i < mask.length; i++)
                  (mask._rawValue(i) as _BooleanValue?)?.value,
              ]
            : throw ArrowTypeError('Mask must be an array of type boolean'))
      : mask is Iterable
      ? [for (final v in mask) v as bool?]
      : throw ArrowTypeError('Mask must be an array of type boolean');
  if (bits.contains(null)) throw ArgumentError('Mask must not contain nulls');
  if (bits.length != length) {
    throw ArrowInvalid('Mask length ${bits.length} does not match $length');
  }
  if (!bits.contains(true)) return null;
  final validity = Uint8List((length + 7) ~/ 8);
  for (var i = 0; i < length; i++) {
    if (bits[i] == false) validity[i >> 3] |= 1 << (i & 7);
  }
  return validity;
}

/// Builds an array from validated parts, mapping invalid layouts to
/// [ArrowInvalid].
Array _assemble(
  DataType type,
  int length,
  List<Uint8List?> buffers,
  List<Array> children, [
  Array? dictionary,
]) {
  try {
    return Array.fromBuffers(
      type,
      length,
      [for (final b in buffers) b == null ? null : Buffer(b)],
      children: children,
      dictionary: dictionary,
    );
  } on ArrowInvalid {
    rethrow;
  } on ArrowTypeError {
    rethrow;
  } on RangeError {
    rethrow;
  } on ArgumentError catch (error) {
    throw ArrowInvalid('${error.message}');
  }
}

Array _listFromOffsets(
  Object offsets,
  Object values,
  DataType? type,
  Object? mask, {
  required bool large,
}) {
  final offsetType = large ? int64() : int32();
  final off = _asArray(offsets, offsetType);
  final child = _asArray(values);
  final listType = _checkListType(type, child, large: large, view: false);
  if (off.length == 0) {
    throw ArrowInvalid('List offsets must have non-zero length');
  }
  final n = off.length - 1;
  final raw = [
    for (var i = 0; i < off.length; i++)
      (off._rawValue(i) as _IntegerValue?)?.value.toInt(),
  ];
  if (raw.last == null) {
    throw ArrowInvalid('Last list offset should be non-null');
  }
  var validity = _maskValidity(mask, n);
  if (off.nullCount != 0) {
    if (mask != null) {
      throw ArrowInvalid(
        'Ambiguous to specify both validity map and offsets with nulls',
      );
    }
    validity = Uint8List((n + 7) ~/ 8);
    for (var i = 0; i < n; i++) {
      if (raw[i] != null) validity[i >> 3] |= 1 << (i & 7);
    }
    for (var i = n - 1; i >= 0; i--) {
      raw[i] ??= raw[i + 1];
    }
  }
  final resolved = raw.cast<int>();
  if (resolved.first < 0) {
    throw ArrowInvalid('Negative offsets in list array');
  }
  if (resolved.first > resolved.last) {
    throw ArrowInvalid('First offset larger than last offset in list array');
  }
  if (resolved.last - resolved.first > child.length) {
    throw ArrowInvalid(
      'Length spanned by list offsets (${resolved.last - resolved.first}) '
      'larger than values array (length ${child.length})',
    );
  }
  return _assemble(
    listType,
    n,
    [validity, _offsetsBytes(resolved, large ? 8 : 4)],
    [child],
  );
}

ListType _checkListType(
  DataType? type,
  Array child, {
  required bool large,
  required bool view,
}) {
  if (type == null) {
    return ListType(
      Field('item', child.type),
      offsetWidth: large ? OffsetWidth.large : OffsetWidth.normal,
      view: view,
    );
  }
  if (type is! ListType ||
      (type.offsetWidth == OffsetWidth.large) != large ||
      type.view != view) {
    final kind = '${large ? 'large ' : ''}list${view ? ' view' : ''}';
    throw ArrowTypeError('Expected $kind type, got $type');
  }
  if (type.valueField.type != child.type) {
    throw ArrowTypeError('Mismatching list value type');
  }
  return type;
}

Array _listViewFromArrays(
  Object offsets,
  Object sizes,
  Object values,
  DataType? type,
  Object? mask, {
  required bool large,
}) {
  final offsetType = large ? int64() : int32();
  final off = _asArray(offsets, offsetType);
  final sz = _asArray(sizes, offsetType);
  final child = _asArray(values);
  final listType = _checkListType(type, child, large: large, view: true);
  if (sz.length != off.length && sz.length != off.length - 1) {
    throw ArrowInvalid(
      'List sizes must have the same length as offsets or one less than '
      'offsets',
    );
  }
  final n = sz.length;
  var validity = _maskValidity(mask, n);
  final starts = <int>[];
  final lengths = <int>[];
  var anyNull = false;
  final nullBits = Uint8List((n + 7) ~/ 8);
  for (var i = 0; i < n; i++) {
    final o = (off._rawValue(i) as _IntegerValue?)?.value.toInt();
    final s = (sz._rawValue(i) as _IntegerValue?)?.value.toInt();
    if (o == null || s == null) {
      anyNull = true;
      starts.add(o ?? 0);
      lengths.add(s ?? 0);
    } else {
      nullBits[i >> 3] |= 1 << (i & 7);
      starts.add(o);
      lengths.add(s);
    }
  }
  if (anyNull) {
    if (mask != null) {
      throw ArrowInvalid(
        'Ambiguous to specify both validity map and offsets or sizes with '
        'nulls',
      );
    }
    validity = nullBits;
  }
  return _assemble(
    listType,
    n,
    [
      validity,
      _offsetsBytes(starts, large ? 8 : 4),
      _offsetsBytes(lengths, large ? 8 : 4),
    ],
    [child],
  );
}

Array _fixedSizeListFromArrays(
  Object values,
  int? listSize,
  DataType? type,
  Object? mask,
) {
  final child = _asArray(values);
  final FixedSizeListType listType;
  if (type != null) {
    if (listSize != null) {
      throw ArgumentError('Cannot specify both list_size and type');
    }
    if (type is! FixedSizeListType) {
      throw ArrowTypeError('Expected fixed size list type, got $type');
    }
    if (type.valueField.type != child.type) {
      throw ArrowTypeError('Mismatching list value type');
    }
    listType = type;
  } else {
    if (listSize == null) {
      throw ArgumentError('Should specify one of list_size and type');
    }
    if (listSize <= 0) {
      throw ArrowInvalid('list_size needs to be a strict positive integer');
    }
    listType = FixedSizeListType(Field('item', child.type), listSize);
  }
  final size = listType.size;
  if (size <= 0) {
    throw ArrowInvalid('list_size needs to be a strict positive integer');
  }
  if (child.length % size != 0) {
    throw ArrowInvalid(
      'The length of the values Array needs to be a multiple of the list_size',
    );
  }
  final n = child.length ~/ size;
  return _assemble(listType, n, [_maskValidity(mask, n)], [child]);
}

Array _mapFromArrays(
  Object offsets,
  Object keys,
  Object items,
  DataType? type,
  Object? mask,
) {
  final k = _asArray(keys);
  final v = _asArray(items);
  if (k.length != v.length) {
    throw ArrowInvalid('Map key and item arrays must be equal length');
  }
  if (k.nullCount != 0) {
    throw ArrowInvalid('Map cannot contain NULL valued keys');
  }
  final MapType mapType;
  if (type != null) {
    if (type is! MapType) throw ArrowTypeError('Expected map type, got $type');
    if (type.keyField.type != k.type || type.valueField.type != v.type) {
      throw ArrowTypeError('Mismatching map keys or items type');
    }
    mapType = type;
  } else {
    mapType = MapType(
      Field('key', k.type, nullable: false),
      Field('value', v.type),
    );
  }
  final entries = _assemble(
    mapType.entriesField.type,
    k.length,
    [null],
    [k, v],
  );
  final list = _listFromOffsets(
    offsets,
    entries,
    ListType(Field('entries', entries.type)),
    mask,
    large: false,
  );
  return _assemble(
    mapType,
    list.length,
    [list._physicalBuffers[0], list._physicalBuffers[1]],
    [entries],
  );
}

Array _structFromArrays(
  List<Object> arrays,
  List<String>? names,
  List<Field>? fields,
  Object? mask,
  DataType? type,
) {
  if (fields != null && type != null) {
    throw ArrowInvalid('Must pass either fields or type, not both');
  }
  if (type != null) {
    if (type is! StructType) {
      throw ArrowTypeError('Expected struct type, got $type');
    }
    fields = type.fields;
  }
  if (names == null && fields == null) {
    throw ArgumentError('Must pass either names or fields');
  }
  if (names != null && fields != null) {
    throw ArgumentError('Must pass either names or fields, not both');
  }
  final children = [for (final a in arrays) _asArray(a)];
  if (children.isEmpty && (names ?? fields!).isEmpty) {
    if (mask == null) return _assemble(StructType(const []), 0, [null], []);
    final n = mask is Array ? mask.length : (mask as Iterable).length;
    return _assemble(StructType(const []), n, [_maskValidity(mask, n)], []);
  }
  final count = (names ?? fields!).length;
  if (count != children.length) {
    throw ArrowInvalid('Mismatching number of field names and child arrays');
  }
  final resolved = names != null
      ? [for (var i = 0; i < count; i++) Field(names[i], children[i].type)]
      : fields!;
  for (var i = 0; i < count; i++) {
    if (resolved[i].type != children[i].type) {
      throw ArrowInvalid(
        'Struct child array #$i does not match type field: '
        '${children[i].type} vs ${resolved[i].type}',
      );
    }
  }
  final n = children.isEmpty ? 0 : children.first.length;
  if (children.any((c) => c.length != n)) {
    throw ArrowInvalid('Mismatching child array lengths');
  }
  return _assemble(StructType(resolved), n, [_maskValidity(mask, n)], children);
}

// ---------------------------------------------------------------- view

String _viewError(DataType from, DataType to, String reason) =>
    "Can't view array of type $from as $to: $reason";

/// Per-buffer layout tokens of a storage type (excluding children).
List<Object> _bufferLayout(DataType t) => switch (t) {
  NullType() => const [],
  BooleanType() => const ['bitmap', 'bitmap'],
  IntegerType() ||
  FloatingType() ||
  DecimalType() ||
  DateType() ||
  TimestampType() ||
  DurationType() ||
  TimeType() ||
  IntervalType() ||
  FixedSizeBinaryType() => ['bitmap', _byteWidth(t)],
  Utf8Type(:final offsetWidth) || BinaryType(:final offsetWidth) =>
    offsetWidth == OffsetWidth.view
        ? const ['bitmap', 16, 'variadic']
        : ['bitmap', offsetWidth == OffsetWidth.large ? 8 : 4, 'bytes'],
  ListType(:final offsetWidth, :final view) => [
    'bitmap',
    offsetWidth == OffsetWidth.large ? 8 : 4,
    if (view) offsetWidth == OffsetWidth.large ? 8 : 4,
  ],
  MapType() => const ['bitmap', 4],
  FixedSizeListType(:final size) => ['bitmap', 'fsl$size'],
  StructType() => const ['bitmap'],
  UnionType(:final mode) => ['union', 1, if (mode == UnionMode.dense) 4],
  RunEndEncodedType() => const ['ree'],
  DictionaryType(:final indexType) => _bufferLayout(indexType),
  ExtensionType(:final storageType) => _bufferLayout(storageType),
};

bool _layoutsCompatible(DataType from, DataType to) {
  final a = _physicalType(from);
  final b = _physicalType(to);
  if (b is DictionaryType && a is! DictionaryType) return false;
  if (!_listEquals(_bufferLayout(a), _bufferLayout(b))) return false;
  if (a is DictionaryType) {
    return b is! DictionaryType || _layoutsCompatible(a.valueType, b.valueType);
  }
  final fa = _childFields(a);
  final fb = _childFields(b);
  if (fa.length != fb.length) return false;
  for (var i = 0; i < fa.length; i++) {
    if (!_layoutsCompatible(fa[i].type, fb[i].type)) return false;
  }
  return true;
}

Array _viewAs(Array array, DataType target) {
  final from = array._storage;
  final to = _physicalType(target);
  if (from is NullType && to is! NullType) {
    throw ArrowInvalid(
      _viewError(array.type, target, 'not enough buffers for view type'),
    );
  }
  if (to is NullType && from is! NullType) {
    throw ArrowInvalid(
      _viewError(array.type, target, 'too many buffers for view type'),
    );
  }
  if (to is DictionaryType && from is! DictionaryType) {
    throw ArrowInvalid(
      _viewError(array.type, target, 'Cannot get view as dictionary type'),
    );
  }
  if (!_layoutsCompatible(array.type, target)) {
    throw ArrowInvalid(_viewError(array.type, target, 'incompatible layouts'));
  }
  return _viewUnchecked(array, target);
}

Array _viewUnchecked(Array array, DataType target) {
  final to = _physicalType(target);
  final from = array._storage;
  final childFields = _childFields(to);
  final dictionary = from is DictionaryType && to is DictionaryType
      ? _viewUnchecked(array.dictionary!, to.valueType)
      : null;
  return Array._(
    target,
    array.length,
    array.offset,
    array._physicalBuffers,
    List.unmodifiable([
      for (var i = 0; i < childFields.length; i++)
        _viewUnchecked(array.children[i], childFields[i].type),
    ]),
    dictionary,
    array._owner ?? array,
  );
}

// ---------------------------------------------- chunked dictionaries

ChunkedArray _unifyDictionaries(ChunkedArray values) {
  final dt = _dictionaryType(values.type);
  if (dt == null) return values;
  final dictionaries = [for (final c in values.chunks) c.dictionary!];
  if (dictionaries.isEmpty) return values;
  final combined = concatArrays(dictionaries);
  final seen = <Object, int>{};
  final positions = <int>[];
  final remaps = <List<int>>[];
  var base = 0;
  for (final d in dictionaries) {
    remaps.add([
      for (var i = 0; i < d.length; i++)
        seen.putIfAbsent(_hashKey(combined._rawValue(base + i)), () {
          positions.add(base + i);
          return positions.length - 1;
        }),
    ]);
    base += d.length;
  }
  final unified = _takeArray(combined, positions);
  final chunks = <Array>[];
  for (var c = 0; c < values.chunks.length; c++) {
    final chunk = values.chunks[c];
    final codes = _arrayOf([
      for (var i = 0; i < chunk.length; i++)
        switch (chunk._rawValue(i)) {
          null => null,
          final _Value raw => remaps[c][_dictionaryIndex(raw)],
        },
    ], dt.indexType);
    chunks.add(
      Array._(
        values.type,
        codes.length,
        0,
        codes._physicalBuffers,
        const [],
        unified,
      ),
    );
  }
  return ChunkedArray._(List.unmodifiable(chunks), values.type);
}

// ------------------------------------------- dictionary / run-end inputs

Array _dictionaryFromArrays(
  Object indices,
  Object dictionary,
  Object? mask,
  bool ordered,
) {
  final Array codes;
  if (indices is Array) {
    if (mask != null) {
      throw ArrowNotImplementedError(
        'mask not implemented with Arrow array inputs yet',
      );
    }
    codes = indices;
  } else if (mask == null) {
    codes = _asArray(indices);
  } else {
    final validity = _maskBools(mask);
    codes = array(indices as Iterable<Object?>, mask: validity);
  }
  final values = _asArray(dictionary);
  final indexType = codes._storage;
  if (indexType is! IntegerType || indexType.bitWidth > 64) {
    throw ArgumentError('Indices must be integer type');
  }
  final n = values.length;
  final raw = <_Value?>[];
  for (var i = 0; i < codes.length; i++) {
    final v = codes._rawValue(i) as _IntegerValue?;
    if (v != null && (v.value.isNegative || v.value >= BigInt.from(n))) {
      throw RangeError('Index ${v.value} out of bounds');
    }
    raw.add(v == null ? null : _DictionaryIndexValue(v.value));
  }
  return Array._fromRaw(
    DictionaryType(codes.type, values.type, ordered: ordered),
    raw,
    dictionary: values,
  );
}

List<bool> _maskBools(Object mask) {
  final values = mask is Array
      ? mask.toDartList()
      : (mask as Iterable).toList();
  if (values.contains(null)) throw ArgumentError('Mask must not contain nulls');
  return values.cast<bool>();
}

Array _reeFromArrays(Object runEnds, Object values, DataType? type) {
  RunEndEncodedType? reeType;
  if (type != null) {
    if (type is! RunEndEncodedType) {
      throw ArrowTypeError('Expected run-end encoded type, got $type');
    }
    reeType = type;
  }
  final ends = _asArray(runEnds, reeType?.runEndsField.type);
  final children = _asArray(values, reeType?.valuesField.type);
  final endType = ends._storage;
  if (endType is! IntegerType ||
      !endType.signed ||
      endType.bitWidth < 16 ||
      endType.bitWidth > 64) {
    throw ArrowInvalid('Run end type must be int16, int32 or int64');
  }
  if (ends.nullCount != 0) {
    throw ArrowInvalid('Null count must be 0 for run ends array');
  }
  final width = endType.bitWidth ~/ 8;
  var previous = 0;
  for (var k = 0; k < ends.length; k++) {
    final end = _runEndAt(ends, k, width);
    if (k == 0 && end <= 0) {
      throw ArrowInvalid(
        'All run ends must be greater than 0 but the first run end is $end',
      );
    }
    if (k > 0 && end <= previous) {
      throw ArrowInvalid(
        'Every run end must be strictly greater than the previous run end, '
        'but run_ends[$k] is $end and run_ends[${k - 1}] is $previous',
      );
    }
    previous = end;
  }
  if (children.length < ends.length) {
    throw ArrowInvalid(
      'Length of run_ends is greater than the length of values: '
      '${ends.length} > ${children.length}',
    );
  }
  return _assemble(
    reeType ??
        RunEndEncodedType(
          Field('run_ends', ends.type, nullable: false),
          Field('values', children.type),
        ),
    previous,
    const [null],
    [ends, children],
  );
}
