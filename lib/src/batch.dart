part of 'core.dart';

final class RecordBatch {
  RecordBatch._(this.schema, List<Array> columns, this.numRows)
    : columns = List.unmodifiable(columns) {
    if (numRows < 0 || columns.length != schema.length) {
      throw ArrowInvalid('Invalid batch shape');
    }
    for (var i = 0; i < columns.length; i++) {
      if (columns[i].length != numRows ||
          columns[i].type != schema.fields[i].type) {
        throw ArrowInvalid('Column $i does not match schema or row count');
      }
    }
  }
  factory RecordBatch.fromArrays(
    Iterable<Object?> arrays, {
    List<String>? names,
    Schema? schema,
    Map<Object, Object>? metadata,
  }) {
    _checkTabularOptions(names, schema, metadata);
    final values = arrays.toList();
    if (schema != null && values.length != schema.length) {
      throw ArgumentError('Schema and number of arrays unequal');
    }
    if (schema == null && names == null) {
      throw ArgumentError('Must pass names or schema');
    }
    if (schema == null && names!.length != values.length) {
      throw ArgumentError('Length of names does not match length of arrays');
    }
    final columns = <Array>[];
    for (var i = 0; i < values.length; i++) {
      final value = values[i];
      if (value == null) throw ArgumentError('Column $i must not be null');
      final type = schema?.fields[i].type;
      final column = value is Array
          ? (type != null && type != value.type ? value.cast(type) : value)
          : value is Iterable
          ? array(value, type: type)
          : throw ArgumentError('Expected array or iterable');
      columns.add(column);
    }
    for (final column in columns) {
      if (column.length != columns.first.length) {
        throw ArgumentError('Arrays were not all the same length');
      }
    }
    final resolved =
        schema ??
        Schema([
          for (var i = 0; i < columns.length; i++)
            Field(names![i], columns[i].type),
        ], metadata: metadata);
    return RecordBatch._(
      resolved,
      columns,
      columns.isEmpty ? 0 : columns.first.length,
    );
  }
  factory RecordBatch.fromDartMap(
    Map<String, Object?> data, {
    Schema? schema,
    Map<Object, Object>? metadata,
  }) {
    final names = schema?.names ?? data.keys.toList();
    final values = <Object?>[];
    for (final name in names) {
      if (!data.containsKey(name)) {
        throw ArgumentError('Missing column "$name"');
      }
      values.add(data[name]);
    }
    return RecordBatch.fromArrays(
      values,
      names: schema == null ? names : null,
      schema: schema,
      metadata: metadata,
    );
  }
  factory RecordBatch.fromDartList(
    List<Map<String, Object?>> rows, {
    Schema? schema,
    Map<Object, Object>? metadata,
  }) {
    final names =
        schema?.names ?? (rows.isEmpty ? <String>[] : rows.first.keys.toList());
    final result = RecordBatch.fromArrays(
      [
        for (final name in names) [for (final row in rows) row[name]],
      ],
      names: schema == null ? names : null,
      schema: schema,
      metadata: metadata,
    );
    // Like PyArrow, the row count comes from the columns: none, no rows.
    return RecordBatch._(
      result.schema,
      result.columns,
      names.isEmpty ? 0 : rows.length,
    );
  }
  factory RecordBatch.fromStructArray(Array array) {
    final type = array.type;
    if (type is! StructType) throw ArrowTypeError('Expected struct array');
    final hasParentNulls = array.nullCount != 0;
    return RecordBatch._(Schema(type.fields), [
      for (final child in array.children)
        if (hasParentNulls)
          _maskStructChild(array, child.slice(array.offset, array.length))
        else
          child.slice(array.offset, array.length),
    ], array.length);
  }
  final Schema schema;
  final List<Array> columns;
  final int numRows;
  int get numColumns => columns.length;

  /// PyArrow's `to_string(...)`: the schema, then up to [previewCols]
  /// column previews; [toString] previews 10 columns.
  String toArrowString({bool showMetadata = false, int previewCols = 0}) =>
      _formatTabular(
        'RecordBatch',
        schema,
        (i) => columns[i].toArrowString(indent: 0, skipNewLines: true),
        showMetadata: showMetadata,
        previewCols: previewCols,
      );

  @override
  String toString() => toArrowString(previewCols: 10);
  int get length => numRows;
  List<String> get columnNames => schema.names;
  Array column(Object indexOrName) => columns[_fieldIndex(schema, indexOrName)];
  Array operator [](Object indexOrName) => column(indexOrName);

  /// The schema field at [indexOrName] (negative indices count from the end).
  Field field(Object indexOrName) => schema.field(indexOrName);

  /// `(numRows, numColumns)`.
  (int, int) get shape => (numRows, numColumns);

