// What the CSV and JSON oracles cannot express: Dart sources and sinks.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/csv.dart' as csv;
import 'package:dartarrow/ndjson.dart' as json;
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('csv_ndjson'));
  tearDown(() => tmp.deleteSync(recursive: true));

  final text = Uint8List.fromList(utf8.encode('a,b\n1,x\n2,y\n3,z\n'));

  test('reads CSV from a path, File, Uint8List and Buffer alike', () {
    final file = File('${tmp.path}/t.csv')..writeAsBytesSync(text);
    final want = csv.readCsv(text).toDartMap();
    for (final source in [file.path, file, pa.Buffer(text)]) {
      expect(csv.readCsv(source).toDartMap(), want);
    }
    expect(want, {
      'a': [1, 2, 3],
      'b': ['x', 'y', 'z'],
    });
  });

  test('openCsv reads a file block by block', () {
    final file = File('${tmp.path}/t.csv')..writeAsBytesSync(text);
    final reader = csv.openCsv(
      file,
      readOptions: csv.ReadOptions(blockSize: 8),
    );
    expect(reader.schema.names, ['a', 'b']);
    final first = reader.readNextBatch()!;
    expect(first.numRows, greaterThan(0));
    final rest = reader.toList();
    expect(first.numRows + rest.fold<int>(0, (n, b) => n + b.numRows), 3);
    expect(reader.readNextBatch(), isNull);
  });

  test('writes CSV to a path, an IOSink and a BytesBuilder', () {
    final table = csv.readCsv(text);
    final path = '${tmp.path}/out.csv';
    csv.writeCsv(table, path);
    final bytes = BytesBuilder();
    csv.writeCsv(table, bytes);
    final expected = '"a","b"\n1,"x"\n2,"y"\n3,"z"\n';
    expect(File(path).readAsStringSync(), expected);
    expect(utf8.decode(bytes.takeBytes()), expected);

    final sinkFile = File('${tmp.path}/sink.csv');
    final sink = sinkFile.openWrite();
    final writer = csv.CsvWriter(sink, table.schema)
      ..write(table.toBatches().first);
    writer.close();
    return sink.close().then((_) {
      expect(sinkFile.readAsStringSync(), expected);
    });
  });

  test('rejects unknown sources and sinks', () {
    expect(() => csv.readCsv(42), throwsA(isA<pa.ArrowTypeError>()));
    expect(() => json.readJson(42), throwsA(isA<pa.ArrowTypeError>()));
    final table = csv.readCsv(text);
    expect(() => csv.writeCsv(table, 42), throwsA(isA<pa.ArrowTypeError>()));
    expect(
      () => csv.writeCsv(42, BytesBuilder()),
      throwsA(isA<pa.ArrowTypeError>()),
    );
  });

  test('reads JSON from a File and a Buffer', () {
    final bytes = Uint8List.fromList(utf8.encode('{"a":1}\n{"a":2.5}\n'));
    final file = File('${tmp.path}/t.jsonl')..writeAsBytesSync(bytes);
    for (final source in [file, pa.Buffer(bytes)]) {
      expect(json.readJson(source).toDartMap(), {
        'a': [1.0, 2.5],
      });
    }
    expect(json.openJson(file).readAll().numRows, 2);
  });
}
