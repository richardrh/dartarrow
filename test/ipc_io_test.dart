// Incremental IPC and Feather I/O through paths, files, sinks and chunked
// streams, which the PyArrow oracle (bytes only) cannot express.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart';
import 'package:dartarrow/feather.dart' as feather;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('ipc_io'));
  tearDown(() => temp.deleteSync(recursive: true));

  final schema = Schema([field('a', int64()), field('s', string())]);
  final batches = [
    for (var i = 0; i < 3; i++)
      RecordBatch.fromArrays([
        array([i, null, i * 10], type: int64()),
        array(['x$i', 'y', null]),
      ], schema: schema),
  ];
  final options = ipc.IpcWriteOptions(compression: 'zstd');

  Uint8List memory(bool file) {
    final writer = file
        ? ipc.newFile(schema, options: options)
        : ipc.newStream(schema, options: options);
    for (final batch in batches) {
      file
          ? (writer as ipc.RecordBatchFileWriter).writeBatch(batch)
          : (writer as ipc.RecordBatchStreamWriter).writeBatch(batch);
    }
    return file
        ? (writer as ipc.RecordBatchFileWriter).close()
        : (writer as ipc.RecordBatchStreamWriter).close();
  }

  test(
    'writers to a path, File and IOSink match the in-memory bytes',
    () async {
      final path = '${temp.path}/a.arrow';
      final file = ipc.newFile(schema, sink: path, options: options);
      batches.forEach(file.writeBatch);
      expect(file.close(), isEmpty);
      expect(File(path).readAsBytesSync(), memory(true));

      final streamFile = File('${temp.path}/a.arrows');
      final stream = ipc.newStream(schema, sink: streamFile, options: options);
      batches.forEach(stream.writeBatch);
      stream.close();
      expect(streamFile.readAsBytesSync(), memory(false));

      final sinkFile = File('${temp.path}/b.arrows');
      final sink = sinkFile.openWrite();
      final viaSink = ipc.newStream(schema, sink: sink, options: options);
      batches.forEach(viaSink.writeBatch);
      viaSink.close();
      await sink.close();
      expect(sinkFile.readAsBytesSync(), memory(false));
    },
  );

  test('readers over a path or File read batch by batch', () {
    final path = '${temp.path}/c.arrow';
    File(path).writeAsBytesSync(memory(true));
    final reader = ipc.openFile(File(path));
    expect(reader.numRecordBatches, 3);
    expect(reader.getBatch(2).equals(batches[2]), isTrue);
    expect(reader.getBatch(0).equals(batches[0]), isTrue);
    reader.close();

    final streamPath = '${temp.path}/c.arrows';
    File(streamPath).writeAsBytesSync(memory(false));
    final stream = ipc.openStream(streamPath);
    expect(stream.readNextBatch()!.equals(batches[0]), isTrue);
    stream.close();
    expect(stream.readNextBatch(), isNull);
    expect(ipc.openStream(streamPath).readAll().numRows, 9);
  });

  test(
    'readStreamAsync decodes chunked input and reports truncation',
    () async {
      final bytes = memory(false);
      for (final size in [1, 5, 64, bytes.length]) {
        final chunks = [
          for (var i = 0; i < bytes.length; i += size)
            bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size),
        ];
        final read = await ipc
            .readStreamAsync(Stream.fromIterable(chunks))
            .toList();
        expect(read.length, 3);
        expect(read[1].equals(batches[1]), isTrue);
      }
      final truncated = bytes.sublist(0, bytes.length - 20);
      await expectLater(
        ipc.readStreamAsync(Stream.value(truncated)).toList(),
        throwsFormatException,
      );
      await expectLater(
        ipc.readStreamAsync(const Stream.empty()).toList(),
        throwsFormatException,
      );
    },
  );

  test('legacy framing omits the continuation marker', () {
    final writer = ipc.newStream(
      schema,
      options: ipc.IpcWriteOptions(useLegacyFormat: true),
    )..writeBatch(batches[0]);
    final bytes = writer.close();
    expect(bytes.sublist(0, 4), isNot([255, 255, 255, 255]));
    expect(bytes.sublist(bytes.length - 4), [0, 0, 0, 0]);
    expect(ipc.openStream(bytes).readAll().numRows, 3);
  });

  test('options and statistics print as in PyArrow', () {
    expect(
      ipc.IpcWriteOptions(compression: 'zstd').toString(),
      '<pyarrow.ipc.IpcWriteOptions allow_64bit=False use_legacy_format=False '
      'metadata_version=V5 compression="zstd" use_threads=True '
      'emit_dictionary_deltas=False unify_dictionaries=False>',
    );
    expect(
      ipc.IpcReadOptions().toString(),
      '<pyarrow.ipc.IpcReadOptions ensure_native_endian=True '
      'ensure_alignment=Any use_threads=True included_fields=[]>',
    );
    final writer = ipc.newStream(schema);
    expect(writer.stats, const ipc.WriteStats(0, 0, 0, 0, 0));
    writer.writeBatch(batches[0]);
    expect(
      writer.stats.toString(),
      'WriteStats(num_messages=2, num_record_batches=1, '
      'num_dictionary_batches=0, num_dictionary_deltas=0, '
      'num_replaced_dictionaries=0)',
    );
  });

  test('Feather files on disk', () {
    final path = '${temp.path}/t.feather';
    final table = Table.fromBatches(batches);
    expect(feather.writeFeather(table, path, chunksize: 2), isEmpty);
    final file = ipc.openFile(path);
    expect(file.numRecordBatches, 6);
    file.close();
    final read = feather.readTable(path, columns: ['s']);
    expect(read.schema.names, ['s']);
    expect(read.column(0).toDartList(), table.column(1).toDartList());
    expect(
      feather.readFeather(File(path)).equals(table.combineChunks()),
      isTrue,
    );
  });
}
