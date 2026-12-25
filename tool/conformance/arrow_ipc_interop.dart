// Dart half of the PyArrow interoperability loop.
//
// Reads every committed PyArrow fixture in test/conformance/fixtures/arrow_ipc with the
// public dartarrow IPC readers (PyArrow -> Dart), then re-encodes the
// decoded table with the public writers into an output directory mirroring
// `<family>/<name>.arrow|.arrows`. `tool/conformance/arrow_ipc_interop.py verify` then reads
// those files with PyArrow and compares them to the PyArrow expectations
// (Dart -> PyArrow), so a pass means real interoperability rather than a Dart
// self-round-trip.
//
// Usage:
//   dart run tool/conformance/arrow_ipc_interop.dart --out build/arrow_ipc_dart [--only family]
//   .venv/bin/python tool/conformance/arrow_ipc_interop.py verify \
//        --output build/arrow_ipc_dart
//
// Each fixture is also written in variants that PyArrow verifies the same
// way: `<name>.<variant>.arrow|.arrows` with LZ4 or ZSTD body compression,
// metadata V4, legacy framing or dictionary deltas, and `<name>.feather`
// through `writeFeather`. `extras/` holds files whose expectations live in
// the Python script: footer and per-batch custom metadata, and a stream of
// growing dictionaries written as deltas.
//
// Fixtures the Dart codec rejects (UnsupportedError/FormatException) are
// reported as UNSUPPORTED/READ-FAIL and simply not written; the Python
// verifier then lists them as MISSING. Exit code is 1 only for unexpected
// errors (anything other than an explicit UnsupportedError), or for any
// failure when `--strict` is given.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart';
import 'package:dartarrow/feather.dart' as feather;
import 'package:dartarrow/ipc.dart' as ipc;

const _extensions = {'file': '.arrow', 'stream': '.arrows'};

/// Writer options of each variant; `legacy` applies to streams only.
final _variants = <String, ipc.IpcWriteOptions>{
  'lz4': ipc.IpcWriteOptions(compression: 'lz4'),
  'zstd': ipc.IpcWriteOptions(compression: Codec('zstd', compressionLevel: 7)),
  'v4': ipc.IpcWriteOptions(metadataVersion: ipc.MetadataVersion.v4),
  'legacy': ipc.IpcWriteOptions(useLegacyFormat: true),
  'deltas': ipc.IpcWriteOptions(emitDictionaryDeltas: true),
};

Uint8List _write(
  String format,
  Schema schema,
  List<RecordBatch> batches, [
  ipc.IpcWriteOptions? options,
]) {
  if (format == 'file') {
    final writer = ipc.newFile(schema, options: options);
    batches.forEach(writer.writeBatch);
    return writer.close();
  }
  final writer = ipc.newStream(schema, options: options);
  batches.forEach(writer.writeBatch);
  return writer.close();
}

/// Files whose expectations are in `arrow_ipc_interop.py` (`EXTRAS`).
void _writeExtras(String out) {
  Directory('$out/extras').createSync(recursive: true);
  final schema = Schema(
    [field('a', int32()), field('s', string())],
    metadata: {'schema': 'meta'},
  );
  final batch = RecordBatch.fromArrays([
    array([1, null, 3], type: int32()),
    array(['x', 'y', null]),
  ], schema: schema);
  // Written to the path message by message.
  final file =
      ipc.newFile(
          schema,
          sink: '$out/extras/metadata.arrow',
          options: ipc.IpcWriteOptions(compression: 'zstd'),
          metadata: {'footer': 'value', 'empty': ''},
        )
        ..writeBatch(batch, customMetadata: {'batch': '0'})
        ..writeBatch(batch.slice(1))
        ..writeBatch(batch, customMetadata: {'batch': '2', 'k': 'v'});
  file.close();
  final stream = ipc.newStream(
    schema,
    sink: File('$out/extras/metadata.arrows'),
  )..writeBatch(batch, customMetadata: {'batch': '0'});
  stream.close();

  final type = dictionary(int16(), string());
  final dictSchema = Schema([field('d', type)]);
  RecordBatch words(List<String> values, List<int> indices) =>
      RecordBatch.fromArrays([
        Array.fromDictionary(array(indices, type: int16()), array(values)),
      ], schema: dictSchema);
  final growing = [
    words(['a', 'b'], [0, 1]),
    words(['a', 'b', 'c'], [2, 0]),
    words(['a', 'b', 'c', 'd'], [3]),
    words(['z'], [0, 0]),
  ];
  final deltas = ipc.IpcWriteOptions(emitDictionaryDeltas: true);
  File('$out/extras/deltas.arrows')
      .writeAsBytesSync(_write('stream', dictSchema, growing, deltas));
  File(
    '$out/extras/deltas.arrow',
  ).writeAsBytesSync(_write('file', dictSchema, growing.sublist(0, 3), deltas));
}

