part of 'core.dart';

// Moving data between Dart and Arrow without a Dart object per value: typed
// list views of arrays, and builders that grow one value at a time.

TypedDataList<num> _typedList(Array array, bool zeroCopyOnly) {
  final type = array._storage;
  final length = array.length;
  void copying(String reason) {
    if (!zeroCopyOnly) return;
    throw ArrowInvalid(
      'Needed to copy ${array.type} $reason, but zeroCopyOnly was true',
    );
  }

  final width = switch (type) {
    BooleanType() => 0,
    IntegerType(:final bitWidth) when bitWidth > 64 => throw _wrongType(
      'toTypedList',
      array.type,
    ),
    IntegerType() ||
    FloatingType() ||
    DateType() ||
    TimeType() ||
    TimestampType() ||
    DurationType() => _byteWidth(type),
    _ => throw _wrongType('toTypedList', array.type),
  };
  if (array.nullCount > 0) {
    copying('with ${array.nullCount} nulls');
    if (type is! IntegerType && type is! FloatingType && type is! BooleanType) {
      throw ArrowInvalid(
        '${array.type} has no typed value for null; use fillNull or dropNull',
      );
    }
    final data = array._data;
    final signed = type is IntegerType && type.signed;
    final single = type is FloatingType && width < 8;
    final TypedDataList<double> out = single
        ? Float32List(length)
        : Float64List(length);
    for (var i = 0; i < length; i++) {
      final at = array.offset + i;
      out[i] = !array._isValid(i)
          ? double.nan
          : switch (type) {
              FloatingType() => _doubleAt(data, at, width),
              BooleanType() => _bitAt(array._physicalBuffers[1]!, at) ? 1 : 0,
              _ => switch (_intAt(data, at, width, signed)) {
                // A uint64 beyond int64.
                final v when !signed && v < 0 => BigInt.from(
                  v,
                ).toUnsigned(64).toDouble(),
                final v => v.toDouble(),
              },
            };
    }
    return out;
  }
  if (type is BooleanType) {
    copying('bits');
    final bits = array._physicalBuffers[1]!;
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      if (_bitAt(bits, array.offset + i)) out[i] = 1;
    }
    return out;
  }
  if (type is FloatingType && width == 2) {
    copying('to float32');
    final out = Float32List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _doubleAt(array._data, array.offset + i, 2);
    }
    return out;
  }
  final start = array.offset * width;
  var bytes = Uint8List.sublistView(
    array._physicalBuffers[1]!,
    start,
    start + length * width,
  );
  if (bytes.offsetInBytes % width != 0) {
    copying('in unaligned memory');
    bytes = Uint8List.fromList(bytes);
  }
  if (type is FloatingType) {
    return width == 4
        ? Float32List.sublistView(bytes)
        : Float64List.sublistView(bytes);
  }
  final signed = type is! IntegerType || type.signed;
  return switch (width) {
    1 => signed ? Int8List.sublistView(bytes) : bytes,
    2 => signed ? Int16List.sublistView(bytes) : Uint16List.sublistView(bytes),
    4 => signed ? Int32List.sublistView(bytes) : Uint32List.sublistView(bytes),
    _ => signed ? Int64List.sublistView(bytes) : Uint64List.sublistView(bytes),
  };
}

/// Builds an [Array] of [type] one value at a time.
///
/// ```dart
/// final prices = pa.ArrayBuilder(pa.float64());
/// prices
///   ..append(9.5)
///   ..append(null);
/// prices.finish(); // [9.5, null]
/// ```
///
/// Values convert as in `pa.array` and a value that does not fit [type]
/// raises its error at once, leaving the builder unchanged. Values are
/// encoded in blocks, so a large array never exists as Dart objects.
final class ArrayBuilder {
  /// [safe] is that of `pa.array`.
  ArrayBuilder(this.type, {this.safe = true});

  static const _blockSize = 8192;

  final DataType type;
  final bool safe;
  final List<Object?> _pending = [];
  final List<Array> _blocks = [];
  int _length = 0;

  /// Values appended since the last [finish].
  int get length => _length;

  /// Appends [value]; null appends a null.
  void append(Object? value) => _add(_checked(value));

