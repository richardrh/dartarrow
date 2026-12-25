part of 'core.dart';

final class Table {
  Table._(this.schema, List<ChunkedArray> columns, this.numRows)
    : columns = List.unmodifiable(columns) {
    if (numRows < 0 || columns.length != schema.length) {
      throw ArrowInvalid('Invalid table shape');
    }
    for (var i = 0; i < columns.length; i++) {
      if (columns[i].length != numRows ||
          columns[i].type != schema.fields[i].type) {
        throw ArrowInvalid('Column $i does not match schema or row count');
      }
    }
  }
  factory Table.fromArrays(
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
    final columns = <ChunkedArray>[];
    for (var i = 0; i < values.length; i++) {
      final value = values[i];
      final type = schema?.fields[i].type;
      if (value == null) throw ArgumentError('Column $i must not be null');
      final chunked = value is ChunkedArray
          ? value
          : ChunkedArray([value], type: value is Array ? value.type : type);
      columns.add(
        type != null && type != chunked.type ? chunked.cast(type) : chunked,
      );
    }
    return Table._(
      schema ??
          Schema([
            for (var i = 0; i < columns.length; i++)
              Field(names![i], columns[i].type),
          ], metadata: metadata),
      columns,
      columns.isEmpty ? 0 : columns.first.length,
    );
  }
  factory Table.fromDartMap(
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
    return Table.fromArrays(
      values,
      names: schema == null ? names : null,
      schema: schema,
      metadata: metadata,
    );
  }
  factory Table.fromDartList(
    List<Map<String, Object?>> rows, {
    Schema? schema,
    Map<Object, Object>? metadata,
  }) => Table.fromBatches([
    RecordBatch.fromDartList(rows, schema: schema, metadata: metadata),
  ]);
  factory Table.fromBatches(Iterable<RecordBatch> batches, {Schema? schema}) {
    final values = batches.toList();
    if (schema == null && values.isEmpty) {
      throw ArgumentError('Must pass schema, or at least one RecordBatch');
    }
    schema ??= values.first.schema;
    var rows = 0;
    for (var i = 0; i < values.length; i++) {
      if (!schema.equals(values[i].schema)) {
        throw ArrowInvalid('Schema at index $i was different');
      }
      rows = _checkedLengthAdd(rows, values[i].numRows);
    }
    return Table._(schema, [
      for (var i = 0; i < schema.length; i++)
        ChunkedArray([
          for (final batch in values) batch.columns[i],
        ], type: schema.fields[i].type),
    ], rows);
  }

  /// One column per struct field, as PyArrow's `Table.from_struct_array`:
  /// an [Array] gives one chunk, a [ChunkedArray] one chunk per chunk (an
  /// empty one gives a single empty chunk).
  factory Table.fromStructArray(Object structArray) {
    if (structArray is Array) {
      return Table.fromBatches([RecordBatch.fromStructArray(structArray)]);
    }
    if (structArray is! ChunkedArray) {
      throw ArrowTypeError('Expected a struct Array or ChunkedArray');
    }
    final chunks = structArray.chunks.isEmpty
        ? [structArray.combineChunks()]
        : structArray.chunks;
    return Table.fromBatches(chunks.map(RecordBatch.fromStructArray));
  }
  final Schema schema;
  final List<ChunkedArray> columns;
  final int numRows;
  int get length => numRows;
  int get numColumns => columns.length;

  /// PyArrow's `to_string(...)`: the schema, then up to [previewCols]
  /// column previews; [toString] previews 10 columns.
  String toArrowString({bool showMetadata = false, int previewCols = 0}) =>
      _formatTabular(
        'Table',
        schema,
        (i) => columns[i].toArrowString(skipNewLines: true),
        showMetadata: showMetadata,
        previewCols: previewCols,
      );

  @override
  String toString() => toArrowString(previewCols: 10);
  List<String> get columnNames => schema.names;
  ChunkedArray column(Object indexOrName) =>
      columns[_fieldIndex(schema, indexOrName)];
  ChunkedArray operator [](Object indexOrName) => column(indexOrName);

  /// The schema field at [indexOrName] (negative indices count from the end).
  Field field(Object indexOrName) => schema.field(indexOrName);

  /// `(numRows, numColumns)`.
  (int, int) get shape => (numRows, numColumns);

