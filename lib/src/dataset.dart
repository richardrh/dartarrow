part of 'core.dart';

// PyArrow's `pyarrow.dataset`: tables spread over many files, read by column
// and filter. The formats are in dataset_format.dart and writing is in
// dataset_write.dart.

// ------------------------------------------------------------- fragments --

/// A part of a dataset that is read by itself, as PyArrow's `Fragment`.
sealed class Fragment {
  Fragment._(this.partitionExpression);

  /// What is known of every row, such as `(year == 2024)`.
  final Expression partitionExpression;

  /// The columns stored in this fragment.
  Schema get physicalSchema;

  String get _name;

  /// The stored [columns] in batches of up to [batchSize] rows. Rows that
  /// [filter], over [schema], cannot accept may be left out. Files opened are
  /// added to [files], for the caller to close: an iteration that stops early
  /// does not run the end of a generator.
  Iterable<RecordBatch> _read(
    List<String> columns,
    int batchSize,
    Expression? filter,
    Schema schema,
    List<InputFile> files,
  );

  /// The number of rows if known without reading data.
  int? get _numRows;

  /// See [Dataset.scanner]; [schema] is what to read the fragment as, by
  /// default [physicalSchema].
  Scanner scanner({
    Schema? schema,
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) => Scanner._(
    schema ?? physicalSchema,
    (_) => [this],
    columns,
    filter,
    batchSize,
  );

  /// See [Dataset.toTable].
  Table toTable({
    Schema? schema,
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) => scanner(
    schema: schema,
    columns: columns,
    filter: filter,
    batchSize: batchSize,
  ).toTable();

  /// See [Dataset.toBatches].
  Iterable<RecordBatch> toBatches({
    Schema? schema,
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) => scanner(
    schema: schema,
    columns: columns,
    filter: filter,
    batchSize: batchSize,
  ).toBatches();

  /// The first [numRows] rows.
  Table head(int numRows, {Object? columns, Expression? filter}) =>
      scanner(columns: columns, filter: filter).head(numRows);

  /// The rows at [indices].
  Table take(Object indices, {Object? columns, Expression? filter}) =>
      scanner(columns: columns, filter: filter).take(indices);

  int countRows({Expression? filter}) => scanner(filter: filter).countRows();
}

/// Rows in memory, as PyArrow's `InMemoryFragment`.
final class InMemoryFragment extends Fragment {
  InMemoryFragment._(this._rows) : super._(Expression.scalar(true));
  final Table _rows;

  @override
  Schema get physicalSchema => _rows.schema;
  @override
  String get _name => 'in-memory';
  @override
  int get _numRows => _rows.numRows;

  @override
  Iterable<RecordBatch> _read(
    List<String> columns,
    int batchSize,
    Expression? filter,
    Schema schema,
    List<InputFile> files,
  ) => columns.isEmpty
      ? [RecordBatch._(Schema(const []), const [], _rows.numRows)]
      : _rows.select(columns).toBatches(maxChunkSize: batchSize);

  @override
  String toString() => 'InMemoryFragment';
}

/// A file of a dataset, as PyArrow's `FileFragment`.
base class FileFragment extends Fragment {
  FileFragment._(
    this.path,
    this.filesystem,
    this.format, [
    Expression? partitionExpression,
    this._schema,
  ]) : super._(partitionExpression ?? Expression.scalar(true));

  final String path;
  final FileSystem filesystem;
  final FileFormat format;
  Schema? _schema;

  @override
  Schema get physicalSchema => _schema ??= format.inspect(path, filesystem);
  @override
  String get _name => path;

  /// Opens the file.
  InputFile open() => filesystem.openInputFile(path);

  InputFile _open(List<InputFile> files) {
    final file = open();
    files.add(file);
    return file;
  }

  @override
  int? get _numRows => null;

  @override
  Iterable<RecordBatch> _read(
    List<String> columns,
    int batchSize,
    Expression? filter,
    Schema schema,
    List<InputFile> files,
  ) => format._read(this, columns, batchSize, schema, files);

  @override
  String toString() => '$runtimeType(path=$path)';
}

/// A row group of a [ParquetFileFragment].
final class RowGroupInfo {
  RowGroupInfo._(this.id, this.metadata, this._schema);

  /// Its index in the file.
  final int id;
  final RowGroupMetaData metadata;
  final Schema _schema;

  int get numRows => metadata.numRows;
  int get totalByteSize => metadata.totalByteSize;

  /// The `min` and `max` of each column whose bounds the file gives.
  Map<String, ({Object? min, Object? max})> get statistics => {
    for (final field in _schema.fields)
      if (_parquetKnown(metadata, _FieldExpression([field.name]), field.type)
          case _Known(:final min?, :final max?))
        field.name: (min: min.asDart(), max: max.asDart()),
  };

  @override
  String toString() => 'RowGroupInfo($id)';
}

/// A Parquet file of a dataset, or some of its row groups, as PyArrow's
/// `ParquetFileFragment`.
final class ParquetFileFragment extends FileFragment {
  ParquetFileFragment._(
    super.path,
    super.filesystem,
    ParquetFileFormat super.format, [
    super.partitionExpression,
    super.schema,
    this._groups,
    this._metadata,
  ]) : super._();

  /// The row groups to read; null for all.
  final List<int>? _groups;
  FileMetaData? _metadata;

  T _opened<T>(T Function(ParquetFile file) body) {
    final file = ParquetFile(open());
    try {
      _metadata ??= file.metadata;
      _schema ??= file.schemaArrow;
      return body(file);
    } finally {
      file.close();
    }
  }

  /// The file's footer.
  FileMetaData get metadata => _metadata ?? _opened((file) => file.metadata);

  @override
  Schema get physicalSchema => _schema ?? _opened((file) => file.schemaArrow);

  List<int> get _selected =>
      _groups ?? [for (var i = 0; i < metadata.numRowGroups; i++) i];

  int get numRowGroups => _selected.length;

  List<RowGroupInfo> get rowGroups => [
    for (final i in _selected)
      RowGroupInfo._(i, metadata.rowGroup(i), physicalSchema),
  ];

  /// The selected row groups in which some row may match [filter], over
  /// fields of [schema].
  List<int> _matching(Expression? filter, Schema schema) {
    if (filter == null) return _selected;
    final constants = _constantsOf(partitionExpression);
    return [
      for (final i in _selected)
        if (_mayMatch(filter, (field) {
          if (field.path case [final String name]) {
            if (constants[name] case final value?) {
              return _Known.constant(value);
            }
          }
          final stored = field._find(physicalSchema);
          // Another type may order values differently.
          return stored == null || stored.type != field._find(schema)?.type
              ? null
              : _parquetKnown(metadata.rowGroup(i), field, stored.type);
        }))
          i,
    ];
  }

  ParquetFileFragment _with(List<int> groups) => ParquetFileFragment._(
    path,
    filesystem,
    format as ParquetFileFormat,
    partitionExpression,
    physicalSchema,
    groups,
    _metadata,
  );

  /// This file with only the row groups [rowGroupIds], or those that may
  /// have rows matching [filter] over the fields of [schema], by default
  /// [physicalSchema].
  ParquetFileFragment subset({
    Expression? filter,
    List<int>? rowGroupIds,
    Schema? schema,
  }) {
    if ((filter == null) == (rowGroupIds == null)) {
      throw ArgumentError('Give either a filter or rowGroupIds');
    }
    if (rowGroupIds == null) {
      return _with(_matching(filter, schema ?? physicalSchema));
    }
    for (final id in rowGroupIds) {
      if (id < 0 || id >= metadata.numRowGroups) {
        throw RangeError(
          '$path only has ${metadata.numRowGroups} row groups, not index $id',
        );
      }
    }
    return _with(List.unmodifiable(rowGroupIds));
  }

  /// One fragment per row group that may have rows matching [filter].
  List<ParquetFileFragment> splitByRowGroup({
    Expression? filter,
    Schema? schema,
  }) => [
    for (final i in _matching(filter, schema ?? physicalSchema)) _with([i]),
  ];

  @override
  int get _numRows =>
      _selected.fold(0, (sum, i) => sum + metadata.rowGroup(i).numRows);

  @override
  Iterable<RecordBatch> _read(
    List<String> columns,
    int batchSize,
    Expression? filter,
    Schema schema,
    List<InputFile> files,
  ) sync* {
    final file = ParquetFile(_open(files));
    _metadata ??= file.metadata;
    _schema ??= file.schemaArrow;
    for (final i in _matching(filter, schema)) {
      yield* file.iterBatches(
        batchSize: batchSize,
        rowGroups: [i],
        columns: columns,
      );
    }
  }
}

/// What the statistics of row group [group] say about [field] of [type]: a
/// column, or a field of structs.
_Known? _parquetKnown(
  RowGroupMetaData group,
  _FieldExpression field,
  DataType type,
) {
  final path = field.path.join('.');
  final column = group._columns
      .where((column) => column.pathInSchema == path)
      .firstOrNull;
  final stats = column?.statistics;
  if (column == null || stats == null) return null;
  if (stats.nullCount == group.numRows) return const _Known(values: false);
  final bounds =
      stats.hasMinMax && type is! DictionaryType && type is! ExtensionType
      ? _pqBoundsArray(stats._element!, type, [stats.minRaw!, stats.maxRaw!])
      : null;
  return _Known(min: bounds?[0], max: bounds?[1], nulls: stats.nullCount != 0);
}

// --------------------------------------------------------------- scanner --

const _scanBatchSize = 131072;

final _scanFields = [
  Field('__fragment_index', int32()),
  Field('__batch_index', int32()),
  Field('__last_in_fragment', const BooleanType()),
  Field('__filename', const Utf8Type()),
];

/// A batch with the fragment it came from.
typedef TaggedRecordBatch = ({RecordBatch recordBatch, Fragment fragment});

/// A column of a scan's result.
typedef _Output = ({Field field, Expression value});

/// A read of some columns and rows of a dataset, as PyArrow's `Scanner`.
/// Nothing is read before it is asked for rows, and each request reads
/// again.
final class Scanner {
  factory Scanner._(
    Schema dataset,
    Iterable<Fragment> Function(Expression? filter) fragments,
    Object? columns,
    Expression? filter,
    int batchSize,
  ) {
    if (batchSize <= 0) {
      throw ArrowInvalid('BatchSize must be greater than 0, got $batchSize');
    }
    final empty = [
      for (final field in dataset.fields) chunkedArray([], type: field.type),
    ];
    if (filter != null) _evaluateFilter(filter, dataset, empty, 0);
    final full = Schema([...dataset.fields, ..._scanFields]);
    final fullEmpty = [
      ...empty,
      for (final field in _scanFields) chunkedArray([], type: field.type),
    ];
    _Output named(String name) {
      // A dotted path leads into structs unless a column has that name.
      final whole = _FieldExpression([name]);
      final path = full.getAllFieldIndices(name).isEmpty && name.contains('.')
          ? _FieldExpression(name.split('.'))
          : whole;
      final DataType type;
      try {
        type = path._typeIn(full);
      } on ArrowInvalid {
        whole._typeIn(full);
        rethrow;
      }
      return (
        field: path.path.length == 1
            ? full.fields[path._resolve(full).single]
            : Field(path.path.last as String, type),
        value: path,
      );
    }

    final outputs = switch (columns) {
      null => [
        for (final (i, field) in dataset.fields.indexed)
          (field: field, value: _FieldExpression([i])),
      ],
      final Map<String, Object?> map => [
        for (final MapEntry(:key, :value) in map.entries)
          (
            field: switch (value) {
              final _FieldExpression source when source.path.length == 1 =>
                dataset.fields[source._resolve(dataset).single].withName(key),
              final Expression value => Field(
                key,
                _evaluateColumn(value, dataset, empty, 0).type,
              ),
              _ => throw ArrowTypeError(
                "Expected an Expression for a 'column' map value, got "
                '${value.runtimeType} instead',
              ),
            },
            value: value! as Expression,
          ),
      ],
      final Iterable<Object?> names => [
        for (final name in names)
          name is String
              ? named(name)
              : throw ArrowTypeError(
                  'Expected column names, got ${name.runtimeType}',
                ),
      ],
      _ => throw ArrowTypeError(
        'Expected a list or map for columns, got ${columns.runtimeType}',
      ),
    };
    final scanner = Scanner._of(
      dataset,
      full,
      Schema([
        for (final output in outputs) output.field,
      ], metadata: dataset.metadata),
      outputs,
      fragments,
      filter,
      batchSize,
    );
    for (final (:field, :value) in outputs) {
      // Reports what cannot be computed before anything is read.
      final type = _evaluateColumn(value, full, fullEmpty, 0).type;
      assert(type == field.type, '$type is not ${field.type}');
    }
    return scanner;
  }

  Scanner._of(
    this.datasetSchema,
    this._full,
    this.projectedSchema,
    this._outputs,
    this._fragments,
    this._filter,
    this._batchSize,
  );

  /// See [Dataset.scanner].
  factory Scanner.fromDataset(
    Dataset dataset, {
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) => dataset.scanner(columns: columns, filter: filter, batchSize: batchSize);

  /// See [Fragment.scanner].
  factory Scanner.fromFragment(
    Fragment fragment, {
    Schema? schema,
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) => fragment.scanner(
    schema: schema,
    columns: columns,
    filter: filter,
    batchSize: batchSize,
  );

  /// The schema before columns were selected.
  final Schema datasetSchema;

  /// The schema of the result.
  final Schema projectedSchema;

  final Schema _full;
  final List<_Output> _outputs;
  final Iterable<Fragment> Function(Expression? filter) _fragments;
  final Expression? _filter;
  final int _batchSize;

  /// The dataset fields that [expressions] read.
  Set<int> _used(Iterable<Expression> expressions) => {
    for (final expression in expressions)
      for (final field in expression._fields) field._resolve(_full).first,
  };

  Iterable<TaggedRecordBatch> _scan(
    List<_Output> outputs,
    Schema out,
    List<InputFile> files,
  ) sync* {
    final used = _used([for (final output in outputs) output.value, ?_filter]);
    final fields = datasetSchema.fields;
    var fragmentIndex = 0;
    for (final fragment in _fragments(_filter)) {
      final constants = _constantsOf(fragment.partitionExpression);
      final physical = fragment.physicalSchema;
      final stored = [
        for (final i in used)
          if (i < fields.length &&
              !constants.containsKey(fields[i].name) &&
              physical.names.contains(fields[i].name))
            fields[i].name,
      ];
      var batchIndex = 0;
      final batches = fragment
          ._read(stored, _batchSize, _filter, datasetSchema, files)
          .expand(_split)
          .iterator;
      var more = batches.moveNext();
      while (more) {
        final batch = batches.current;
        more = batches.moveNext();
        final rows = batch.numRows;
        ChunkedArray column(int i) {
          if (!used.contains(i)) {
            return ChunkedArray._(const [], _full.fields[i].type);
          }
          final Array values;
          if (i >= fields.length) {
            values = repeat(switch (i - fields.length) {
              0 => fragmentIndex,
              1 => batchIndex,
              2 => !more,
              _ => fragment._name,
            }, rows).cast(_full.fields[i].type);
          } else {
            final Field(:name, :type) = fields[i];
            final constant = constants[name];
            final found = constant != null
                ? (constant.isValid ? repeat(constant, rows) : null)
                : stored.contains(name)
                ? batch.column(name)
                : null;
            values = found == null
                ? nulls(rows, type: type)
                : found.type == type
                ? found
                : found.cast(type);
          }
          return ChunkedArray._(List.unmodifiable([values]), values.type);
        }

        final columns = [for (var i = 0; i < _full.length; i++) column(i)];
        var result = Table._(out, [
          for (final (field: _, :value) in outputs)
            _evaluateColumn(value, _full, columns, rows),
        ], rows);
        if (_filter case final filter?) {
          result = result.filter(_evaluateFilter(filter, _full, columns, rows));
        }
        batchIndex++;
        if (result.numRows > 0) {
          yield (
            recordBatch: RecordBatch._(out, [
              for (final column in result.columns) column.combineChunks(),
            ], result.numRows),
            fragment: fragment,
          );
        }
      }
      _closeAll(files);
      fragmentIndex++;
    }
  }

  static void _closeAll(List<InputFile> files) {
    for (final file in files) {
      file.close();
    }
    files.clear();
  }

  /// [body] of the batches of [outputs]; their files are closed after it,
  /// however much of them it reads.
  T _reading<T>(
    List<_Output> outputs,
    Schema out,
    T Function(Iterable<RecordBatch> batches) body,
  ) {
    final files = <InputFile>[];
    try {
      return body(
        _scan(outputs, out, files).map((tagged) => tagged.recordBatch),
      );
    } finally {
      _closeAll(files);
    }
  }

  Iterable<RecordBatch> _split(RecordBatch batch) sync* {
    if (batch.numRows <= _batchSize) {
      if (batch.numRows > 0) yield batch;
      return;
    }
    for (var at = 0; at < batch.numRows; at += _batchSize) {
      yield batch.slice(at, math.min(_batchSize, batch.numRows - at));
    }
  }

  /// The rows in batches, read as the iteration proceeds. Batches without
  /// rows are left out.
  Iterable<RecordBatch> toBatches() =>
      scanBatches().map((tagged) => tagged.recordBatch);

  /// The batches of [toBatches] with the fragment each came from.
  ///
  /// Each file is closed when its rows are read. If the iteration stops
  /// before, the open file is closed by the garbage collector; [head] and
  /// [take] close it at once.
  Iterable<TaggedRecordBatch> scanBatches() sync* {
    final files = <InputFile>[];
    try {
      yield* _scan(_outputs, projectedSchema, files);
    } finally {
      _closeAll(files);
    }
  }

  Table toTable() => _reading(
    _outputs,
    projectedSchema,
    (batches) => Table.fromBatches(batches, schema: projectedSchema),
  );

  /// The first [numRows] rows; reading stops when they are found.
  Table head(int numRows) {
    final found = <RecordBatch>[];
    var rows = 0;
    if (numRows > 0) {
      _reading(_outputs, projectedSchema, (batches) {
        for (final batch in batches) {
          found.add(batch);
          rows += batch.numRows;
          if (rows >= numRows) break;
        }
      });
    }
    return Table.fromBatches(found, schema: projectedSchema).slice(0, numRows);
  }

  /// The rows at [indices] of the result, in that order. An index beyond the
  /// last row is a [RangeError].
  Table take(Object indices) {
    final wanted = [
      for (final i in _indexList(indices, const NullType()))
        i ?? (throw ArrowInvalid('Cannot take null indices from a dataset')),
    ];
    final sorted = wanted.toSet().toList()..sort();
    final found = <RecordBatch>[];
    var next = 0;
    var start = 0;
    if (sorted.isNotEmpty && sorted.first < 0) next = sorted.length;
    if (next < sorted.length) {
      _reading(_outputs, projectedSchema, (batches) {
        for (final batch in batches) {
          final end = start + batch.numRows;
          final here = <int>[];
          while (next < sorted.length && sorted[next] < end) {
            here.add(sorted[next++] - start);
          }
          if (here.isNotEmpty) found.add(batch.take(here));
          start = end;
          if (next == sorted.length) break;
        }
      });
    }
    final rows = Table.fromBatches(found, schema: projectedSchema);
    if (rows.numRows < sorted.length) {
      throw RangeError(
        'Some indices were out of bounds: ${sorted[rows.numRows]}',
      );
    }
    final position = {for (final (at, i) in sorted.indexed) i: at};
    return rows.take([for (final i in wanted) position[i]!]);
  }

  /// The number of rows, read from file footers where possible.
  int countRows() {
    if (_filter == null) {
      var rows = 0;
      for (final fragment in _fragments(null)) {
        rows += fragment._numRows ?? _countRows(fragment);
      }
      return rows;
    }
    return _reading(
      const [],
      Schema(const []),
      (batches) => batches.fold(0, (sum, batch) => sum + batch.numRows),
    );
  }

  int _countRows(Fragment fragment) {
    final files = <InputFile>[];
    try {
      return fragment
          ._read(const [], _batchSize, null, datasetSchema, files)
          .fold(0, (sum, batch) => sum + batch.numRows);
    } finally {
      _closeAll(files);
    }
  }
}

// -------------------------------------------------------------- datasets --

/// Rows spread over files or tables, read by column and filter, as PyArrow's
/// `Dataset`. Open one with [dataset].
sealed class Dataset {
  Dataset._(this.schema, this._where);

  final Schema schema;

  /// The filter given to [filter].
  final Expression? _where;

  /// What is known of every row.
  Expression get partitionExpression => Expression.scalar(true);

  Iterable<Fragment> _fragments(Expression? filter);

  Dataset _with(Schema schema, Expression? where);

  /// The fragments that may have rows matching [filter]. Not available after
  /// [Dataset.filter].
  Iterable<Fragment> getFragments({Expression? filter}) {
    if (_where != null) {
      throw ArgumentError(
        'Retrieving fragments of a filtered or projected dataset is not '
        'allowed. Remove the filtering.',
      );
    }
    if (filter != null) {
      _evaluateColumn(filter, schema, [
        for (final field in schema.fields) chunkedArray([], type: field.type),
      ], 0);
    }
    return _fragments(filter);
  }

  /// A read of [columns] of the rows matching [filter].
  ///
  /// [columns] is a list of names, where `'point.x'` takes a field of a
  /// struct, or a map from new names to expressions:
  ///
  /// ```dart
  /// sales.scanner(
  ///   columns: {'total': pc.field('price') * pc.field('count')},
  ///   filter: pc.field('year') >= 2024,
  /// );
  /// ```
  ///
  /// A list may also name `__filename`, `__fragment_index`, `__batch_index`
  /// and `__last_in_fragment`. Files, and row groups of Parquet files, that
  /// cannot have matching rows are not read. Batches have at most
  /// [batchSize] rows.
  Scanner scanner({
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) {
    final where = _where;
    return Scanner._(
      schema,
      _fragments,
      columns,
      where == null
          ? filter
          : filter == null
          ? where
          : where & filter,
      batchSize,
    );
  }

  /// See [scanner].
  Table toTable({
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) =>
      scanner(columns: columns, filter: filter, batchSize: batchSize).toTable();

  /// See [scanner]; one batch is in memory at a time.
  Iterable<RecordBatch> toBatches({
    Object? columns,
    Expression? filter,
    int batchSize = _scanBatchSize,
  }) => scanner(
    columns: columns,
    filter: filter,
    batchSize: batchSize,
  ).toBatches();

  /// The first [numRows] rows.
  Table head(int numRows, {Object? columns, Expression? filter}) =>
      scanner(columns: columns, filter: filter).head(numRows);

  /// The rows at [indices].
  Table take(Object indices, {Object? columns, Expression? filter}) =>
      scanner(columns: columns, filter: filter).take(indices);

  int countRows({Expression? filter}) => scanner(filter: filter).countRows();

  /// This dataset with only the rows matching [filter], applied when read.
  Dataset filter(Expression filter) =>
      _with(schema, _where == null ? filter : _where & filter);

  /// The rows in memory, sorted as by [Table.sortBy].
  InMemoryDataset sortBy(Object sorting, {String? nullPlacement}) =>
      InMemoryDataset(toTable().sortBy(sorting, nullPlacement: nullPlacement));

  /// The rows in memory, joined as by [Table.join].
  InMemoryDataset join(
    Dataset rightDataset,
    Object keys, {
    Object? rightKeys,
    String joinType = 'left outer',
    String? leftSuffix,
    String? rightSuffix,
    bool coalesceKeys = true,
  }) => InMemoryDataset(
    toTable().join(
      rightDataset.toTable(),
      keys,
      rightKeys: rightKeys,
      joinType: joinType,
      leftSuffix: leftSuffix,
      rightSuffix: rightSuffix,
      coalesceKeys: coalesceKeys,
    ),
  );

  /// The rows in memory, joined as by [Table.joinAsof].
  InMemoryDataset joinAsof(
    Dataset rightDataset,
    String on,
    Object by,
    int tolerance, {
    String? rightOn,
    Object? rightBy,
  }) => InMemoryDataset(
    toTable().joinAsof(
      rightDataset.toTable(),
      on,
      by,
      tolerance,
      rightOn: rightOn,
      rightBy: rightBy,
    ),
  );

  /// This dataset read as [schema]: fields of the same type, and nullable
  /// ones it does not have, which are null.
  Dataset replaceSchema(Schema schema) {
    for (final to in schema.fields) {
      final at = this.schema.getAllFieldIndices(to.name);
      if (at.length != 1) {
        if (to.nullable) continue;
        throw ArrowTypeError(
          'field $to is not nullable and does not exist in origin schema '
          '${this.schema}',
        );
      }
      final from = this.schema.fields[at.single];
      if (from.type is! NullType && from.type != to.type) {
        throw ArrowTypeError(
          'fields had matching names but differing types. From: $from To: $to',
        );
      }
      if (from.nullable && !to.nullable) {
        throw ArrowTypeError(
          'field ${to.name} is not nullable but is not required in origin '
          'schema ${this.schema}',
        );
      }
    }
    return _with(schema, _where);
  }
}

/// Rows of tables or batches as a dataset, as PyArrow's `InMemoryDataset`.
final class InMemoryDataset extends Dataset {
  /// [source] is a [Table], a [RecordBatch] or an iterable of them, all of
  /// the same schema; without any, [schema] is needed.
  factory InMemoryDataset(Object source, {Schema? schema}) {
    final parts = [
      for (final part
          in source is Iterable<Object?> && source is! Table
              ? source
              : [source])
        switch (part) {
          final Table table => table,
          final RecordBatch batch => Table.fromBatches([batch]),
          _ => throw ArrowTypeError(
            'Expected a table or batch, got ${part.runtimeType}',
          ),
        },
    ];
    final common = schema ?? parts.firstOrNull?.schema;
    if (common == null) {
      throw ArgumentError('Must provide schema to construct an empty dataset');
    }
    for (final part in parts) {
      if (part.schema != common) {
        throw ArrowTypeError(
          'Item has schema\n${part.schema}\nwhich does not match expected '
          'schema\n$common',
        );
      }
    }
    return InMemoryDataset._(common, null, [
      for (final part in parts) InMemoryFragment._(part),
    ]);
  }

  InMemoryDataset._(super.schema, super.where, this._parts) : super._();
  final List<InMemoryFragment> _parts;

  @override
  Iterable<Fragment> _fragments(Expression? filter) => _parts;

  @override
  InMemoryDataset _with(Schema schema, Expression? where) =>
      InMemoryDataset._(schema, where, _parts);
}

/// Datasets one after the other, as PyArrow's `UnionDataset`.
final class UnionDataset extends Dataset {
  UnionDataset(Schema schema, List<Dataset> children)
    : this._(schema, null, [
        for (final child in children) child.replaceSchema(schema),
      ]);

  UnionDataset._(super.schema, super.where, List<Dataset> children)
    : children = List.unmodifiable(children),
      super._();

  final List<Dataset> children;

  @override
  Iterable<Fragment> _fragments(Expression? filter) =>
      children.expand((child) => child._fragments(filter));

  @override
  UnionDataset _with(Schema schema, Expression? where) => UnionDataset._(
    schema,
    where,
    [for (final child in children) child.replaceSchema(schema)],
  );
}

/// The files of a dataset, as PyArrow's `FileSystemDataset`.
final class FileSystemDataset extends Dataset {
  FileSystemDataset._(
    super.schema,
    super.where,
    this._parts,
    this.format,
    this.filesystem,
    this.partitioning, [
    Expression? partitionExpression,
  ]) : partitionExpression = partitionExpression ?? Expression.scalar(true),
       super._();

  /// A dataset of the files [paths], without opening them. [partitions]
  /// says what is known of the rows of each.
  factory FileSystemDataset.fromPaths(
    List<String> paths, {
    required Schema schema,
    required FileFormat format,
    FileSystem filesystem = const LocalFileSystem(),
    List<Expression>? partitions,
    Expression? rootPartition,
  }) {
    if (partitions != null && partitions.length != paths.length) {
      throw ArgumentError(
        'The number of files resulting from paths_or_selector must be equal '
        'to the number of partitions.',
      );
    }
    return FileSystemDataset._(
      schema,
      null,
      [
        for (final (i, path) in paths.indexed)
          format.makeFragment(
            path,
            filesystem: filesystem,
            partitionExpression: partitions?[i],
          ),
      ],
      format,
      filesystem,
      null,
      rootPartition,
    );
  }

  final List<FileFragment> _parts;
  final FileFormat format;
  final FileSystem filesystem;

  /// How values are kept in the paths, if they are.
  final Partitioning? partitioning;

  @override
  final Expression partitionExpression;

  /// The paths of the files.
  List<String> get files => [for (final part in _parts) part.path];

  @override
  Iterable<Fragment> _fragments(Expression? filter) => filter == null
      ? _parts
      : _parts.where((part) {
          final constants = _constantsOf(part.partitionExpression);
          return _mayMatch(filter, (field) {
            final name = switch (field.path) {
              [final String name] => name,
              [final int i] => this.schema.fields[i].name,
              _ => null,
            };
            final value = constants[name];
            return value == null ? null : _Known.constant(value);
          });
        });

  @override
  FileSystemDataset _with(Schema schema, Expression? where) =>
      FileSystemDataset._(
        schema,
        where,
        _parts,
        format,
        filesystem,
        partitioning,
        partitionExpression,
      );
}

// ------------------------------------------------------------- discovery --

/// A file system and path from a path or `file:` URI.
(FileSystem, String) _located(Object path, Object? filesystem) {
  final text = switch (path) {
    String() => path,
    FileSystemEntity(:final path) => path,
    _ => throw ArrowTypeError(
      'Expected a path-like, list of path-likes or a list of Datasets instead '
      'of the given type: ${path.runtimeType}',
    ),
  };
  switch (filesystem) {
    case null:
      return text.startsWith('file:')
          ? FileSystem.fromUri(text)
          : (const LocalFileSystem(), _fsSlashes(text));
    case final FileSystem system:
      return (system, text);
    case final String uri:
      final (system, base) = FileSystem.fromUri(uri);
      return (SubTreeFileSystem(base, system), text);
    default:
      throw ArrowTypeError(
        'Expected a FileSystem or URI, got ${filesystem.runtimeType}',
      );
  }
}

/// Opens a dataset, as `pyarrow.dataset.dataset`.
///
/// ```dart
/// import 'package:dartarrow/dataset.dart' as ds;
///
/// final sales = ds.dataset('sales', partitioning: 'hive');
/// sales.toTable(columns: ['price'], filter: pc.field('year') == 2024);
/// ```
///
/// [source] is one of:
///
/// - a path or `file:` URI of a file, or of a directory with all files below
///   it except those whose name, or a directory's, starts with one of
///   [ignorePrefixes];
/// - a list of file paths;
/// - a list of datasets, which are read one after the other;
/// - a table or batch, or a list of them.
///
/// [schema] is that of the first file and the partitioning unless given;
/// other files are cast to it, columns they lack are null, and columns only
/// they have are left out.
///
/// [format] is a [FileFormat] or its name: `'parquet'` (the default),
/// `'ipc'`, `'arrow'`, `'feather'`, `'csv'`, `'json'` or `'orc'`.
/// [partitioning] tells how paths hold values: a [PartitioningSource], a list
/// of field names for directories, or `'hive'`. [partitionBaseDir] is the
/// start of paths to ignore for it; the default is a [source] directory.
/// [excludeInvalidFiles] opens every file and leaves out those that are not
/// of [format].
Dataset dataset(
  Object source, {
  Schema? schema,
  Object? format,
  Object? filesystem,
  Object? partitioning,
  String? partitionBaseDir,
  bool excludeInvalidFiles = false,
  List<String> ignorePrefixes = const ['.', '_'],
}) {
  bool plain() =>
      format == null &&
      filesystem == null &&
      partitioning == null &&
      partitionBaseDir == null;
  if (source is Table || source is RecordBatch) {
    if (!plain()) {
      throw ArgumentError(
        'For in-memory datasets, you cannot pass any additional arguments',
      );
    }
    return InMemoryDataset(source, schema: schema);
  }
  if (source is List<Object?> && source.isNotEmpty) {
    if (source.every((part) => part is Dataset)) {
      if (!plain()) {
        throw ArgumentError(
          'When passing a list of Datasets, you cannot pass any additional '
          'arguments',
        );
      }
      final children = source.cast<Dataset>();
      return UnionDataset(
        schema ?? unifySchemas([for (final child in children) child.schema]),
        children,
      );
    }
    if (source.every((part) => part is Table || part is RecordBatch)) {
      if (!plain()) {
        throw ArgumentError(
          'For in-memory datasets, you cannot pass any additional arguments',
        );
      }
      return InMemoryDataset(source, schema: schema);
    }
    if (!source.every((part) => part is String || part is FileSystemEntity)) {
      throw ArrowTypeError(
        'Expected a list of path-likes or RecordBatches, or a list of '
        'Datasets instead of the given list with other types',
      );
    }
  }
  final fileFormat = _fileFormat(format ?? 'parquet');
  final scheme = _partitioningSource(partitioning);
  final paths = <String>[];
  final FileSystem system;
  var base = partitionBaseDir;
  if (source is List<Object?>) {
    system = _located('', filesystem).$1;
    for (final path in source) {
      final text = _located(path!, filesystem).$2;
      switch (system.getFileInfo(text).type) {
        case FileType.file:
          paths.add(text);
        case FileType.notFound:
          throw PathNotFoundException(
            text,
            const OSError('No such file or directory', 2),
          );
        case FileType.directory:
          throw FileSystemException(
            'Path points to a directory, but only file paths are supported. '
            'To construct a nested or union dataset pass a list of dataset '
            'objects instead.',
            text,
          );
        case FileType.unknown:
          throw FileSystemException('Path is not a file', text);
      }
    }
  } else {
    final String path;
    (system, path) = _located(source, filesystem);
    final info = system.getFileInfo(path);
    switch (info.type) {
      case FileType.notFound:
        throw PathNotFoundException(
          path,
          const OSError('No such file or directory', 2),
        );
      case FileType.directory:
        final root = path.length > 1 && path.endsWith('/')
            ? path.substring(0, path.length - 1)
            : path;
        base ??= root;
        final start = root.isEmpty || root.endsWith('/')
            ? root.length
            : root.length + 1;
        paths
          ..addAll([
            for (final info in system.select(
              FileSelector(root, recursive: true),
            ))
              if (info.isFile &&
                  !info.path
                      .substring(start)
                      .split('/')
                      .any((part) => ignorePrefixes.any(part.startsWith)))
                info.path,
          ])
          ..sort();
      default:
        paths.add(path);
    }
  }
  if (excludeInvalidFiles) {
    paths.removeWhere((path) {
      try {
        fileFormat.inspect(path, system);
        return false;
      } on FormatException {
        return true;
      } on ArrowInvalid {
        return true;
      }
    });
  }
  return _filesDataset(paths, system, fileFormat, schema, scheme, base ?? '');
}

FileSystemDataset _filesDataset(
  List<String> paths,
  FileSystem system,
  FileFormat format,
  Schema? schema,
  PartitioningSource? scheme,
  String base, [
  List<FileFragment> Function(Expression Function(String path) partition)?
  fragments,
]) {
  final prefix = base.isEmpty || base.endsWith('/') ? base : '$base/';
  String relative(String path) =>
      path.startsWith(prefix) ? path.substring(prefix.length) : path;
  final partitioning = scheme?._resolve(paths.map(relative));
  Expression partition(String path) =>
      partitioning?.parse(relative(path)) ?? Expression.scalar(true);
  final parts =
      fragments?.call(partition) ??
      [
        for (final path in paths)
          format.makeFragment(
            path,
            filesystem: system,
            partitionExpression: partition(path),
          ),
      ];
  if (schema == null) {
    Schema first() {
      try {
        return parts.first.physicalSchema;
      } on FormatException catch (e) {
        throw ArrowInvalid(
          'Error creating dataset. Could not read schema from '
          "'${parts.first.path}'. Is this a '${format.typeName}' file?: "
          '${e.message}',
        );
      }
    }

    schema = unifySchemas([
      parts.isEmpty ? Schema(const []) : first(),
      ?partitioning?.schema,
    ]);
  }
  return FileSystemDataset._(schema, null, parts, format, system, partitioning);
}

PartitioningSource? _partitioningSource(Object? value) => switch (value) {
  null => null,
  PartitioningSource() => value,
  String() => partitioning(flavor: value),
  List() when value.every((name) => name is String) => partitioning(
    fieldNames: value.cast<String>(),
  ),
  _ => throw ArgumentError(
    'Expected Partitioning or PartitioningFactory, got ${value.runtimeType}',
  ),
};

/// Opens the dataset that a `_metadata` file describes, as
/// `pyarrow.dataset.parquet_dataset`, without listing or opening its other
/// files. Their paths are relative to the directory of [metadataPath].
FileSystemDataset parquetDataset(
  Object metadataPath, {
  Schema? schema,
  Object? filesystem,
  ParquetFileFormat? format,
  Object? partitioning,
  String? partitionBaseDir,
}) {
  final (system, path) = _located(metadataPath, filesystem);
  final file = ParquetFile(system.openInputFile(path));
  final fileFormat = format ?? ParquetFileFormat();
  try {
    final base = _fsSplit(path).$1;
    final groups = <String, List<int>>{};
    for (var i = 0; i < file.numRowGroups; i++) {
      final group = file.metadata.rowGroup(i);
      final name = group.numColumns == 0 ? '' : group.column(0).filePath;
      if (name.isEmpty) {
        throw ArrowInvalid(
          'Extracting file path from RowGroup failed. The column chunks\' '
          'file paths should be set, but got an empty file path.',
        );
      }
      (groups[_fsJoin(base, name)] ??= []).add(i);
    }
    return _filesDataset(
      groups.keys.toList(),
      system,
      fileFormat,
      schema ??
          (partitioning == null
              ? file.schemaArrow
              : unifySchemas([
                  file.schemaArrow,
                  _partitioningSource(partitioning)!._resolve([
                    for (final path in groups.keys)
                      path.substring(base.isEmpty ? 0 : base.length + 1),
                  ]).schema,
                ])),
      _partitioningSource(partitioning),
      partitionBaseDir ?? base,
      (partition) => [
        for (final path in groups.keys)
          ParquetFileFragment._(
            path,
            system,
            fileFormat,
            partition(path),
            file.schemaArrow,
          ),
      ],
    );
  } finally {
    file.close();
  }
}
