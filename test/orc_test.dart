// What the ORC oracle cannot express: the writer's own API. PyArrow checks
// the files this writer makes in tool/conformance/orc_interop.py.
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/orc.dart' as orc;
import 'package:test/test.dart';

void main() {
  final table = pa.Table.fromDartMap({
    'i': [1, null, 3, 4],
    's': ['a', 'b', null, 'a'],
    'l': [
      [1, 2],
      null,
      <int>[],
      [3],
    ],
  });

  test('a writer given several tables writes them in order', () {
    final sink = BytesBuilder();
    final writer = orc.ORCWriter(sink, stripeSize: 1);
    writer.write(table);
    writer.write(table.slice(1, 2));
    writer.close();
    expect(writer.isOpen, isFalse);
    final file = orc.ORCFile(sink.toBytes());
    expect(file.nstripes, 2);
    expect(
      file.read().toDartMap(),
      pa.Table.fromBatches([
        ...table.toBatches(),
        ...table.slice(1, 2).toBatches(),
      ]).toDartMap(),
    );
  });

  test('a writer rejects another schema and writes after close', () {
    final writer = orc.ORCWriter(BytesBuilder());
    writer.write(table);
    expect(
      () => writer.write(table.select(['i'])),
      throwsA(isA<pa.ArrowTypeError>()),
    );
    writer.close();
    expect(() => writer.write(table), throwsStateError);
  });

  test('a writer given nothing writes nothing', () {
    final sink = BytesBuilder();
    orc.ORCWriter(sink).close();
    expect(sink.length, 0);
  });

  test('files are written to and read from paths', () {
    final directory = Directory.systemTemp.createTempSync('orc_test');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = '${directory.path}/t.orc';
    orc.writeTable(table, path, compression: 'zstd');
    expect(orc.readTable(path).toDartMap(), table.toDartMap());
    orc.writeTable(table, File(path), fileVersion: '0.11');
    final file = orc.ORCFile(File(path));
    expect(file.fileVersion, '0.11');
    expect(file.read(columns: ['s']).toDartMap(), {
      's': ['a', 'b', null, 'a'],
    });
    file.close();
    expect(file.read, throwsStateError);
  });

  test('record batches are written like tables', () {
    final sink = BytesBuilder();
    orc.writeTable(table.toBatches().single, sink);
    expect(orc.readTable(sink.toBytes()).toDartMap(), table.toDartMap());
  });
}