  /// Sum of each column's [Array.nbytes].
  int get nbytes => columns.fold(0, (sum, c) => sum + _referencedBufferSize(c));

  /// Total size of every distinct buffer of every column, ignoring offsets.
  int getTotalBufferSize() => _totalBufferSize(columns);

  /// A copy with [column] inserted at [i]; [field] is a name or a [Field]
  /// whose type must equal the column's. Schema metadata is kept.
  RecordBatch addColumn(int i, Object field, Object column) {
    final value = _batchColumn(column);
    _checkAddedLength(value.length, numRows, 'record batch');
    final resolved = _columnField(field, value.type, batch: true);
    return RecordBatch._(
      schema.insert(i, resolved),
      [...columns]..insert(i, value),
      numRows,
    );
  }

  /// [addColumn] at the end.
  RecordBatch appendColumn(Object field, Object column) =>
      addColumn(numColumns, field, column);

  /// A copy with the column at [i] replaced; as in PyArrow,
  /// `i == numColumns` appends.
  RecordBatch setColumn(int i, Object field, Object column) {
    final value = _batchColumn(column);
    _checkAddedLength(value.length, numRows, 'record batch');
    final resolved = _columnField(field, value.type, batch: true);
    return RecordBatch._(
      schema.set(i, resolved),
      _withColumn(columns, i, value),
      numRows,
    );
  }

  /// A copy without the column at [i] (`0 <= i < numColumns`).
  RecordBatch removeColumn(int i) =>
      RecordBatch._(schema.remove(i), [...columns]..removeAt(i), numRows);

  /// A copy without the named column(s); [columns] is a name or names, each
  /// of which must identify exactly one column.
  RecordBatch dropColumns(Object columns) {
    final drop = _dropIndices(schema, columns);
    return RecordBatch._(
      Schema([
        for (var i = 0; i < numColumns; i++)
          if (!drop.contains(i)) schema.fields[i],
      ], metadata: schema.metadata),
      [
        for (var i = 0; i < numColumns; i++)
          if (!drop.contains(i)) this.columns[i],
      ],
      numRows,
    );
  }

  /// The columns as one struct array of this batch's fields.
  Array toStructArray() => numColumns == 0
      ? Array.fromBuffers(StructType(const []), numRows, const [null])
      : Array.fromBuffers(StructType(schema.fields), numRows, const [
          null,
        ], children: columns);

  /// Rows at [indices] (an integer Array or `Iterable<int?>`), as PyArrow
  /// `RecordBatch.take`. ChunkedArray indices throw
  /// [ArrowNotImplementedError], as in PyArrow.
  RecordBatch take(Object indices) {
    if (indices is ChunkedArray) {
      throw ArrowNotImplementedError(
        'Unsupported types for take operation: values=RecordBatch '
        'indices=ChunkedArray',
      );
    }
    return _selectRows(_tabularIndices(indices, numRows));
  }

  /// Rows where boolean [mask] (Array, ChunkedArray or `Iterable<bool?>`)
  /// is true, as PyArrow `RecordBatch.filter`; see [Table.filter].
  RecordBatch filter(Object mask, {String nullSelectionBehavior = 'drop'}) {
    if (mask is Expression) {
      return filter(
        _evaluateFilter(mask, schema, [
          for (final column in columns)
            ChunkedArray._(List.unmodifiable([column]), column.type),
        ], numRows),
      );
    }
    final emit = _emitNulls(nullSelectionBehavior);
    final bits = _tabularMask(mask, numRows);
    return _selectRows(_filterPositions(bits, 0, numRows, emit));
  }

  /// Rows sorted by [sorting], as PyArrow `RecordBatch.sort_by`; see
  /// [Table.sortBy].
  RecordBatch sortBy(Object sorting, {String? nullPlacement}) => _selectRows(
    _sortByPositions(
      schema,
      [
        for (final c in columns) ChunkedArray._(List.unmodifiable([c]), c.type),
      ],
      sorting,
      nullPlacement,
    ),
  );

  /// Rows without a null in any column, as PyArrow
  /// `RecordBatch.drop_null`; a batch without nulls is returned unchanged.
  RecordBatch dropNull() {
    final rows = _validRows(columns, numRows);
    return rows == null ? this : _selectRows(rows);
  }

  RecordBatch _selectRows(List<int?> positions) => RecordBatch._(schema, [
    for (final column in columns) _takeArray(column, positions),
  ], positions.length);

  RecordBatch select(Iterable<Object> columns) {
    final indices = columns.map((c) => _fieldIndex(schema, c)).toList();
    return RecordBatch._(
      Schema(indices.map((i) => schema.fields[i]), metadata: schema.metadata),
      indices.map((i) => this.columns[i]).toList(),
      numRows,
    );
  }

