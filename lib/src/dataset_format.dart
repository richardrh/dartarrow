part of 'core.dart';

// The file formats of datasets, as PyArrow's `dataset.FileFormat` classes.

/// The format of a dataset's files, as PyArrow's `FileFormat`.
abstract base class FileFormat {
  FileFormat._();

  /// PyArrow's name for the format, such as `parquet`.
  String get typeName;

  /// The extension of written files.
  String get defaultExtname => typeName;

  /// The schema of the file [path].
  Schema inspect(
    String path, [
    FileSystem filesystem = const LocalFileSystem(),
  ]) => _using(filesystem.openInputFile(path), _schemaOf);

  /// The file [path] as part of a dataset; it is not opened.
  FileFragment makeFragment(
    String path, {
    FileSystem filesystem = const LocalFileSystem(),
    Expression? partitionExpression,
  }) => FileFragment._(path, filesystem, this, partitionExpression);

  Schema _schemaOf(InputFile file);

  /// The columns named [columns] of a file, in batches. [schema] is that of
  /// the dataset, for formats without types of their own; see
  /// [Fragment._read] for [files].
  Iterable<RecordBatch> _read(
    FileFragment fragment,
    List<String> columns,
    int batchSize,
    Schema schema,
    List<InputFile> files,
  );

  /// Starts a file of [schema] in [out].
  _DatasetFile _create(
    OutputStream out,
    Schema schema,
    FileWriteOptions? options,
  ) => throw ArrowNotImplementedError(
    'Writing datasets not yet implemented for this file format.',
  );
}

/// How files of one format are written; see `makeWriteOptions` of the format.
abstract base class FileWriteOptions {
  FileWriteOptions._(this.format);
  final FileFormat format;
}

/// A file being written by [writeDataset].
abstract interface class _DatasetFile {
  /// Writes [rows] as one row group or batch.
  void write(Table rows);

  /// Finishes the file and closes its stream; gives a Parquet footer.
  FileMetaData? close();
}

T _using<T>(InputFile file, T Function(InputFile file) body) {
  try {
    return body(file);
  } finally {
    file.close();
  }
}

Uint8List _contentOf(InputFile file) => file.readAt(0, file.length);

/// [rows] with only [columns], keeping the row count without any.
RecordBatch _picked(RecordBatch batch, List<String> columns) => RecordBatch._(
  Schema([for (final name in columns) batch.schema.field(name)]),
  [for (final name in columns) batch.column(name)],
  batch.numRows,
);

/// Parquet files, as PyArrow's `ParquetFileFormat`.
final class ParquetFileFormat extends FileFormat {
  ParquetFileFormat() : super._();

  @override
  String get typeName => 'parquet';

  @override
  ParquetFileFragment makeFragment(
    String path, {
    FileSystem filesystem = const LocalFileSystem(),
    Expression? partitionExpression,
  }) => ParquetFileFragment._(path, filesystem, this, partitionExpression);

  @override
  Schema _schemaOf(InputFile file) => ParquetFile(file).schemaArrow;

  @override
  Iterable<RecordBatch> _read(
    FileFragment fragment,
    List<String> columns,
    int batchSize,
    Schema schema,
    List<InputFile> files,
  ) => fragment._read(columns, batchSize, null, schema, files);

  /// Options for [writeDataset]; see `parquet.writeTable`.
  FileWriteOptions makeWriteOptions({
    String version = '2.6',
    Object useDictionary = true,
    Object compression = 'snappy',
    Object writeStatistics = true,
    bool? useDeprecatedInt96Timestamps,
    String? coerceTimestamps,
    bool allowTruncatedTimestamps = false,
    int? dataPageSize,
    Object? compressionLevel,
    Object useByteStreamSplit = false,
    Object? columnEncoding,
    String dataPageVersion = '1.0',
    bool useCompliantNestedType = true,
    int? writeBatchSize,
    int? dictionaryPagesizeLimit,
    bool storeSchema = true,
    Object writePageIndex = false,
    bool writePageChecksum = false,
    List<SortingColumn>? sortingColumns,
    bool storeDecimalAsInteger = false,
    bool writeTimeAdjustedToUtc = false,
    int? maxRowsPerPage,
    Map<String, Object>? bloomFilterOptions,
  }) => _ParquetWriteOptions(
    this,
    _PqOptions(
      version: version,
      useDictionary: useDictionary,
      compression: compression,
      writeStatistics: writeStatistics,
      int96: useDeprecatedInt96Timestamps,
      coerceTimestamps: coerceTimestamps,
      allowTruncatedTimestamps: allowTruncatedTimestamps,
      dataPageSize: dataPageSize,
      compressionLevel: compressionLevel,
      useByteStreamSplit: useByteStreamSplit,
      columnEncoding: columnEncoding,
      dataPageVersion: dataPageVersion,
      compliantNested: useCompliantNestedType,
      writeBatchSize: writeBatchSize,
      dictionaryPagesizeLimit: dictionaryPagesizeLimit,
      storeSchema: storeSchema,
      writePageIndex: writePageIndex,
      writePageChecksum: writePageChecksum,
      sortingColumns: sortingColumns,
      decimalAsInteger: storeDecimalAsInteger,
      timeAdjustedToUtc: writeTimeAdjustedToUtc,
      maxRowsPerPage: maxRowsPerPage,
      bloomFilterOptions: bloomFilterOptions,
    ),
  );

