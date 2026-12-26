part of 'core.dart';

// PyArrow's `pyarrow.dataset.write_dataset`: rows spread over the files of
// partition directories.

/// A file made by [writeDataset]; [metadata] is the footer of a Parquet file.
typedef WrittenFile = ({String path, FileMetaData? metadata, int size});

/// Writes [data] as files below the directory [baseDir], as
/// `pyarrow.dataset.write_dataset`.
///
/// ```dart
/// ds.writeDataset(
///   sales,
///   'sales',
///   format: 'parquet',
///   partitioning: ['year'],
///   partitioningFlavor: 'hive',
/// ); // sales/year=2024/part-0.parquet, ...
/// ```
///
/// [data] is a [Dataset], [Scanner], [Table], [RecordBatch] or a list of the
/// last two; other iterables of batches need a [schema]. A dataset is
/// written batch by batch. [format] may be left out for a
/// [FileSystemDataset], which keeps its own.
///
/// The [partitioning] columns, given by name or as a [Partitioning], are in
/// the paths and not in the files. A batch with more than [maxPartitions]
/// combinations of them is an error, and no more than [maxOpenFiles] files
/// are open at a time.
///
/// `{i}` in [basenameTemplate] is the number of the file in its directory.
/// Files have up to [maxRowsPerFile] rows if that is not 0, in row groups of
/// [minRowsPerGroup] to [maxRowsPerGroup] rows.
///
/// [existingDataBehavior] is `'error'` if [baseDir] has files,
/// `'overwrite_or_ignore'` to replace those of the same name, or
/// `'delete_matching'` to empty each partition directory written to.
/// Without [createDir], directories must exist. [fileVisitor] is called for
/// every finished file.
void writeDataset(
  Object data,
  Object baseDir, {
  String? basenameTemplate,
  Object? format,
  Object? partitioning,
  String? partitioningFlavor,
  Schema? schema,
  Object? filesystem,
  FileWriteOptions? fileOptions,
  int maxPartitions = 1024,
  int maxOpenFiles = 1024,
  int maxRowsPerFile = 0,
  int minRowsPerGroup = 0,
  int maxRowsPerGroup = 1 << 20,
  void Function(WrittenFile file)? fileVisitor,
  String existingDataBehavior = 'error',
  bool createDir = true,
}) {
  if (!const {
    'error',
    'overwrite_or_ignore',
    'delete_matching',
  }.contains(existingDataBehavior)) {
    throw ArgumentError(
      "existingDataBehavior must be one of 'error', 'overwrite_or_ignore' or "
      "'delete_matching'",
    );
  }
  final (Schema rowSchema, Iterable<RecordBatch> batches) = switch (data) {
    final Dataset dataset => (dataset.schema, dataset.toBatches()),
    final Scanner scanner => (scanner.projectedSchema, scanner.toBatches()),
    Table() || RecordBatch() || List<Object?>() => () {
      final source = InMemoryDataset(data, schema: schema);
      return (source.schema, source.toBatches());
    }(),
    final Iterable<RecordBatch> batches => (
      schema ??
          (throw ArgumentError(
            'Must provide schema to construct scanner from an iterable',
          )),
      batches,
    ),
    _ => throw ArgumentError(
      'Only Dataset, Scanner, Table/RecordBatch, a list of Tables/'
      'RecordBatches, or iterable of RecordBatches are supported.',
    ),
  };
  final fileFormat = _fileFormat(
    format ??
        fileOptions?.format ??
        (data is FileSystemDataset
            ? data.format
            : throw ArgumentError("format 'null' is not supported")),
  );
  if (fileOptions != null && fileOptions.format != fileFormat) {
    throw ArrowTypeError(
      'Supplied FileWriteOptions have format ${fileOptions.format.typeName}, '
      "which doesn't match supplied FileFormat ${fileFormat.typeName}",
    );
  }
  final template = basenameTemplate ?? 'part-{i}.${fileFormat.defaultExtname}';
  if (template.contains('/')) {
    throw ArrowInvalid("basename_template contained '/'");
  }
  if (!template.contains('{i}')) {
    throw ArrowInvalid("basename_template did not contain '{i}'");
  }
  if (maxRowsPerFile > 0 && maxRowsPerGroup > maxRowsPerFile) {
    throw ArrowInvalid(
      'max_rows_per_group must be less than or equal to max_rows_per_file',
    );
  }
  if (minRowsPerGroup > maxRowsPerGroup) {
    throw ArrowInvalid(
      'min_rows_per_group must be less than or equal to max_rows_per_group',
    );
  }
  if (maxRowsPerGroup <= 0 || maxPartitions <= 0 || maxOpenFiles <= 0) {
    throw ArrowInvalid(
      'max_rows_per_group, max_partitions and max_open_files must be positive',
    );
  }
  if (maxRowsPerFile < 0 || minRowsPerGroup < 0) {
    throw ArgumentError(
      'maxRowsPerFile and minRowsPerGroup must not be negative',
    );
  }
  final scheme = _writePartitioning(
    partitioning,
    partitioningFlavor,
    rowSchema,
  );
  final keys = [
    for (final field in scheme.schema.fields)
      () {
        final at = rowSchema.getAllFieldIndices(field.name);
        if (at.length != 1) {
          throw ArrowInvalid(
            'No match for FieldRef.Name(${field.name}) in $rowSchema',
          );
        }
        return at.single;
      }(),
  ];
  final (system, path) = _located(baseDir, filesystem);
  final base = path.length > 1 && path.endsWith('/')
      ? path.substring(0, path.length - 1)
      : path;
  if (existingDataBehavior == 'error' &&
      system
          .select(FileSelector(base, allowNotFound: true, recursive: true))
          .any((info) => info.isFile)) {
    throw ArrowInvalid(
      'Could not write to $base as the directory is not empty and '
      'existing_data_behavior is to error',
    );
  }
  final kept = [
    for (var i = 0; i < rowSchema.length; i++)
      if (!keys.contains(i)) i,
  ];
  final target = _DatasetTarget(
    system: system,
    base: base,
    template: template,
    format: fileFormat,
    options: fileOptions,
    schema: Schema([
      for (final i in kept) rowSchema.fields[i],
    ], metadata: rowSchema.metadata),
    maxOpenFiles: maxOpenFiles,
    maxRowsPerFile: maxRowsPerFile,
    minRowsPerGroup: minRowsPerGroup,
    maxRowsPerGroup: maxRowsPerGroup,
    deletes: existingDataBehavior == 'delete_matching',
    createDir: createDir,
    visitor: fileVisitor,
  );
  for (final batch in batches) {
    if (batch.schema != rowSchema) {
      throw ArrowTypeError(
        'Item has schema\n${batch.schema}\nwhich does not match expected '
        'schema\n$rowSchema',
      );
    }
    if (batch.numRows == 0) continue;
    Table rows(List<int>? positions) => Table._(target.schema, [
      for (final i in kept)
        ChunkedArray._(
          List.unmodifiable([
            positions == null
                ? batch.columns[i]
                : _takeArray(batch.columns[i], positions),
          ]),
          rowSchema.fields[i].type,
        ),
    ], positions?.length ?? batch.numRows);

    if (keys.isEmpty) {
      target.write(('', ''), rows(null));
      continue;
    }
    final groups = _rowsPerKey([for (final i in keys) batch.columns[i]]);
    if (groups.length > maxPartitions) {
      throw ArrowInvalid(
        'Fragment would be written into ${groups.length} partitions. This '
        'exceeds the maximum of $maxPartitions',
      );
    }
    for (final positions in groups) {
      target.write(
        scheme._formatValues({
          for (final (at, i) in keys.indexed)
            at: batch.columns[i][positions.first],
        }),
        rows(groups.length == 1 ? null : positions),
      );
    }
  }
  target.finish();
}

