part of 'core.dart';

// Column-editing rules shared by RecordBatch and Table, following PyArrow's
// `_Tabular` and Arrow C++'s AddColumn/SetColumn/RenameColumns checks.

Field _columnField(Object field, DataType type, {required bool batch}) {
  if (field is String) return Field(field, type);
  if (field is! Field) {
    throw ArrowTypeError('Expected a field name or Field');
  }
  if (field.type != type) {
    final message = 'Column data type does not match field data type';
    throw batch ? ArrowTypeError(message) : ArrowInvalid(message);
  }
  return field;
}

Array _batchColumn(Object column) => switch (column) {
  Array a => a,
  ChunkedArray c => c.combineChunks(),
  Iterable<Object?> values => array(values),
  _ => throw ArrowTypeError('Expected an Array or iterable column'),
};

ChunkedArray _tableColumn(Object column) => switch (column) {
  ChunkedArray c => c,
  Array a => ChunkedArray([a]),
  Iterable<Object?> chunks => ChunkedArray(chunks),
  _ => throw ArrowTypeError('Expected a ChunkedArray, Array or chunks'),
};

void _checkAddedLength(int length, int rows, String kind) {
  if (length != rows) {
    throw ArrowInvalid(
      "Added column's length must match $kind's length. "
      'Expected length $rows but got length $length',
    );
  }
}

/// [list] with [value] at [i]; `i == list.length` appends, as Arrow C++
/// SetColumn (the schema check rejects other out-of-range indices).
List<T> _withColumn<T>(List<T> list, int i, T value) =>
    i == list.length ? [...list, value] : ([...list]..[i] = value);

/// Sorted positions named by [columns] (a name or names); a missing or
/// ambiguous name is a KeyError. Repeated names drop their column once.
Set<int> _dropIndices(Schema schema, Object columns) {
  final names = switch (columns) {
    String name => [name],
    Iterable<Object?> names => names,
    _ => throw ArrowTypeError('Expected a column name or names'),
  };
  final result = <int>{};
  for (final name in names) {
    final i = name is String ? schema.getFieldIndex(name) : -1;
    if (i < 0) throw ArgumentError("Column '$name' not found");
    result.add(i);
  }
  return result;
}

Schema _renamedSchema(Schema schema, Object names, String kind) {
  final List<String> result;
  if (names is Map<String, String>) {
    result = [...schema.names];
    for (final MapEntry(:key, :value) in names.entries) {
      final indices = schema.getAllFieldIndices(key);
      if (indices.isEmpty) throw ArgumentError("Column '$key' not found");
      for (final i in indices) {
        result[i] = value;
      }
    }
  } else if (names is List<String>) {
    if (names.length != schema.length) {
      throw ArrowInvalid(
        'tried to rename a $kind of ${schema.length} columns but only '
        '${names.length} names were provided',
      );
    }
    result = names;
  } else {
    throw ArrowTypeError('names must be a List<String> or Map<String, String>');
  }
  return Schema([
    for (var i = 0; i < schema.length; i++)
      schema.fields[i].withName(result[i]),
  ]);
}

void _checkCastNames(Schema schema, Schema target, String kind) {
  final names = schema.names;
  final targetNames = target.names;
  var same = names.length == targetNames.length;
  for (var i = 0; same && i < names.length; i++) {
    same = names[i] == targetNames[i];
  }
  if (!same) {
    throw ArgumentError(
      "Target schema's field names are not matching the $kind's field "
      'names: $names, $targetNames',
    );
  }
}
