// File handling and features beyond PyArrow; what is read from Parquet is
// covered by parquet_oracle_test.dart.
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/parquet.dart' as pq;
import 'package:test/test.dart';

const _path =
    'test/conformance/fixtures/parquet_testing/alltypes_plain.parquet';
const _nested =
    'test/conformance/fixtures/parquet_testing/nonnullable.impala.parquet';

void main() {
  test('a path, a File, bytes and a Buffer read the same', () {
    final bytes = File(_path).readAsBytesSync();
    final expected = pq.readTable(_path);
    expect(expected.numRows, 8);
    for (final source in [File(_path), bytes, pa.Buffer(bytes)]) {
      expect(pq.readTable(source).equals(expected), isTrue);
    }
    expect(pq.readSchema(_path), expected.schema);
    expect(pq.readMetadata(_path).numRows, 8);
    expect(() => pq.readTable(42), throwsA(isA<pa.ArrowTypeError>()));
    expect(
      () => pq.readTable('missing.parquet'),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('a closed file refuses to read and keeps its metadata', () {
    final file = pq.ParquetFile(_path);
    file
      ..close()
      ..close();
    expect(file.closed, isTrue);
    expect(file.read, throwsStateError);
    expect(file.metadata.numRows, 8);
  });

  test('filters may name struct fields', () {
    final all = pq.readTable(_nested);
    final a = all.columnNames.indexOf('nested_Struct');
    final value = ((all.columns[a].toDartList().single! as Map)['a']! as int);
    int rows(int wanted) => pq
        .readTable(
          _nested,
          columns: ['ID'],
          filters: [('nested_Struct.a', '=', wanted)],
        )
        .numRows;
    expect(rows(value), 1);
    expect(rows(value + 1), 0);
  });

  test('malformed filters are argument errors', () {
    for (final filters in <List<Object?>>[
      ['id'],
      [('id', '~', 1)],
      [('id', 'in', 1)],
      [
        <Object?>[],
        [('id', '=', 1)],
      ],
    ]) {
      expect(
        () => pq.readTable(_path, filters: filters),
        throwsArgumentError,
        reason: '$filters',
      );
    }
  });

  test('corruption raises Arrow errors only', () {
    final bytes = File(_path).readAsBytesSync();
    for (var i = 0; i < bytes.length; i++) {
      for (final value in [0x00, 0x7f, 0xff]) {
        final broken = Uint8List.fromList(bytes)..[i] = value;
        try {
          pq.readTable(broken);
        } on FormatException {
          continue;
        } on pa.ArrowInvalid {
          continue;
        } on UnsupportedError {
          continue;
        }
      }
    }
  });
}
