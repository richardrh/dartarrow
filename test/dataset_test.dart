// What the PyArrow oracle cannot express: streaming, other file systems and
// what is not read.
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/csv.dart' as csv;
import 'package:dartarrow/dataset.dart' as ds;
import 'package:dartarrow/fs.dart' as fs;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/orc.dart' as orc;
import 'package:dartarrow/parquet.dart' as pq;
import 'package:test/test.dart';

/// Files in memory, which counts the files opened.
final class _MemoryFileSystem extends fs.FileSystem {
  final files = <String, Uint8List>{};
  final opened = <String>[];
  final unclosed = <_MemoryFile>{};

  @override
  String get typeName => 'memory';

  @override
  fs.FileInfo getFileInfo(String path) => files[path] != null
      ? fs.FileInfo(path, type: fs.FileType.file, size: files[path]!.length)
      : fs.FileInfo(
          path,
          type: files.keys.any((f) => f.startsWith('$path/'))
              ? fs.FileType.directory
              : fs.FileType.notFound,
        );

  @override
  List<fs.FileInfo> select(fs.FileSelector selector) => [
    for (final path in files.keys)
      if (path.startsWith('${selector.baseDir}/')) getFileInfo(path),
  ];

  @override
  fs.InputFile openInputFile(String path) {
    opened.add(path);
    final file = _MemoryFile(files[path]!, unclosed.remove);
    unclosed.add(file);
    return file;
  }

  @override
  fs.OutputStream openOutputStream(String path) =>
      _MemoryOutput((bytes) => files[path] = bytes);

  @override
  void createDir(String path, {bool recursive = true}) {}