Future<void> main(List<String> args) async {
  var out = 'build/arrow_ipc_dart';
  var fixtures = 'test/conformance/fixtures/arrow_ipc';
  var strict = false;
  final only = <String>{};
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--out':
        out = args[++i];
      case '--fixtures':
        fixtures = args[++i];
      case '--only':
        only.add(args[++i]);
      case '--strict':
        strict = true;
      case '-h' || '--help':
        stdout.writeln(
          'dart run tool/conformance/arrow_ipc_interop.dart [--out DIR] [--fixtures DIR] '
          '[--only FAMILY]... [--strict]',
        );
        return;
      default:
        stderr.writeln('unknown argument: ${args[i]}');
        exitCode = 64;
        return;
    }
  }

  final manifest = jsonDecode(
    File('$fixtures/manifest.json').readAsStringSync(),
  ) as Map<String, Object?>;
  var written = 0;
  var unsupported = 0;
  var failed = 0;
  for (final entry in (manifest['fixtures']! as List).cast<Map>()) {
    final family = entry['family'] as String;
    final name = entry['name'] as String;
    if (only.isNotEmpty && !only.contains(family)) continue;
    for (final format in (entry['formats'] as List).cast<String>()) {
      final rel = '$family/$name${_extensions[format]}';
      final input = File('$fixtures/$rel').readAsBytesSync();
      String status;
      try {
        // Batch boundaries (including empty batches) are written one by one.
        final Schema schema;
        final List<RecordBatch> batches;
        if (format == 'file') {
          final reader = ipc.openFile(input);
          schema = reader.schema;
          batches = [
            for (var i = 0; i < reader.numRecordBatches; i++)
              reader.getBatch(i),
          ];
        } else {
          final reader = ipc.openStream(input);
          schema = reader.schema;
          batches = reader.toList();
        }
        final bytes = _write(format, schema, batches);
        final table = Table.fromBatches(batches, schema: schema);
        final target = File('$out/$rel');
        target.parent.createSync(recursive: true);
        target.writeAsBytesSync(bytes);
        for (final MapEntry(key: variant, value: options)
            in _variants.entries) {
          if (variant == 'legacy' && format == 'file') continue;
          File('$out/$family/$name.$variant${_extensions[format]}')
              .writeAsBytesSync(_write(format, schema, batches, options));
        }
        if (format == 'file') {
          feather.writeFeather(table, '$out/$family/$name.feather');
        }
        written++;
        status = 'WROTE      $rel (${table.numRows} rows)';
      } on UnsupportedError catch (e) {
        unsupported++;
        status = 'UNSUPPORTED $rel: ${e.message}';
      } on FormatException catch (e) {
        failed++;
        status = 'READ-FAIL  $rel: ${e.message}';
      } catch (e) {
        failed++;
        status = 'ERROR      $rel: $e';
      }
      stdout.writeln(status);
    }
  }
  if (only.isEmpty) _writeExtras(out);
  stdout.writeln(
    '$written written, $unsupported unsupported, $failed failed -> $out',
  );
  if (failed > 0 || (strict && unsupported > 0)) exitCode = 1;
}