Partitioning _writePartitioning(
  Object? partitioning,
  String? flavor,
  Schema schema,
) {
  switch (partitioning) {
    case null:
      return DirectoryPartitioning(Schema(const []));
    case final Partitioning given:
      if (flavor != null) {
        throw ArgumentError(
          'Providing a partitioning_flavor with a Partitioning object is not '
          'supported',
        );
      }
      return given;
    case final PartitioningFactory _:
      throw ArrowTypeError('Writing needs a partitioning with a schema');
    case final List<Object?> names when names.every((n) => n is String):
      return _schemaPartitioning(
        Schema([
          for (final name in names)
            schema.getAllFieldIndices(name! as String).length == 1
                ? schema.field(name)
                : throw ArgumentError(
                    "Column '$name' does not exist in schema",
                  ),
        ]),
        flavor,
      );
    default:
      throw ArgumentError(
        'partitioning needs to be a Partitioning object or a list of column '
        'names',
      );
  }
}

/// The rows of each distinct combination of [columns], in order of first
/// occurrence.
List<List<int>> _rowsPerKey(List<Array> columns) {
  var ids = List<int>.filled(columns.first.length, 0);
  var count = 1;
  for (final column in columns) {
    final keyAt = _hashKeys(column);
    final seen = <(int, Object), int>{};
    ids = [
      for (var i = 0; i < ids.length; i++)
        seen.putIfAbsent((ids[i], keyAt(i)), () => seen.length),
    ];
    count = seen.length;
  }
  final out = [for (var i = 0; i < count; i++) <int>[]];
  for (var i = 0; i < ids.length; i++) {
    out[ids[i]].add(i);
  }
  return out;
}

