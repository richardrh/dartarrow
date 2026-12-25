// Replays tool/conformance/oracle_ipcfull.py: what PyArrow 26 reads from
// IPC and Feather files written with every option, its writer statistics,
// single messages and argument errors.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/feather.dart' as feather;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/ipcfull_pyarrow.json';

/// Deliberate differences: cases where this package raises another error.
final _errors = <RegExp, String>{
  // A truncated message is malformed input: FormatException, not
  // PyArrow's ArrowInvalid.
  RegExp(r'^read message short$'): 'FormatException',
  // Times beyond one day are rejected as malformed; PyArrow's validation
  // raises ArrowInvalid.
  RegExp(r'^bigendian generated_datetime'): 'FormatException',
};

Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  (final Object? key, final Object? item) => [_plain(key), _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

pa.Table _table(String stream) =>
    ipc.openStream(base64Decode(stream)).readAll();

void _expectTable(pa.Table actual, pa.Table expected) {
  expect(actual.schema.toArrowString(), expected.schema.toArrowString());
  expect(actual.numRows, expected.numRows);
  actual.validate(full: true);
  for (var i = 0; i < expected.numColumns; i++) {
    expect(
      _plain(actual.columns[i].toDartList()),
      _plain(expected.columns[i].toDartList()),
      reason: expected.schema.fields[i].name,
    );
  }
}

Map<String, String>? _metadata(Map<Uint8List, Uint8List>? metadata) =>
    metadata == null || metadata.isEmpty
    ? null
    : {
        for (final MapEntry(:key, :value) in metadata.entries)
          utf8.decode(key): utf8.decode(value),
      };

List<int> _stats(ipc.IpcStats s) => [
  s.numMessages,
  s.numRecordBatches,
  s.numDictionaryBatches,
  s.numDictionaryDeltas,
  s.numReplacedDictionaries,
];

ipc.IpcWriteOptions _writeOptions(Map<String, Object?> o) =>
    ipc.IpcWriteOptions(
      compression: switch (o['compression']) {
        [final String name, final int level] => pa.Codec(
          name,
          compressionLevel: level,
        ),
        final Object? other => other,
      },
      metadataVersion:
          ipc.MetadataVersion.values[o['metadata_version'] as int? ?? 4],
      useLegacyFormat: o['use_legacy_format'] as bool? ?? false,
      emitDictionaryDeltas: o['emit_dictionary_deltas'] as bool? ?? false,
      unifyDictionaries: o['unify_dictionaries'] as bool? ?? false,
    );

Matcher _throws(String error) =>
    throwsA(predicate((e) => arrowErrorClass(e!) == error, 'is $error'));

typedef _Read = (pa.Table, List<int>?, List<Object?>?, Object?, List<int>?);

_Read _read(Object source, String format, Map<String, Object?> c) {
  final options = c['options'] as Map<String, Object?>? ?? const {};
  final readOptions = ipc.IpcReadOptions(
    includedFields: (options['included_fields'] as List?)?.cast<int>(),
    ensureNativeEndian: options['ensure_native_endian'] as bool? ?? true,
  );
  switch (format) {
    case 'feather':
      final columns = (c['columns'] as List?)?.cast<Object>();
      return (
        feather.readTable(source, columns: columns),
        null,
        null,
        null,
        null,
      );
    case 'file':
      final reader = ipc.openFile(source, options: readOptions);
      final items = [
        for (var i = 0; i < reader.numRecordBatches; i++)
          reader.getBatchWithCustomMetadata(i),
      ];
      reader.close();
      return (
        pa.Table.fromBatches([
          for (final item in items) item.batch,
        ], schema: reader.schema),
        [for (final item in items) item.batch.numRows],
        [for (final item in items) _metadata(item.customMetadata)],
        _metadata(reader.metadata),
        _stats(reader.stats),
      );
    default:
      final reader = ipc.openStream(source, options: readOptions);
      final items = <ipc.RecordBatchWithMetadata>[];
      for (
        var item = reader.readNextBatchWithCustomMetadata();
        item != null;
        item = reader.readNextBatchWithCustomMetadata()
      ) {
        items.add(item);
      }
      return (
        pa.Table.fromBatches([
          for (final item in items) item.batch,
        ], schema: reader.schema),
        [for (final item in items) item.batch.numRows],
        [for (final item in items) _metadata(item.customMetadata)],
        null,
        _stats(reader.stats),
      );
  }
}

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final files = [
    for (final file in fixture['files']! as List) base64Decode(file as String),
  ];
  final temp = Directory.systemTemp.createTempSync('ipcfull_oracle');
  tearDownAll(() => temp.deleteSync(recursive: true));

  group('reads', () {
    for (final raw in fixture['reads']! as List) {
      final c = raw as Map<String, Object?>;
      final id = c['id']! as String;
      test(id, () async {
        final bytes = files[c['file']! as int];
        final format = c['format']! as String;
        final expected = c['expected']! as Map<String, Object?>;
        final error =
            _errors.entries
                .where((e) => e.key.hasMatch(id))
                .firstOrNull
                ?.value ??
            expected['error'] as String?;
        if (error != null) {
          expect(() => _read(bytes, format, c), _throws(error));
          return;
        }
        final want = _table(expected['table']! as String);
        final (table, batches, custom, footer, stats) = _read(bytes, format, c);
        _expectTable(format == 'feather' ? table.combineChunks() : table, want);
        if (format == 'feather') return;
        expect(batches, expected['batches']);
        expect(custom, expected['custom']);
        expect(footer, expected['footer']);
        expect(stats, expected['stats']);

        // The same file read from disk, and a stream read asynchronously in
        // small chunks, give the same batches.
        final path = '${temp.path}/${id.hashCode}';
        File(path).writeAsBytesSync(bytes);
        final fromFile = _read(path, format, c);
        _expectTable(fromFile.$1, want);
        expect(fromFile.$2, batches);
        if (format == 'stream') {
          final chunks = [
            for (var i = 0; i < bytes.length; i += 7)
              bytes.sublist(i, i + 7 > bytes.length ? bytes.length : i + 7),
          ];
          final async = await ipc
              .readStreamAsync(
                Stream.fromIterable(chunks),
                options: ipc.IpcReadOptions(
                  includedFields:
                      ((c['options'] as Map?)?['included_fields'] as List?)
                          ?.cast<int>(),
                ),
              )
              .toList();
          expect([for (final b in async) b.numRows], batches);
          if (async.isNotEmpty) {
            _expectTable(pa.Table.fromBatches(async), want);
          }
        }
      });
    }
  });

  group('writes', () {
    for (final raw in fixture['writes']! as List) {
      final c = raw as Map<String, Object?>;
      test(c['id'], () {
        final input = ipc.openStream(base64Decode(c['input']! as String));
        final batches = input.toList();
        final schema = input.schema;
        final options = _writeOptions(c['options']! as Map<String, Object?>);
        final file = c['format'] == 'file';
        final expected = c['expected']! as Map<String, Object?>;
        late final ipc.IpcStats stats;
        Uint8List write() {
          final table = pa.Table.fromBatches(batches, schema: schema);
          if (file) {
            final writer = ipc.newFile(schema, options: options);
            switch (c['method']) {
              case 'batches':
                batches.forEach(writer.writeBatch);
              case 'chunked':
                writer.writeTable(table, maxChunkSize: 4);
              default:
                writer.writeTable(table);
            }
            stats = writer.stats;
            return writer.close();
          }
          final writer = ipc.newStream(schema, options: options);
          switch (c['method']) {
            case 'batches':
              batches.forEach(writer.writeBatch);
            case 'chunked':
              writer.writeTable(table, maxChunkSize: 4);
            default:
              writer.writeTable(table);
          }
          stats = writer.stats;
          return writer.close();
        }

        if (expected['error'] case final String error) {
          expect(write, _throws(error));
          return;
        }
        final bytes = write();
        expect(_stats(stats), expected['stats']);
        if (options.codec != null &&
            options.metadataVersion != ipc.MetadataVersion.v5) {
          // PyArrow writes these but cannot read them back either.
          expect(
            () => file
                ? ipc.openFile(bytes).readAll()
                : ipc.openStream(bytes).readAll(),
            throwsA(isA<pa.ArrowInvalid>()),
          );
          return;
        }
        final back = file
            ? ipc.openFile(bytes).readAll()
            : ipc.openStream(bytes).readAll();
        _expectTable(back, pa.Table.fromBatches(batches, schema: schema));
      });
    }
  });

  group('messages', () {
    for (final raw in fixture['messages']! as List) {
      final c = raw as Map<String, Object?>;
      final id = c['id']! as String;
      test(id, () {
        final error =
            _errors.entries
                .where((e) => e.key.hasMatch(id))
                .firstOrNull
                ?.value ??
            c['error'] as String?;
        if (error != null) {
          expect(
            () => ipc.readMessage(files[c['file']! as int]),
            _throws(error),
          );
          return;
        }
        if (c['messages'] case final List messages) {
          final reader = ipc.MessageReader.openStream(files[c['file']! as int]);
          expect([
            for (final m in reader)
              [m.type, m.metadataVersion.index, m.body.size],
          ], messages);
          return;
        }
        if (c['size'] case final int size) {
          final batch = _table(c['input']! as String).toBatches().single;
          // The metadata FlatBuffer is laid out differently from Arrow C++'s,
          // so the size differs by a few bytes of padding.
          expect(ipc.getRecordBatchSize(batch), batch.serialize().size);
          expect((ipc.getRecordBatchSize(batch) - size).abs(), lessThan(64));
          return;
        }
        if (id == 'schema serialize') {
          final schema = _table(c['input']! as String).schema;
          final pyarrow = base64Decode(c['serialized']! as String);
          expect(ipc.readSchema(pyarrow), schema);
          expect(ipc.readSchema(schema.serialize()), schema);
          return;
        }
        final data = files[c['file']! as int];
        final message = ipc.readMessage(data);
        expect(message.type, c['type']);
        expect(message.metadataVersion.index, c['metadata_version']);
        expect(message.metadata.size, c['metadata_length']);
        expect(message.body.size, c['body_length']);
        expect(
          message.serialize().bytes,
          base64Decode(c['serialized']! as String),
        );
        expect(message.equals(ipc.readMessage(message.serialize())), isTrue);
        final schema = _table(c['with']! as String).schema;
        for (final (key, read) in [
          (
            'schema',
            () => pa.Table.fromBatches([], schema: ipc.readSchema(data)),
          ),
          (
            'batch',
            () => pa.Table.fromBatches([ipc.readRecordBatch(message, schema)]),
          ),
        ]) {
          final want = c[key]! as Map<String, Object?>;
          if (want['error'] case final String error) {
            expect(read, _throws(error), reason: key);
          } else {
            _expectTable(read(), _table(want['table']! as String));
          }
        }
      });
    }
  });

  group('errors', () {
    for (final raw in fixture['errors']! as List) {
      final c = raw as Map<String, Object?>;
      test(c['id'], () {
        final expected = c['expected']! as Map<String, Object?>;
        Object? call() {
          if (c['call'] == 'options') {
            return ipc.IpcWriteOptions(compression: c['compression'])
                .compression;
          }
          final arguments = c['arguments']! as Map<String, Object?>;
          final table = c['input'] == null
              ? pa.Table.fromDartMap({
                  'a': [1, 2],
                })
              : _table(c['input']! as String);
          return feather.writeFeather(
            table,
            null,
            compression: arguments['compression'] as String?,
            chunksize: arguments['chunksize'] as int?,
            version: arguments['version'] as int? ?? 2,
          );
        }

        if (expected['error'] case final String error) {
          expect(call, _throws(error));
        } else {
          expect(call(), expected['value']);
        }
      });
    }
  });
}