  @override
  void deleteDirContents(String path, {bool missingDirOk = false}) =>
      files.removeWhere((file, _) => file.startsWith('$path/'));

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

final class _MemoryFile implements fs.InputFile {
  _MemoryFile(this.bytes, this.closed);
  final Uint8List bytes;
  final void Function(_MemoryFile file) closed;
  @override
  int get length => bytes.length;
  @override
  Uint8List readAt(int position, int count) =>
      Uint8List.sublistView(bytes, position, position + count);
  @override
  void close() => closed(this);
}

final class _MemoryOutput implements fs.OutputStream {
  _MemoryOutput(this.done);
  final void Function(Uint8List bytes) done;
  final out = BytesBuilder();
  @override
  void add(List<int> data) => out.add(data);
  @override
  void close() => done(out.takeBytes());
}

void main() {
  late Directory temporary;
  setUp(() => temporary = Directory.systemTemp.createTempSync('dataset'));
  tearDown(() => temporary.deleteSync(recursive: true));

  final sales = pa.table({
    'year': [2023, 2024, 2024, 2023],
    'price': [1.5, 2.5, 3.5, 4.5],
    'city': ['Oslo', 'Rome', 'Oslo', 'Rome'],
  });

  test('every format reads and writes through any file system', () {
    for (final format in ['parquet', 'ipc', 'feather', 'csv']) {
      final memory = _MemoryFileSystem();
      ds.writeDataset(
        sales,
        'data',
        format: format,
        partitioning: ['year'],
        partitioningFlavor: 'hive',
        filesystem: memory,
      );
      expect(memory.files.keys, hasLength(2), reason: format);
      final data = ds.dataset(
        'data',
        format: format,
        partitioning: 'hive',
        filesystem: memory,
      );
      memory.opened.clear();
      final found = data.toTable(
        columns: ['price', 'city'],
        filter: pc.field('year').equal(2024),
      );
      expect(found.toDartMap(), {
        'price': [2.5, 3.5],
        'city': ['Rome', 'Oslo'],
      }, reason: format);
      expect(memory.opened.toSet(), {
        for (final path in memory.files.keys)
          if (path.contains('year=2024')) path,
      }, reason: '$format opens other files');
    }
  });

  test('no file stays open, however a scan ends', () {
    for (final format in ['parquet', 'ipc', 'csv', 'json', 'orc']) {
      final memory = _MemoryFileSystem();
      for (final name in ['a', 'b']) {
        final path = '${temporary.path}/$name';
        switch (format) {
          case 'json':
            memory.files['data/$name'] = Uint8List.fromList(
              '{"v": 1}\n{"v": 2}\n{"v": 3}\n'.codeUnits,
            );
          case 'orc':
            orc.writeTable(
              pa.table({
                'v': [1, 2, 3],
              }),
              path,
            );
            memory.files['data/$name'] = File(path).readAsBytesSync();
          default:
            ds.writeDataset(
              pa.table({
                'v': [1, 2, 3],
              }),
              'data',
              format: format,
              filesystem: memory,
              basenameTemplate: '$name{i}',
              existingDataBehavior: 'overwrite_or_ignore',
            );
        }
      }
      final data = ds.dataset('data', format: format, filesystem: memory);
      expect(data.head(1).numRows, 1);
      expect(data.scanner(batchSize: 1).head(2).numRows, 2);
      expect(data.take([0]).numRows, 1);
      expect(data.countRows(), 6);
      expect(data.countRows(filter: pc.field('v') > 2), 2);
      expect(data.toTable().numRows, 6);
      expect(
        () => data.toTable(columns: {'x': pc.divideChecked(pc.field('v'), 0)}),
        throwsA(isA<pa.ArrowInvalid>()),
      );
      memory.files['data/b'] = memory.files['data/b0'] = Uint8List(3);
      try {
        ds.dataset('data', format: format, filesystem: memory).toTable();
      } on Object {
        // Broken in every format but CSV.
      }
      expect(memory.opened, isNotEmpty);
      expect(memory.unclosed, isEmpty, reason: format);
    }
  });

  test('readers and writers take the files of a file system', () {
    final memory = _MemoryFileSystem();
    void write(String path, void Function(fs.OutputStream out) body) {
      final out = memory.openOutputStream(path);
      body(out);
      out.close();
    }

    write('a.parquet', (out) => pq.writeTable(sales, out));
    write('a.csv', (out) => csv.writeCsv(sales, out));
    write(
      'a.arrow',
      (out) => ipc.newFile(sales.schema, sink: out)
        ..writeTable(sales)
        ..close(),
    );
    final expected = sales.toDartMap();
    expect(
      pq.readTable(memory.openInputFile('a.parquet')).toDartMap(),
      expected,
    );
    expect(pq.readTable('a.parquet', filesystem: memory).toDartMap(), expected);
    expect(csv.readCsv(memory.openInputFile('a.csv')).toDartMap(), expected);
    expect(
      ipc.openFile(memory.openInputFile('a.arrow')).readAll().toDartMap(),
      expected,
    );
  });

  test('writes a stream of batches with few files open', () {
    final path = temporary.path;
    final written = <String>[];
    Iterable<pa.RecordBatch> batches() sync* {
      for (var i = 0; i < 5; i++) {
        yield* sales.toBatches();
      }
    }

    expect(
      () => ds.writeDataset(batches(), path, format: 'parquet'),
      throwsArgumentError,
    );
    ds.writeDataset(
      batches(),
      path,
      schema: sales.schema,
      format: 'parquet',
      partitioning: ['city'],
      maxOpenFiles: 1,
      fileVisitor: (file) {
        expect(file.size, File(file.path).lengthSync());
        written.add('${file.metadata!.numRows}');
      },
    );
    // One file at a time: every change of city starts another.
    expect(written, hasLength(10));
    final data = ds.dataset(path, partitioning: ['city']);
    expect(data.countRows(), 20);
    expect(data.countRows(filter: pc.field('city').equal('Oslo')), 10);
  });

  test('CSV files are decompressed by name and typed by the schema', () {
    File('${temporary.path}/a.csv.gz')
        .writeAsBytesSync(gzip.encode('v,n\n1,x\n'.codeUnits));
    File('${temporary.path}/b.csv').writeAsStringSync('n,v\ny,2.5\n');
    final data = ds.dataset(
      temporary.path,
      format: 'csv',
      schema: pa.schema([
        pa.field('v', pa.float64()),
        pa.field('n', pa.string()),
      ]),
    );
    expect(data.toTable().toDartMap(), {
      'v': [1.0, 2.5],
      'n': ['x', 'y'],
    });
    final options = ds.CsvFileFormat(
      parseOptions: csv.ParseOptions(delimiter: ';'),
    );
    File('${temporary.path}/c.txt').writeAsStringSync('v;n\n7;z\n');
    expect(
      ds
          .dataset('${temporary.path}/c.txt', format: options)
          .toTable()
          .toDartMap(),
      {
        'v': [7],
        'n': ['z'],
      },
    );
  });

  test('datasets join and combine', () {
    final years = ds.dataset(
      pa.table({
        'year': [2024],
        'good': [true],
      }),
    );
    final joined = ds
        .dataset(sales)
        .join(years, 'year', joinType: 'inner')
        .toTable();
    expect(joined.toDartMap()['price'], [2.5, 3.5]);
    final both = ds.dataset([ds.dataset(sales), years]);
    expect(both.countRows(), 5);
    expect(both.toTable(columns: ['good']).toDartMap()['good'], [
      ...List.filled(4, null),
      true,
    ]);
  });

  test('parquetDataset reads the files of a _metadata file', () {
    final path = '${temporary.path}/_metadata';
    pq.writeMetadata(sales.schema, path);
    expect(ds.parquetDataset(path).files, isEmpty);
    expect(ds.parquetDataset(path).schema, sales.schema);
  });

  test('writeToDataset adds files on every call', () {
    final path = '${temporary.path}/all';
    pq.writeToDataset(sales, path, partitionCols: ['city']);
    pq.writeToDataset(sales, path, partitionCols: ['city']);
    final read = pq.readTable(path, filters: [('city', '=', 'Rome')]);
    expect(read.numRows, 4);
    expect(read.column('city').toDartList().toSet(), {'Rome'});
  });
}