  /// Sum of [Array.nbytes] over every chunk of every column.
  int get nbytes => columns.fold(0, (sum, c) => sum + c.nbytes);

  /// Total size of every distinct buffer of the table, ignoring offsets.
  int getTotalBufferSize() =>
      _totalBufferSize([for (final column in columns) ...column.chunks]);

  /// A copy with [column] (ChunkedArray, Array, or chunks) inserted at [i];
  /// [field] is a name or a [Field] whose type must equal the column's.
  Table addColumn(int i, Object field, Object column) {
    final value = _tableColumn(column);
    _checkAddedLength(value.length, numRows, 'table');
    final resolved = _columnField(field, value.type, batch: false);
    return Table._(
      schema.insert(i, resolved),
      [...columns]..insert(i, value),
      numRows,
    );
  }

  /// [addColumn] at the end.
  Table appendColumn(Object field, Object column) =>
      addColumn(numColumns, field, column);

  /// A copy with the column at [i] replaced; as in PyArrow,
  /// `i == numColumns` appends.
  Table setColumn(int i, Object field, Object column) {
    final value = _tableColumn(column);
    _checkAddedLength(value.length, numRows, 'table');
    final resolved = _columnField(field, value.type, batch: false);
    return Table._(
      schema.set(i, resolved),
      _withColumn(columns, i, value),
      numRows,
    );
  }

  /// A copy without the column at [i] (`0 <= i < numColumns`).
  Table removeColumn(int i) =>
      Table._(schema.remove(i), [...columns]..removeAt(i), numRows);