  @override
  _DatasetFile _create(
    OutputStream out,
    Schema schema,
    FileWriteOptions? options,
  ) => _ParquetDatasetFile(
    out,
    ParquetWriter._(
      out,
      schema,
      ((options ?? makeWriteOptions()) as _ParquetWriteOptions).options,
    ),
  );

  @override
  bool operator ==(Object other) => other is ParquetFileFormat;
  @override
  int get hashCode => (ParquetFileFormat).hashCode;
}

final class _ParquetWriteOptions extends FileWriteOptions {
  _ParquetWriteOptions(super.format, this.options) : super._();
  final _PqOptions options;
}

final class _ParquetDatasetFile implements _DatasetFile {
  _ParquetDatasetFile(this._out, this._writer);
  final OutputStream _out;
  final ParquetWriter _writer;

  @override
  void write(Table rows) =>
      _writer.writeTable(rows, rowGroupSize: rows.numRows);

  @override
  FileMetaData close() {
    _writer.close();
    _out.close();
    return _writer.metadata!;
  }
}

/// Arrow IPC files, as PyArrow's `IpcFileFormat`.
base class IpcFileFormat extends FileFormat {
  IpcFileFormat() : super._();

  @override
  String get typeName => 'ipc';
  @override
  String get defaultExtname => 'arrow';

  @override
  Schema _schemaOf(InputFile file) => openFile(file).schema;

  @override
  Iterable<RecordBatch> _read(
    FileFragment fragment,
    List<String> columns,
    int batchSize,
    Schema schema,
    List<InputFile> files,
  ) sync* {
    final file = fragment._open(files);
    final names = openFile(file).schema.names;
    final reader = openFile(
      file,
      options: IpcReadOptions(
        includedFields: [for (final name in columns) names.indexOf(name)]
          ..sort(),
      ),
    );
    for (var i = 0; i < reader.numRecordBatches; i++) {
      yield _picked(reader.getBatch(i), columns);
    }
  }

  /// Options for [writeDataset]; see [IpcWriteOptions].
  FileWriteOptions makeWriteOptions([IpcWriteOptions? options]) =>
      _IpcFileWriteOptions(this, options);

  @override
  _DatasetFile _create(
    OutputStream out,
    Schema schema,
    FileWriteOptions? options,
  ) => _IpcDatasetFile(
    out,
    newFile(
      schema,
      sink: out,
      options: (options as _IpcFileWriteOptions?)?.options,
    ),
  );

  @override
  bool operator ==(Object other) => other.runtimeType == runtimeType;
  @override
  int get hashCode => runtimeType.hashCode;
}

/// [IpcFileFormat] for files named `.feather`.
final class FeatherFileFormat extends IpcFileFormat {
  @override
  String get typeName => 'feather';
  @override
  String get defaultExtname => 'feather';
}

final class _IpcFileWriteOptions extends FileWriteOptions {
  _IpcFileWriteOptions(super.format, this.options) : super._();
  final IpcWriteOptions? options;
}

final class _IpcDatasetFile implements _DatasetFile {
  _IpcDatasetFile(this._out, this._writer);
  final OutputStream _out;
  final RecordBatchFileWriter _writer;

  @override
  void write(Table rows) => _writer.writeTable(rows.combineChunks());

  @override
  FileMetaData? close() {
    _writer.close();
    _out.close();
    return null;
  }
}

/// The text source in [file], decompressed if the name [path] says so.
Object _textInput(String path, InputFile file) {
  final codec = _textCodec(path);
  return codec == null
      ? file
      : _decompressText(codec, _using(file, _contentOf));
}

/// CSV files, as PyArrow's `CsvFileFormat`.
final class CsvFileFormat extends FileFormat {
  CsvFileFormat({this.readOptions, this.parseOptions, this.convertOptions})
    : super._();

  final CsvReadOptions? readOptions;
  final CsvParseOptions? parseOptions;

  /// How to convert values; columns are typed by the dataset's schema.
  final CsvConvertOptions? convertOptions;

  @override
  String get typeName => 'csv';

  @override
  Schema inspect(
    String path, [
    FileSystem filesystem = const LocalFileSystem(),
  ]) {
    final source = _textInput(path, filesystem.openInputFile(path));
    final reader = _open(source, convertOptions);
    try {
      return reader.schema;
    } finally {
      reader.close();
    }
  }

  @override
  Schema _schemaOf(InputFile file) => _open(file, convertOptions).schema;

  CsvStreamingReader _open(Object source, CsvConvertOptions? convert) =>
      openCsv(
        source,
        readOptions: readOptions,
        parseOptions: parseOptions,
        convertOptions: convert,
      );

