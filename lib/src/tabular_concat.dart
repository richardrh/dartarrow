part of 'core.dart';

// Schema unification and table/batch concatenation, ported from Arrow C++
// (type.cc Field::MergeWith/UnifySchemas, table.cc ConcatenateTables and
// PromoteTableToSchema, record_batch.cc ConcatenateRecordBatches).

/// Concatenates [tables] chunk by chunk without copying values.
///
/// [promoteOptions] is `'none'` (schemas must be equal, ignoring metadata),
/// `'default'` (unify schemas: missing columns and null-typed columns become
/// nulls) or `'permissive'` (also widen numeric, decimal, binary, temporal,
/// list and dictionary types and cast columns). The result has the first
/// table's schema metadata.
Table concatTables(Iterable<Table> tables, {String promoteOptions = 'none'}) {
  final values = tables.toList();
  final options = promoteOptions == 'none'
      ? null
      : _MergeOptions.parse(promoteOptions);
  if (values.isEmpty) throw ArrowInvalid('Must pass at least one table');
  var inputs = values;
  if (options == null) {
    final first = values.first.schema;
    for (var i = 1; i < values.length; i++) {
      if (!values[i].schema.equals(first)) {
        throw ArrowInvalid('Schema at index $i was different');
      }
    }
  } else {
    final unified = _unifySchemas([
      for (final table in values) table.schema,
    ], options);
    inputs = [for (final table in values) _promoteTable(table, unified)];
  }
  final schema = inputs.first.schema;
  var rows = 0;
  for (final table in inputs) {
    rows = _checkedLengthAdd(rows, table.numRows);
  }
  return Table._(schema, [
    for (var i = 0; i < schema.length; i++)
      ChunkedArray([
        for (final table in inputs) ...table.columns[i].chunks,
      ], type: schema.fields[i].type),
  ], rows);
}

/// Concatenates [batches] into one batch whose columns are single arrays.
/// Schemas must be equal ignoring metadata; the first batch's is kept.
RecordBatch concatBatches(Iterable<RecordBatch> batches) {
  final values = batches.toList();
  if (values.isEmpty) throw ArrowInvalid('Must pass at least one recordbatch');
  final schema = values.first.schema;
  var rows = 0;
  for (var i = 0; i < values.length; i++) {
    if (!values[i].schema.equals(schema)) {
      throw ArrowInvalid(
        'Schema of RecordBatch index $i does not match index 0 schema',
      );
    }
    rows = _checkedLengthAdd(rows, values[i].numRows);
  }
  return RecordBatch._(schema, [
    for (var i = 0; i < schema.length; i++)
      concatArrays([for (final batch in values) batch.columns[i]]),
  ], rows);
}

/// Merges fields by name in first-seen order, as `pyarrow.unify_schemas`.
///
/// [promoteOptions] is `'default'` (only null types merge with other types)
/// or `'permissive'`. Field and schema metadata come from the first
/// occurrence; nullability is the union.
Schema unifySchemas(
  Iterable<Schema> schemas, {
  String promoteOptions = 'default',
}) => _unifySchemas(schemas.toList(), _MergeOptions.parse(promoteOptions));

final class _MergeOptions {
  const _MergeOptions({
    this.permissive = false,
    this.forDictionaryIndex = false,
  });

  factory _MergeOptions.parse(String value) => switch (value) {
    'default' => const _MergeOptions(),
    'permissive' => const _MergeOptions(permissive: true),
    _ => throw ArgumentError('Invalid promote_options: $value'),
  };

  final bool permissive;
  final bool forDictionaryIndex;

  bool get integerSign => permissive || forDictionaryIndex;
  bool get numericWidth => permissive || forDictionaryIndex;
}

Schema _unifySchemas(List<Schema> schemas, _MergeOptions options) {
  if (schemas.isEmpty) {
    throw ArrowInvalid('Must provide at least one schema to unify.');
  }
  final fields = <Field>[];
  final positions = <String, int>{};
  for (final schema in schemas) {
    if (schema.names.toSet().length != schema.length) {
      throw ArrowInvalid("Can't unify schema with duplicate field names.");
    }
    for (final field in schema.fields) {
      final i = positions[field.name];
      if (i == null) {
        positions[field.name] = fields.length;
        fields.add(field);
      } else {
        fields[i] = _mergeFields(fields[i], field, options);
      }
    }
  }
  return Schema(fields, metadata: schemas.first.metadata);
}

