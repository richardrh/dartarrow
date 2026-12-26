// Writing Parquet: round trips through this package's reader over the tables
// of the reader oracle, and the writer's API. PyArrow checks the files this
// writer makes in tool/conformance/parquet_interop.py.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/parquet.dart' as pq;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';

const _fixture = 'test/conformance/fixtures/parquet_pyarrow.json';

Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  (final Object? key, final Object? item) => [_plain(key), _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

void _expectSame(pa.Table actual, pa.Table expected, String reason) {
  actual.validate(full: true);
  expect(actual.numRows, expected.numRows, reason: reason);
  expect(
    actual.schema.toArrowString(),
    expected.schema.toArrowString(),
    reason: reason,
  );
  for (var i = 0; i < expected.numColumns; i++) {
    expect(
      _plain(actual.columns[i].toDartList()),
      _plain(expected.columns[i].toDartList()),
      reason: '$reason ${expected.schema.fields[i].name}',
    );
  }
}

/// Writer options that every table goes through.
final _variants = <String, Uint8List? Function(pa.Table)>{
  'default': (t) => pq.writeTable(t, null),
  'plain v2 pages': (t) => pq.writeTable(
    t,
    null,
    useDictionary: false,
    dataPageVersion: '2.0',
    compression: 'zstd',
    rowGroupSize: 7,
  ),
  'small pages': (t) => pq.writeTable(
    t,
    null,
    dataPageSize: 16,
    writeBatchSize: 3,
    maxRowsPerPage: 4,
    compression: 'gzip',
    writePageIndex: true,
    writePageChecksum: true,
  ),
  'dictionary fallback': (t) => pq.writeTable(
    t,
    null,
    dictionaryPagesizeLimit: 8,
    writeBatchSize: 2,
    compression: 'lz4',
  ),
  'byte stream split': (t) => pq.writeTable(
    t,
    null,
    useByteStreamSplit: true,
    compression: 'snappy',
    useCompliantNestedType: false,
  ),
};

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final tables = <String, pa.Table>{};
  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    final value = (c['expected']! as Map)['value'] as String?;
    if (value == null || !(id.startsWith('type ') || id.startsWith('nested'))) {
      continue;
    }
    final table = ipc.openStream(base64Decode(value)).readAll();
    if (table.numColumns > 0) tables[id] = table;
  }

  group('round trip of the reader oracle tables', () {
    for (final MapEntry(key: id, value: table) in tables.entries) {
      test(id, () {
        for (final MapEntry(key: label, value: write) in _variants.entries) {
          final bytes = write(table)!;
          final back = pq.readTable(bytes, pageChecksumVerification: true);
          _expectSame(back, table, '$label of $id');
        }
      });
    }
  });

  test('every encoding round trips', () {
    final table = pa.Table.fromDartMap({
      'i': [for (var i = 0; i < 300; i++) i % 7 == 0 ? null : i * i - 5000],
      's': [for (var i = 0; i < 300; i++) i % 5 == 0 ? null : 'v${i ~/ 3}'],
      'b': [for (var i = 0; i < 300; i++) i % 3 == 0],
      'f': [for (var i = 0; i < 300; i++) i / 3],
    });
    for (final (column, encoding) in [
      ('i', 'DELTA_BINARY_PACKED'),
      ('i', 'BYTE_STREAM_SPLIT'),
      ('s', 'DELTA_LENGTH_BYTE_ARRAY'),
      ('s', 'DELTA_BYTE_ARRAY'),
      ('b', 'RLE'),
      ('f', 'BYTE_STREAM_SPLIT'),
      ('f', 'PLAIN'),
    ]) {
      for (final version in ['1.0', '2.0']) {
        final bytes = pq.writeTable(
          table,
          null,
          useDictionary: false,
          columnEncoding: {column: encoding},
          dataPageVersion: version,
          dataPageSize: 100,
        )!;
        final chunk = pq
            .readMetadata(bytes)
            .rowGroup(0)
            .column(table.columnNames.indexOf(column));
        expect(chunk.encodings, contains(encoding));
        _expectSame(pq.readTable(bytes), table, '$encoding v$version');
      }
    }
  });

  test('ParquetWriter adds a row group per write and metadata', () {
    final schema = pa.Schema([pa.Field('a', pa.int64())]);
    final writer = pq.ParquetWriter(null, schema)
      ..writeTable(
        pa.Table.fromDartMap({
          'a': [1, 2, 3],
        }, schema: schema),
      )
      ..writeBatch(
        pa.Table.fromDartMap({
          'a': [4],
        }, schema: schema).toBatches().single,
      )
      ..addKeyValueMetadata({'k': 'v'});
    expect(
      () => writer.writeTable(
        pa.Table.fromDartMap({
          'b': ['x'],
        }),
      ),
      throwsArgumentError,
    );
    final bytes = writer.close()!;
    expect(writer.close(), isNull);
    expect(
      () => writer.writeTable(
        pa.Table.fromDartMap({
          'a': [1],
        }),
      ),
      throwsStateError,
    );
    final meta = pq.readMetadata(bytes);
    expect(meta.numRowGroups, 2);
    expect(meta.rowGroup(1).numRows, 1);
    expect(writer.metadata!.numRows, 4);
    expect(meta.metadata![utf8.encode('k')], utf8.encode('v'));
    expect(pq.readTable(bytes).column('a').toDartList(), [1, 2, 3, 4]);
  });

  test('a path and a File are written, and failures leave no file', () {
    final directory = Directory.systemTemp.createTempSync('pq_write');
    addTearDown(() => directory.deleteSync(recursive: true));
    final table = pa.Table.fromDartMap({
      'a': ['x', null],
    });
    final path = '${directory.path}/a.parquet';
    expect(pq.writeTable(table, path), isNull);
    pq.writeTable(table, File('${directory.path}/b.parquet'));
    for (final name in ['a', 'b']) {
      expect(
        pq.readTable('${directory.path}/$name.parquet').equals(table),
        isTrue,
      );
    }
    final lossy = pa.Table.fromDartMap({
      't': pa.array([1], type: pa.timestamp(pa.TimeUnit.nanosecond)),
    });
    final failed = '${directory.path}/c.parquet';
    expect(
      () => pq.writeTable(lossy, failed, coerceTimestamps: 'us'),
      throwsA(isA<pa.ArrowInvalid>()),
    );
    expect(File(failed).existsSync(), isFalse);
  });

  test('writeMetadata writes a schema without rows', () {
    final schema = pa.Schema(
      [pa.Field('a', pa.string())],
      metadata: {'m': '1'},
    );
    final bytes = pq.writeMetadata(schema, null)!;
    expect(pq.readSchema(bytes), schema);
    expect(pq.readMetadata(bytes).numRowGroups, 0);
  });

  test('filters skip row groups their statistics exclude', () {
    final table = pa.Table.fromDartMap({
      'i': [for (var i = 0; i < 40; i++) i],
      'p': [
        for (var i = 0; i < 40; i++) {'x': i, 'y': 'v$i'},
      ],
      't': pa.array([
        for (var i = 0; i < 40; i++) i * 1000,
      ], type: pa.timestamp(pa.TimeUnit.millisecond, tz: 'UTC')),
    });
    final bytes = pq.writeTable(
      table,
      null,
      rowGroupSize: 10,
      compression: 'none',
    )!;
    // Break every row group but the first: only skipping can read it.
    final meta = pq.readMetadata(bytes);
    final broken = Uint8List.fromList(bytes);
    for (var g = 1; g < meta.numRowGroups; g++) {
      for (var c = 0; c < meta.rowGroup(g).numColumns; c++) {
        final chunk = meta.rowGroup(g).column(c);
        final start = chunk.dictionaryPageOffset ?? chunk.dataPageOffset;
        broken.fillRange(start, start + chunk.totalCompressedSize, 0xff);
      }
    }
    for (final filters in <List<Object?>>[
      [('i', '<', 3)],
      [('p.x', '<=', 2)],
      [('p.y', '=', 'v1')],
      [('t', '<', DateTime.utc(1970, 1, 1, 0, 0, 3))],
      [
        ('i', 'in', [1, 100]),
      ],
    ]) {
      final rows = pq.readTable(broken, filters: filters, columns: ['i']);
      expect(rows.numRows, greaterThan(0), reason: '$filters');
      expect(
        rows.column('i').toDartList(),
        pq
            .readTable(bytes, filters: filters, columns: ['i'])
            .column('i')
            .toDartList(),
      );
    }
    expect(
      () => pq.readTable(broken, filters: [('i', '>', 3)]),
      throwsFormatException,
    );
  });

  test('checksums catch a damaged page', () {
    final table = pa.Table.fromDartMap({
      'a': [for (var i = 0; i < 100; i++) i],
    });
    final bytes = pq.writeTable(
      table,
      null,
      writePageChecksum: true,
      compression: 'none',
      useDictionary: false,
    )!;
    final chunk = pq.readMetadata(bytes).rowGroup(0).column(0);
    final broken = Uint8List.fromList(bytes);
    broken[chunk.dataPageOffset + chunk.totalCompressedSize - 1] ^= 1;
    expect(pq.readTable(broken).numRows, 100);
    expect(
      () => pq.readTable(broken, pageChecksumVerification: true),
      throwsFormatException,
    );
  });
}