  /// A copy without the named column(s); [columns] is a name or names, each
  /// of which must identify exactly one column.
  Table dropColumns(Object columns) {
    final drop = _dropIndices(schema, columns);
    return Table._(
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

  /// Same as [dropColumns].
  Table drop(Object columns) => dropColumns(columns);

  /// Replaces each struct column by one column per child, named
  /// `parent.child` (see [Field.flatten]); parent nulls mask the children.
  /// Only one level is flattened.
  Table flatten() {
    final fields = <Field>[];
    final result = <ChunkedArray>[];
    for (var i = 0; i < numColumns; i++) {
      final field = schema.fields[i];
      if (field.type is! StructType) {
        fields.add(field);
        result.add(columns[i]);
        continue;
      }
      final flat = field.flatten();
      final split = [
        for (final chunk in columns[i].chunks)
          RecordBatch.fromStructArray(chunk).columns,
      ];
      for (var k = 0; k < flat.length; k++) {
        fields.add(flat[k]);
        result.add(
          ChunkedArray([
            for (final parts in split) parts[k],
          ], type: flat[k].type),
        );
      }
    }
    return Table._(Schema(fields, metadata: schema.metadata), result, numRows);
  }

  /// The rows as a struct ChunkedArray with one chunk per [toBatches] batch.
  ChunkedArray toStructArray({int? maxChunkSize}) => ChunkedArray([
    for (final batch in toBatches(maxChunkSize: maxChunkSize))
      batch.toStructArray(),
  ], type: StructType(schema.fields));

  /// A copy where every chunk of each dictionary column shares one
  /// dictionary (first-occurrence order) with transposed indices.
  Table unifyDictionaries() => Table._(schema, [
    for (final column in columns)
      if (column.type is DictionaryType && column.numChunks > 1)
        _unifiedDictionaryColumn(column)
      else
        column,
  ], numRows);

  /// Rows at [indices] (an integer Array, `Iterable<int?>` or ChunkedArray),
  /// as PyArrow `Table.take`. Null indices give null rows; out-of-range
  /// indices throw [RangeError]. Array and iterable indices give one chunk
  /// per column; ChunkedArray indices keep their chunk layout.
  Table take(Object indices) {
    final rows = _tabularIndices(indices, numRows).length;
    return Table._(schema, [for (final c in columns) c.take(indices)], rows);
  }

  /// Rows where boolean [mask] (Array, ChunkedArray or `Iterable<bool?>`) is
  /// true, as PyArrow `Table.filter`. [nullSelectionBehavior] `'drop'` skips
  /// null mask slots, `'emit_null'` emits a null row. The result is chunked
  /// at every boundary of the columns and mask; empty chunks are dropped.
  ///
  /// [mask] may also be an [Expression] over the columns.
  Table filter(Object mask, {String nullSelectionBehavior = 'drop'}) {
    if (mask is Expression) {
      mask = _evaluateFilter(mask, schema, columns, numRows);
      nullSelectionBehavior = 'drop';
    }
    final emit = _emitNulls(nullSelectionBehavior);
    final bits = _tabularMask(mask, numRows);
    return _selectSegments(
      _boundaries(mask is ChunkedArray ? mask : null),
      (start, length, _) => _filterPositions(bits, start, length, emit),
    );
  }

  /// Rows sorted by [sorting], as PyArrow `Table.sort_by`: a column name
  /// (ascending), or a list of `(name, order)` or `(name, order,
  /// nullPlacement)` records with order `'ascending'`/`'descending'` and
  /// placement `'at_end'` (default) or `'at_start'`. A non-null
  /// [nullPlacement] overrides every key's placement. Stable; one chunk.
  Table sortBy(Object sorting, {String? nullPlacement}) {
    final positions = _sortByPositions(schema, columns, sorting, nullPlacement);
    return Table._(schema, [
      for (final column in columns)
        ChunkedArray._(
          List.unmodifiable([_takeArray(_combine(column), positions)]),
          column.type,
        ),
    ], numRows);
  }

  /// Rows without a null in any column, as PyArrow `Table.drop_null`. A
  /// table without nulls is returned unchanged; otherwise the result is
  /// chunked at every column boundary, without empty chunks.
  Table dropNull() {
    if (columns.every((c) => c.nullCount == 0)) return this;
    return _selectSegments(
      _boundaries(),
      (_, length, segment) => _validRows(segment, length),
    );
  }

  Table select(Iterable<Object> columns) {
    final indices = columns.map((c) => _fieldIndex(schema, c)).toList();
    return Table._(
      Schema(indices.map((i) => schema.fields[i]), metadata: schema.metadata),
      indices.map((i) => this.columns[i]).toList(),
      numRows,
    );
  }

  Table slice([int offset = 0, int? length]) => Table._(
    schema,
    columns.map((c) => c.slice(offset, length)).toList(),
    _tabularSliceLength(numRows, offset, length),
  );

  /// Renames every column from a `List<String>`, or the columns named by the
  /// keys of a `Map<String, String>` (all duplicates of a key are renamed).
  /// Schema metadata is dropped, as in PyArrow.
  Table renameColumns(Object names) =>
      Table._(_renamedSchema(schema, names, 'table'), columns, numRows);

  Table replaceSchemaMetadata(Map<Object, Object>? metadata) =>
      Table._(schema.withMetadata(metadata), columns, numRows);
  Table combineChunks() => Table._(schema, [
    for (final column in columns) ChunkedArray([column.combineChunks()]),
  ], numRows);

  /// Groups rows by the columns named [keys] (a name or a list of names), as
  /// PyArrow's `group_by`; call [TableGroupBy.aggregate] on the result.
  /// Groups keep the order of their first rows.
  TableGroupBy groupBy(Object keys) => TableGroupBy._(
    this,
    List.unmodifiable(switch (keys) {
      final String name => [name],
      Iterable<String>() => keys,
      Iterable() => keys.cast<String>(),
      _ => throw ArgumentError.value(keys, 'keys', 'Expected column names'),
    }),
  );

  /// Joins [rightTable] on equal [keys] (a name or names; [rightKeys] names
  /// the right ones if they differ), as PyArrow's `Table.join`. [joinType] is
  /// `left semi`, `right semi`, `left anti`, `right anti`, `inner`,
  /// `left outer`, `right outer` or `full outer`. Null keys never match.
  /// With [coalesceKeys] the keys appear once; a column whose name is also
  /// output by the other side gets [leftSuffix] or [rightSuffix].
  ///
  /// Rows match only if [filterExpression] holds too; it refers to columns
  /// of either table that the other does not have.
  ///
  /// Rows come in left row order, each with its matches in right row order,
  /// then unmatched right rows; PyArrow's order is unspecified. Payload
  /// columns may be of any type (PyArrow refuses nested ones).
  Table join(
    Table rightTable,
    Object keys, {
    Object? rightKeys,
    String joinType = 'left outer',
    String? leftSuffix,
    String? rightSuffix,
    bool coalesceKeys = true,
    Expression? filterExpression,
  }) => _hashJoin(
    this,
    rightTable,
    keys,
    rightKeys,
    joinType,
    leftSuffix,
    rightSuffix,
    coalesceKeys,
    filterExpression,
  );

  /// For each row, the right row with equal [by] keys (a name or names) whose
  /// [on] key is nearest, as PyArrow's `Table.join_asof`: a positive
  /// [tolerance] looks ahead up to that far, otherwise behind. Both tables
  /// must be sorted by [on]. Gives every left column, then the right columns
  /// other than [rightOn] and [rightBy].
  Table joinAsof(
    Table rightTable,
    String on,
    Object by,
    int tolerance, {
    String? rightOn,
    Object? rightBy,
  }) => _asofJoin(this, rightTable, on, by, tolerance, rightOn, rightBy);

  Table cast(Schema targetSchema, {bool safe = true}) {
    _checkCastNames(schema, targetSchema, 'table');
    return Table._(targetSchema, [
      for (var i = 0; i < numColumns; i++)
        columns[i].cast(targetSchema.fields[i].type, safe: safe),
    ], numRows);
  }

  List<RecordBatch> toBatches({int? maxChunkSize}) {
    if (maxChunkSize != null && maxChunkSize <= 0) {
      throw ArgumentError.value(maxChunkSize, 'maxChunkSize');
    }
    final result = <RecordBatch>[];
    if (numRows == 0) return result;
    final indices = List<int>.filled(numColumns, 0);
    final offsets = List<int>.filled(numColumns, 0);
    var row = 0;
    while (row < numRows) {
      var count = maxChunkSize == null || maxChunkSize > numRows - row
          ? numRows - row
          : maxChunkSize;
      for (var i = 0; i < numColumns; i++) {
        final chunks = columns[i].chunks;
        final available = chunks[indices[i]].length - offsets[i];
        if (available < count) count = available;
      }
      if (numColumns == 0) {
        result.add(
          RecordBatch.fromStructArray(
            Array.fromBuffers(StructType([]), count, [null]),
          ).replaceSchemaMetadata(schema.metadata),
        );
      } else {
        result.add(
          RecordBatch.fromArrays([
            for (var i = 0; i < numColumns; i++)
              columns[i].chunks[indices[i]].slice(offsets[i], count),
          ], schema: schema),
        );
      }
      for (var i = 0; i < numColumns; i++) {
        offsets[i] += count;
        if (offsets[i] == columns[i].chunks[indices[i]].length) {
          indices[i]++;
          offsets[i] = 0;
        }
      }
      row += count;
    }
    return result;
  }

  Map<String, List<Object?>> toDartMap() => {
    for (var i = 0; i < numColumns; i++)
      schema.fields[i].name: columns[i].toDartList(),
  };
  List<Map<String, Object?>> toDartList() => [
    for (final batch in toBatches()) ...batch.toDartList(),
  ];
  bool equals(Table other, {bool checkMetadata = false}) {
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
      for (final chunk in column.chunks) {
        chunk.validate(full: full);
      }
    }
  }
}

Table table(
  Object data, {
  List<String>? names,
  Schema? schema,
  Map<Object, Object>? metadata,
}) {
  if (data is Map<String, Object?>) {
    if (names != null) {
      throw ArgumentError('names is not supported for mappings');
    }
    return Table.fromDartMap(data, schema: schema, metadata: metadata);
  }
  if (data is Iterable<Object?>) {
    return Table.fromArrays(
      data,
      names: names,
      schema: schema,
      metadata: metadata,
    );
  }
  throw ArgumentError.value(data, 'data', 'Expected mapping or arrays');
}

ChunkedArray _unifiedDictionaryColumn(ChunkedArray column) {
  // Concatenation unifies the dictionaries; slicing back restores the
  // original chunk boundaries over the shared dictionary.
  final combined = concatArrays(column.chunks);
  final chunks = <Array>[];
  var start = 0;
  for (final chunk in column.chunks) {
    chunks.add(combined.slice(start, chunk.length));
    start += chunk.length;
  }
  return ChunkedArray(chunks, type: column.type);
}