Field _mergeFields(Field left, Field right, _MergeOptions options) {
  if (left.equals(right)) return left;
  final DataType? type;
  try {
    type = _mergeTypes(left.type, right.type, options);
  } on ArgumentError catch (error) {
    final message =
        'Unable to merge: Field ${left.name} has incompatible types: '
        '${error.message}';
    throw error is ArrowInvalid
        ? ArrowInvalid(message)
        : ArrowTypeError(message);
  }
  if (type == null) {
    throw ArrowTypeError(
      'Unable to merge: Field ${left.name} has incompatible types',
    );
  }
  return Field(
    left.name,
    type,
    nullable:
        left.nullable ||
        right.nullable ||
        left.type is NullType ||
        right.type is NullType,
    metadata: left.metadata,
  );
}

DataType? _mergeTypes(DataType left, DataType right, _MergeOptions options) {
  if (left == right) return left;
  if (left is NullType) return right;
  if (right is NullType) return left;
  if (options.permissive && left is DictionaryType && right is DictionaryType) {
    return _mergeDictionaryTypes(left, right, options);
  }
  return _mergeTemporal(left, right, options) ??
      _mergeNumeric(left, right, options) ??
      _mergeBinary(left, right, options) ??
      _mergeNested(left, right, options);
}

DataType? _mergeTemporal(DataType left, DataType right, _MergeOptions options) {
  if (options.permissive) {
    if (left is DateType && right is DateType) {
      return const DateType(DateUnit.millisecond);
    }
    if (left is DurationType && right is DurationType) {
      return DurationType(_maxUnit(left.unit, right.unit));
    }
    if (left is TimeType && right is TimeType) {
      return TimeType(_maxUnit(left.unit, right.unit));
    }
  }
  if (left is TimestampType && right is TimestampType) {
    final a = left.timeZone ?? '';
    final b = right.timeZone ?? '';
    if (a.isEmpty != b.isEmpty) {
      throw ArrowTypeError(
        'Cannot merge timestamp with timezone and timestamp without timezone',
      );
    }
    if (a != b) {
      throw ArrowTypeError('Cannot merge timestamps with differing timezones');
    }
    if (options.permissive) {
      return TimestampType(
        _maxUnit(left.unit, right.unit),
        timeZone: left.timeZone,
      );
    }
  }
  return null;
}

TimeUnit _maxUnit(TimeUnit a, TimeUnit b) => a.index >= b.index ? a : b;

bool _isInteger(DataType t) => t is IntegerType && t.bitWidth <= 64;
bool _isSigned(DataType t) => _isInteger(t) && (t as IntegerType).signed;
bool _isUnsigned(DataType t) => _isInteger(t) && !(t as IntegerType).signed;

int _numericWidth(DataType t) => switch (t) {
  IntegerType(:final bitWidth) || FloatingType(:final bitWidth) => bitWidth,
  DecimalType(:final bitWidth) => bitWidth,
  _ => 0,
};

DecimalType _makeDecimal(int bitWidth, int precision, int scale) {
  final maximum = switch (bitWidth) {
    32 => 9,
    64 => 18,
    128 => 38,
    _ => 76,
  };
  if (precision < 1 || precision > maximum) {
    throw ArrowInvalid(
      'Decimal precision out of range [1, $maximum]: $precision',
    );
  }
  return DecimalType(precision, scale, bitWidth: bitWidth);
}

DecimalType _widenDecimals(
  DecimalType left,
  DecimalType right,
  _MergeOptions options,
) {
  if (!options.numericWidth && left.bitWidth != right.bitWidth) {
    throw ArrowTypeError(
      'Cannot promote decimal types without promote_numeric_width=true',
    );
  }
  final scale = math.max(left.scale, right.scale);
  final precision = math.max(
    left.precision + scale - left.scale,
    right.precision + scale - right.scale,
  );
  bool either(int width) => left.bitWidth == width || right.bitWidth == width;
  if (either(256) || precision > 38) return _makeDecimal(256, precision, scale);
  if (either(128) || precision > 18) return _makeDecimal(128, precision, scale);
  if (either(64) || precision > 9) return _makeDecimal(64, precision, scale);
  return _makeDecimal(32, precision, scale);
}