  /// Appends every value of [values], or none if one does not fit.
  void appendAll(Iterable<Object?> values) =>
      [for (final value in values) _checked(value)].forEach(_add);

  /// Whether values are kept as [_Value]s: nested types, except around
  /// dictionaries, whose values are kept as scalars.
  late final bool _keepsRaw = switch (_physicalType(type)) {
    ListType() ||
    FixedSizeListType() ||
    StructType() ||
    MapType() ||
    UnionType() ||
    RunEndEncodedType() => !_typeNestsDictionary(type),
    _ => false,
  };

  /// What to store for [value]: itself if it can be encoded as it is, or a
  /// converted copy, which later changes to a given list or map do not affect.
  Object? _checked(Object? value) => switch ((type, value)) {
    (_, null) ||
    (Utf8Type(), String()) ||
    (BooleanType(), bool()) ||
    (FloatingType(), double()) ||
    (IntegerType(bitWidth: 64, signed: true), int()) => value,
    _ when _keepsRaw => _constructing(() {
      final raw = _nativeRaw(value, type, safe: safe);
      if (raw != null) _validateRawValue(type, raw);
      return raw;
    }),
    _ => array([value], type: type, safe: safe)[0],
  };

  void _add(Object? value) {
    _pending.add(value);
    _length++;
    if (_pending.length == _blockSize) _encodeBlock();
  }

  void _encodeBlock() {
    _blocks.add(
      _keepsRaw
          ? _encode(type, _pending.cast<_Value?>(), null)
          : array(_pending, type: type, safe: safe),
    );
    _pending.clear();
  }

  /// The array of the appended values; the builder is then empty again.
  Array finish() {
    if (_pending.isNotEmpty || _blocks.isEmpty) _encodeBlock();
    final result = _blocks.length == 1 ? _blocks.single : concatArrays(_blocks);
    _blocks.clear();
    _length = 0;
    return result;
  }
}

/// Builds a [RecordBatch] of [schema] one row at a time.
///
/// ```dart
/// final rows = pa.RecordBatchBuilder(
///   pa.schema([pa.field('id', pa.int64()), pa.field('name', pa.string())]),
/// );
/// rows
///   ..append({'id': 1, 'name': 'Ada'})
///   ..append([2, null]);
/// final batch = rows.finish();
/// ```
final class RecordBatchBuilder {
  RecordBatchBuilder(this.schema, {bool safe = true})
    : _columns = [
        for (final field in schema.fields) ArrayBuilder(field.type, safe: safe),
      ];

  final Schema schema;
  final List<ArrayBuilder> _columns;
  int _length = 0;

  /// Rows appended since the last [finish].
  int get length => _length;

  /// Appends [row]: a list with a value per field, or a map by field name in
  /// which absent fields are null. A row that does not fit the schema raises
  /// an error and is not added.
  void append(Object row) {
    final fields = schema.fields;
    final List<Object?> values;
    switch (row) {
      case final Map<String, Object?> map:
        for (final name in map.keys) {
          if (schema.getAllFieldIndices(name).length != 1) {
            throw ArgumentError.value(name, 'row', 'Not a unique field name');
          }
        }
        values = [for (final field in fields) map[field.name]];
      case final List<Object?> list:
        if (list.length != fields.length) {
          throw ArgumentError(
            'Row has ${list.length} values for ${fields.length} fields',
          );
        }
        values = list;
      default:
        throw ArgumentError.value(row, 'row', 'Expected a map or a list');
    }
    final checked = <Object?>[];
    for (var i = 0; i < fields.length; i++) {
      final value = _columns[i]._checked(values[i]);
      if (!fields[i].nullable &&
          (value == null || value is Scalar && !value.isValid)) {
        throw ArrowInvalid(
          "Column '${fields[i].name}' is declared non-nullable but contains "
          'nulls',
        );
      }
      checked.add(value);
    }
    for (var i = 0; i < fields.length; i++) {
      _columns[i]._add(checked[i]);
    }
    _length++;
  }

  /// The batch of the appended rows; the builder is then empty again.
  RecordBatch finish() {
    final rows = _length;
    _length = 0;
    return RecordBatch._(schema, [
      for (final column in _columns) column.finish(),
    ], rows);
  }
}