/// The open files and waiting rows of one [writeDataset] call.
final class _DatasetTarget {
  _DatasetTarget({
    required this.system,
    required this.base,
    required this.template,
    required this.format,
    required this.options,
    required this.schema,
    required this.maxOpenFiles,
    required this.maxRowsPerFile,
    required this.minRowsPerGroup,
    required this.maxRowsPerGroup,
    required this.deletes,
    required this.createDir,
    required this.visitor,
  });

  final FileSystem system;
  final String base;
  final String template;
  final FileFormat format;
  final FileWriteOptions? options;
  final Schema schema;
  final int maxOpenFiles;
  final int maxRowsPerFile;
  final int minRowsPerGroup;
  final int maxRowsPerGroup;
  final bool deletes;
  final bool createDir;
  final void Function(WrittenFile file)? visitor;

  final Map<(String, String), _PartitionFiles> _partitions = {};
  final Set<String> _directories = {};

  /// Partitions with an open file, the least recently written first.
  final Set<_PartitionFiles> _open = {};

  void write((String, String) partition, Table rows) {
    final files = _partitions[partition] ??= _PartitionFiles(
      partition.$1,
      partition.$2,
    );
    files.waiting.add(rows);
    files.waitingRows += rows.numRows;
    _drain(files, atEnd: false);
  }

  void finish() {
    for (final files in _partitions.values) {
      _drain(files, atEnd: true);
      _close(files);
    }
  }

  void _drain(_PartitionFiles files, {required bool atEnd}) {
    if (files.waitingRows == 0 ||
        !atEnd && files.waitingRows < minRowsPerGroup) {
      return;
    }
    final rows = files.waiting.length == 1
        ? files.waiting.single
        : concatTables(files.waiting);
    var at = 0;
    while (at < rows.numRows) {
      final left = rows.numRows - at;
      if (!atEnd && left < minRowsPerGroup) break;
      var count = math.min(left, maxRowsPerGroup);
      if (maxRowsPerFile > 0) {
        count = math.min(count, maxRowsPerFile - files.rowsInFile);
      }
      (files.file ?? _start(files)).write(rows.slice(at, count));
      _open
        ..remove(files)
        ..add(files);
      at += count;
      files.rowsInFile += count;
      if (files.rowsInFile == maxRowsPerFile) _close(files);
    }
    files.waiting.clear();
    files.waitingRows = rows.numRows - at;
    if (files.waitingRows > 0) files.waiting.add(rows.slice(at));
  }

  _DatasetFile _start(_PartitionFiles files) {
    while (_open.length >= maxOpenFiles) {
      _close(_open.first);
    }
    final directory = _fsJoin(base, files.directory);
    if (_directories.add(directory)) {
      if (deletes) system.deleteDirContents(directory, missingDirOk: true);
      if (createDir) system.createDir(directory);
    }
    files.name =
        '${files.prefix}${template.replaceFirst('{i}', '${files.count++}')}';
    return files.file = format._create(
      system.openOutputStream(_fsJoin(directory, files.name)),
      schema,
      options,
    );
  }

  void _close(_PartitionFiles files) {
    final file = files.file;
    if (file == null) return;
    _open.remove(files);
    files
      ..file = null
      ..rowsInFile = 0;
    final metadata = file.close();
    if (visitor case final visitor?) {
      final relative = _fsJoin(files.directory, files.name);
      final path = _fsJoin(base, relative);
      visitor((
        path: path,
        metadata: metadata,
        size: system.getFileInfo(path).size ?? 0,
      ));
    }
  }
}

/// The files of one partition.
final class _PartitionFiles {
  _PartitionFiles(this.directory, this.prefix);

  /// Relative to the dataset, and the start of each file name.
  final String directory;
  final String prefix;

  final List<Table> waiting = [];
  int waitingRows = 0;
  int count = 0;
  int rowsInFile = 0;
  String name = '';
  _DatasetFile? file;
}