DataType? _mergeNumeric(DataType left, DataType right, _MergeOptions options) {
  var promoted = left;
  var other = right;
  var changed = false;
  if (options.permissive) {
    if (promoted is DecimalType && other is FloatingType) {
      promoted = other;
      changed = true;
    } else if (promoted is FloatingType && other is DecimalType) {
      other = promoted;
      changed = true;
    }
  }
  if (options.permissive &&
      (promoted is DecimalType && _isInteger(other) ||
          other is DecimalType && _isInteger(promoted))) {
    if (_isInteger(promoted)) (promoted, other) = (other, promoted);
    final integer = other as IntegerType;
    final digits = switch (integer.bitWidth) {
      8 => 3,
      16 => 5,
      32 => 10,
      _ => integer.signed ? 19 : 20,
    };
    final decimal = promoted as DecimalType;
    return _widenDecimals(
      decimal,
      _makeDecimal(decimal.bitWidth, digits - 1, 0),
      options,
    );
  }
  if (options.permissive && promoted is DecimalType && other is DecimalType) {
    return _widenDecimals(promoted, other, options);
  }
  if (options.integerSign &&
      (_isUnsigned(promoted) && _isSigned(other) ||
          _isSigned(promoted) && _isUnsigned(other))) {
    if (_isSigned(promoted)) (promoted, other) = (other, promoted);
    final unsigned = _numericWidth(promoted);
    final signed = _numericWidth(other);
    if (!options.numericWidth && unsigned < signed) {
      throw ArrowTypeError(
        'Cannot widen signed integers without promote_numeric_width=true',
      );
    }
    var width = math.max(unsigned, signed);
    if (unsigned >= signed) width++;
    return IntegerType(
      width > 32
          ? 64
          : width > 16
          ? 32
          : width > 8
          ? 16
          : 8,
    );
  }
  if (options.permissive &&
      (promoted is FloatingType && _isInteger(other) ||
          _isInteger(promoted) && other is FloatingType)) {
    if (_isInteger(promoted)) (promoted, other) = (other, promoted);
    final width = _numericWidth(other);
    other = FloatingType(
      width <= 8
          ? 16
          : width <= 16
          ? 32
          : 64,
    );
    changed = true;
  }
  if (options.numericWidth) {
    final width = math.max(_numericWidth(promoted), _numericWidth(other));
    int bucket() => width >= 64
        ? 64
        : width >= 32
        ? 32
        : width >= 16
        ? 16
        : 8;
    if (promoted is FloatingType && other is FloatingType) {
      return FloatingType(bucket() == 8 ? 16 : bucket());
    } else if (_isSigned(promoted) && _isSigned(other)) {
      return IntegerType(bucket());
    } else if (_isUnsigned(promoted) && _isUnsigned(other)) {
      return IntegerType(bucket(), signed: false);
    }
  }
  return changed ? promoted : null;
}

DataType _mergeDictionaryTypes(
  DictionaryType left,
  DictionaryType right,
  _MergeOptions options,
) {
  if (left.ordered != right.ordered) {
    throw ArrowTypeError(
      'Cannot merge ordered and unordered dictionary unless '
      'promote_dictionary_ordered=true',
    );
  }
  final indices = _mergeNumeric(
    left.indexType,
    right.indexType,
    _MergeOptions(permissive: options.permissive, forDictionaryIndex: true),
  );
  final values = _mergeTypes(left.valueType, right.valueType, options);
  if (indices != null && values != null) {
    return DictionaryType(
      indices,
      values,
      ordered: left.ordered && right.ordered,
    );
  }
  if (values != null) {
    throw ArrowTypeError('Could not merge dictionary index types');
  }
  throw ArrowTypeError('Could not merge dictionary value types');
}

bool _isString(DataType t) =>
    t is Utf8Type && t.offsetWidth != OffsetWidth.view;
bool _isBinary(DataType t) =>
    t is BinaryType && t.offsetWidth != OffsetWidth.view;
bool _isLargeBinaryLike(DataType t) =>
    t is Utf8Type && t.offsetWidth == OffsetWidth.large ||
    t is BinaryType && t.offsetWidth == OffsetWidth.large;

BinaryType _asBinary(DataType t) => _isLargeBinaryLike(t)
    ? const BinaryType(OffsetWidth.large)
    : const BinaryType();