  RecordBatch slice([int offset = 0, int? length]) {
    final size = _tabularSliceLength(numRows, offset, length);
    return RecordBatch._(
      schema,
      columns.map((c) => c.slice(offset, size)).toList(),
      size,
    );
  }

  /// Renames every column from a `List<String>`, or the columns named by the
  /// keys of a `Map<String, String>` (all duplicates of a key are renamed).
  /// Schema metadata is dropped, as in PyArrow.
  RecordBatch renameColumns(Object names) => RecordBatch._(
    _renamedSchema(schema, names, 'record batch'),
    columns,
    numRows,
  );

  RecordBatch replaceSchemaMetadata(Map<Object, Object>? metadata) =>
      RecordBatch._(schema.withMetadata(metadata), columns, numRows);
  RecordBatch cast(Schema targetSchema, {bool safe = true}) {
    _checkCastNames(schema, targetSchema, 'record batch');
    return RecordBatch._(targetSchema, [
      for (var i = 0; i < numColumns; i++)
        columns[i].cast(targetSchema.fields[i].type, safe: safe),
    ], numRows);
  }

  Map<String, List<Object?>> toDartMap() => {
    for (var i = 0; i < numColumns; i++)
      schema.fields[i].name: columns[i].toDartList(),
  };
  List<Map<String, Object?>> toDartList() => [
    for (var row = 0; row < numRows; row++)
      {
        for (var i = 0; i < numColumns; i++)
          schema.fields[i].name: columns[i][row].asDart(),
      },
  ];
  bool equals(RecordBatch other, {bool checkMetadata = false}) {
    if (numRows != other.numRows ||
        !schema.equals(other.schema, checkMetadata: checkMetadata)) {
      return false;
    }
    for (var i = 0; i < numColumns; i++) {
      if (!columns[i].equals(other.columns[i])) return false;
    }
    return true;
  }

  void validate({bool full = false}) {
    for (final column in columns) {
      column.validate(full: full);
    }
  }
}

void _checkTabularOptions(
  List<String>? names,
  Schema? schema,
  Map<Object, Object>? metadata,
) {
  if (schema != null && names != null) {
    throw ArgumentError('Cannot pass both schema and names');
  }
  if (schema != null && metadata != null) {
    throw ArgumentError('Cannot pass both schema and metadata');
  }
}

int _tabularSliceLength(int rows, int offset, int? length) {
  if (offset < 0) throw RangeError.value(offset, 'offset');
  if (length != null && length < 0) throw ArgumentError.value(length, 'length');
  final available = offset >= rows ? 0 : rows - offset;
  return length == null || length > available ? available : length;
}

RecordBatch recordBatch(
  Object data, {
  List<String>? names,
  Schema? schema,
  Map<Object, Object>? metadata,
}) {
  if (data is Map<String, Object?>) {
    if (names != null) {
      throw ArgumentError('names is not supported for mappings');
    }
    return RecordBatch.fromDartMap(data, schema: schema, metadata: metadata);
  }
  if (data is Iterable<Object?>) {
    return RecordBatch.fromArrays(
      data,
      names: names,
      schema: schema,
      metadata: metadata,
    );
  }
  throw ArgumentError.value(data, 'data', 'Expected mapping or arrays');
}

Array _maskStructChild(Array parent, Array child) {
  if (child._storage is NullType || child.length == 0) return child;
  if (_hasLogicalValidity(child._storage)) {
    // Unions and run-end encoded arrays have no bitmap to mask.
    if (parent.nullCount == 0) return child;
    return _takeArray(child, [
      for (var i = 0; i < child.length; i++) parent._isValid(i) ? i : null,
    ]);
  }
  Uint8List? validity;
  if (child.offset == parent.offset && child.nullCount == 0) {
    // The parent bitmap already has exactly the required physical alignment.
    validity = parent._physicalBuffers.first;
  } else {
    final original = child._physicalBuffers.first;
    for (var i = 0; i < child.length; i++) {
      if (parent._isValid(i) || !child._isValid(i)) continue;
      if (validity == null) {
        final end = _checkedLengthAdd(child.offset, child.length);
        final bytes = end ~/ 8 + (end % 8 == 0 ? 0 : 1);
        validity = Uint8List(bytes);
        if (original == null) {
          validity.fillRange(0, bytes, 255);
          if (end % 8 != 0) validity[bytes - 1] &= (1 << (end % 8)) - 1;
        } else {
          validity.setRange(0, bytes, original);
        }
      }
      final physical = child.offset + i;
      validity[physical >> 3] &= ~(1 << (physical & 7));
    }
  }
  if (validity == null) return child;
  return Array._(
    child.type,
    child.length,
    child.offset,
    List<Uint8List?>.unmodifiable([
      validity.asUnmodifiableView(),
      ...child._physicalBuffers.skip(1),
    ]),
    child.children,
    child.dictionary,
    (parent, child),
  );
}