  @override
  Iterable<RecordBatch> _read(
    FileFragment fragment,
    List<String> columns,
    int batchSize,
    Schema schema,
    List<InputFile> files,
  ) sync* {
    final base = convertOptions ?? CsvConvertOptions();
    final reader = _open(
      _textInput(fragment.path, fragment._open(files)),
      CsvConvertOptions(
        checkUtf8: base.checkUtf8,
        columnTypes: {
          ...base.columnTypes,
          for (final name in columns) name: schema.field(name).type,
        },
        defaultColumnType: base.defaultColumnType,
        nullValues: base.nullValues,
        trueValues: base.trueValues,
        falseValues: base.falseValues,
        decimalPoint: base.decimalPoint,
        stringsCanBeNull: base.stringsCanBeNull,
        quotedStringsCanBeNull: base.quotedStringsCanBeNull,
        includeColumns: columns,
        autoDictEncode: base.autoDictEncode,
        autoDictMaxCardinality: base.autoDictMaxCardinality,
        timestampParsers: base.timestampParsers,
      ),
    );
    for (final batch in reader) {
      yield _picked(batch, columns);
    }
  }

  /// Options for [writeDataset]; see [CsvWriteOptions].
  FileWriteOptions makeWriteOptions([CsvWriteOptions? options]) =>
      _CsvFileWriteOptions(this, options);

  @override
  _DatasetFile _create(
    OutputStream out,
    Schema schema,
    FileWriteOptions? options,
  ) => _CsvDatasetFile(
    out,
    CsvWriter(
      out,
      schema,
      writeOptions: (options as _CsvFileWriteOptions?)?.options,
    ),
  );
}

final class _CsvFileWriteOptions extends FileWriteOptions {
  _CsvFileWriteOptions(super.format, this.options) : super._();
  final CsvWriteOptions? options;
}

final class _CsvDatasetFile implements _DatasetFile {
  _CsvDatasetFile(this._out, this._writer);
  final OutputStream _out;
  final CsvWriter _writer;

  @override
  void write(Table rows) => _writer.writeTable(rows);

  @override
  FileMetaData? close() {
    _writer.close();
    _out.close();
    return null;
  }
}

/// Line-delimited JSON files, as PyArrow's `JsonFileFormat`.
final class JsonFileFormat extends FileFormat {
  JsonFileFormat({this.readOptions, this.parseOptions}) : super._();

  final JsonReadOptions? readOptions;
  final JsonParseOptions? parseOptions;

  @override
  String get typeName => 'json';

  @override
  Schema inspect(
    String path, [
    FileSystem filesystem = const LocalFileSystem(),
  ]) {
    final reader = openJson(
      _textInput(path, filesystem.openInputFile(path)),
      readOptions: readOptions,
      parseOptions: parseOptions,
    );
    try {
      return reader.schema;
    } finally {
      reader.close();
    }
  }

  @override
  Schema _schemaOf(InputFile file) => openJson(
    file,
    readOptions: readOptions,
    parseOptions: parseOptions,
  ).schema;

  @override
  Iterable<RecordBatch> _read(
    FileFragment fragment,
    List<String> columns,
    int batchSize,
    Schema schema,
    List<InputFile> files,
  ) sync* {
    final reader = openJson(
      _textInput(fragment.path, fragment._open(files)),
      readOptions: readOptions,
      parseOptions: JsonParseOptions(
        explicitSchema: Schema([
          for (final name in columns) schema.field(name),
        ]),
        newlinesInValues: parseOptions?.newlinesInValues ?? false,
        unexpectedFieldBehavior: 'ignore',
      ),
    );
    for (final batch in reader) {
      yield _picked(batch, columns);
    }
  }
}

/// ORC files, as PyArrow's `OrcFileFormat`.
final class OrcFileFormat extends FileFormat {
  OrcFileFormat() : super._();

  @override
  String get typeName => 'orc';

  @override
  Schema _schemaOf(InputFile file) => ORCFile(file).schema;

  @override
  Iterable<RecordBatch> _read(
    FileFragment fragment,
    List<String> columns,
    int batchSize,
    Schema schema,
    List<InputFile> files,
  ) sync* {
    final file = ORCFile(fragment._open(files));
    if (columns.isEmpty) {
      yield RecordBatch._(Schema(const []), const [], file.nrows);
      return;
    }
    for (var i = 0; i < file.nstripes; i++) {
      yield _picked(file.readStripe(i, columns: columns), columns);
    }
  }

  @override
  bool operator ==(Object other) => other is OrcFileFormat;
  @override
  int get hashCode => (OrcFileFormat).hashCode;
}

FileFormat _fileFormat(Object format) => switch (format) {
  FileFormat() => format,
  'parquet' => ParquetFileFormat(),
  'ipc' || 'arrow' => IpcFileFormat(),
  'feather' => FeatherFileFormat(),
  'csv' => CsvFileFormat(),
  'json' => JsonFileFormat(),
  'orc' => OrcFileFormat(),
  _ => throw ArgumentError("format '$format' is not supported"),
};