DataType? _mergeBinary(DataType left, DataType right, _MergeOptions options) {
  if (!options.permissive) return null;
  bool baseBinary(DataType t) => _isString(t) || _isBinary(t);
  if (right is FixedSizeBinaryType && baseBinary(left)) return _asBinary(left);
  if (left is FixedSizeBinaryType && baseBinary(right)) return _asBinary(right);
  if (left is FixedSizeBinaryType && right is FixedSizeBinaryType) {
    return const BinaryType();
  }
  var promoted = left;
  var other = right;
  if (_isLargeBinaryLike(other) &&
      baseBinary(promoted) &&
      !_isLargeBinaryLike(promoted)) {
    (promoted, other) = (other, promoted);
  }
  if (_isString(promoted) && _isBinary(other) ||
      _isBinary(promoted) && _isString(other)) {
    return _asBinary(promoted);
  }
  if (_isString(promoted) && _isString(other)) {
    return const Utf8Type(OffsetWidth.large);
  }
  if (_isBinary(promoted) && _isBinary(other)) {
    return const BinaryType(OffsetWidth.large);
  }
  return null;
}

DataType? _mergeNested(DataType left, DataType right, _MergeOptions options) {
  Field mergeChild(Field a, Field b) =>
      _mergeFields(a, b.withName(a.name), options);
  if (left is FixedSizeListType && right is FixedSizeListType) {
    final value = mergeChild(left.valueField, right.valueField);
    return left.size == right.size
        ? FixedSizeListType(value, left.size)
        : ListType(value);
  }
  bool isList(DataType t) => t is ListType || t is FixedSizeListType;
  if (isList(left) && isList(right)) {
    final value = mergeChild(_listField(left), _listField(right));
    if (!options.permissive && !_sameListKind(left, right)) {
      throw ArrowTypeError('Cannot merge lists unless promote_list=true');
    }
    bool large(DataType t) =>
        t is ListType && !t.view && t.offsetWidth == OffsetWidth.large;
    return ListType(
      value,
      offsetWidth: large(left) || large(right)
          ? OffsetWidth.large
          : OffsetWidth.normal,
    );
  }
  if (left is MapType && right is MapType) {
    final key = mergeChild(left.keyField, right.keyField);
    final item = mergeChild(left.valueField, right.valueField);
    return MapType(
      key.withNullable(false),
      item,
      keysSorted: left.keysSorted && right.keysSorted,
    );
  }
  if (left is StructType && right is StructType) {
    final fields = [...left.fields];
    for (final field in right.fields) {
      final matches = [
        for (var i = 0; i < fields.length; i++)
          if (fields[i].name == field.name) i,
      ];
      if (matches.isEmpty) {
        fields.add(field);
      } else if (matches.length > 1) {
        throw ArrowInvalid(
          'Cannot merge field ${field.name} more than one field with same '
          'name exists',
        );
      } else {
        fields[matches.single] = _mergeFields(
          fields[matches.single],
          field,
          options,
        );
      }
    }
    return StructType(fields);
  }
  return null;
}

Field _listField(DataType t) =>
    t is ListType ? t.valueField : (t as FixedSizeListType).valueField;

bool _sameListKind(DataType a, DataType b) => a is ListType && b is ListType
    ? a.offsetWidth == b.offsetWidth && a.view == b.view
    : a.runtimeType == b.runtimeType;

Table _promoteTable(Table table, Schema schema) {
  final current = table.schema;
  if (current.equals(schema)) {
    return table.replaceSchemaMetadata(schema.metadata);
  }
  final columns = <ChunkedArray>[];
  ChunkedArray nulls(DataType type) => ChunkedArray([
    array(List<Object?>.filled(table.numRows, null), type: type),
  ], type: type);
  for (final field in schema.fields) {
    final indices = current.getAllFieldIndices(field.name);
    if (indices.isEmpty) {
      columns.add(nulls(field.type));
      continue;
    }
    if (indices.length > 1) {
      throw ArrowInvalid(
        'PromoteTableToSchema cannot handle schemas with duplicate fields: '
        '${field.name}',
      );
    }
    final source = current.fields[indices.single];
    if (!field.nullable && source.nullable) {
      throw ArrowTypeError(
        'Unable to promote field ${source.name}: it was nullable but the '
        'target schema was not.',
      );
    }
    if (source.type == field.type) {
      columns.add(table.columns[indices.single]);
    } else if (source.type is NullType) {
      columns.add(nulls(field.type));
    } else {
      columns.add(table.columns[indices.single].cast(field.type));
    }
  }
  return Table._(schema, columns, table.numRows);
}
