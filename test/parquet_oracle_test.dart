// Replays tool/conformance/oracle_parquet.py: what PyArrow 26 reads from
// Parquet files of PyArrow and other writers.
import 'dart:convert';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/parquet.dart' as pq;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/parquet_pyarrow.json';

/// Cases this package deliberately rejects with another error: what PyArrow
/// reads or calls corrupt, but is only unsupported here.
final _errors = <RegExp, String>{
  RegExp('brotli|encrypted footer|foreign (alp|bad_ARROW-RS-GH-11261|flba12)'):
      'ArrowNotImplementedError',
  RegExp('foreign bad_ARROW-GH-41317'): 'FormatException',
};

/// Apache's description of these files asks for the three rows PyArrow skips.
final _emptyPages = RegExp('foreign empty_data_pages');

Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  (final Object? key, final Object? item) => [_plain(key), _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

List<Object?> _rows(pa.ChunkedArray column) =>
    _plain(column.toDartList())! as List<Object?>;

List<Object?>? _filters(Object? json) => switch (json) {
  null => null,
  [[String(), ...], ...] || [] => [
    for (final [column, op, value] in (json as List).cast<List<Object?>>())
      (column! as String, op! as String, value),
  ],
  _ => [for (final group in json as List) _filters(group)],
};

void _expectTable(pa.Table actual, pa.Table expected) {
  expect(actual.schema.toArrowString(), expected.schema.toArrowString());
  expect(actual.numRows, expected.numRows);
  actual.validate(full: true);
  for (var i = 0; i < expected.numColumns; i++) {
    expect(
      _rows(actual.columns[i]),
      _rows(expected.columns[i]),
      reason: expected.schema.fields[i].name,
    );
  }
}

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final files = [
    for (final file in fixture['files']! as List) base64Decode(file as String),
  ];

  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    test(id, () {
      final source = switch (c['file']) {
        final int index => files[index],
        final Object? path => path! as String,
      };
      final arguments = c['arguments']! as Map<String, Object?>;
      List<T>? list<T>(String name) => (arguments[name] as List?)?.cast<T>();
      final columns = list<String>('columns');
      final expected = c['expected']! as Map<String, Object?>;

      pa.Table read() {
        switch (c['how']) {
          case 'table':
            return pq.readTable(
              source,
              columns: columns,
              filters: _filters(arguments['filters']),
            );
          case 'groups':
            return pq.ParquetFile(source)
                .readRowGroups(list<int>('rowGroups')!, columns: columns);
          case 'batches':
            final file = pq.ParquetFile(source);
            final batches = file
                .iterBatches(
                  batchSize: arguments['batchSize']! as int,
                  rowGroups: list('rowGroups'),
                  columns: columns,
                )
                .toList();
            expect([for (final b in batches) b.numRows], expected['lengths']);
            return pa.Table.fromBatches(batches);
          default:
            final file = pq.ParquetFile(
              source,
              readDictionary: list('readDictionary') ?? const [],
            );
            addTearDown(file.close);
            return file.read(columns: columns);
        }
      }

      final error =
          _errors.entries.where((e) => e.key.hasMatch(id)).firstOrNull?.value ??
          expected['error'];
      if (error != null) {
        expect(
          read,
          throwsA(predicate((e) => arrowErrorClass(e!) == error, 'is $error')),
        );
        return;
      }
      if (_emptyPages.hasMatch(id)) {
        expect(read().column(0).toDartList(), [1, 2, 3]);
        return;
      }
      final stream = base64Decode(expected['value']! as String);
      final want = ipc.openStream(stream).readAll();
      final actual = read();
      if (want.numColumns == 0) {
        expect(actual.numColumns, 0);
        expect(actual.numRows, expected['rows']);
      } else {
        _expectTable(actual, want);
      }
    });
  }

  test('metadata', () {
    for (final raw in fixture['metadata']! as List) {
      final want = raw as Map<String, Object?>;
      final file = pq.readMetadata(files[want['file']! as int]);
      final groups = [
        for (var g = 0; g < file.numRowGroups; g++) file.rowGroup(g),
      ];
      expect({
        'file': want['file'],
        'createdBy': file.createdBy,
        'numRows': file.numRows,
        'numRowGroups': file.numRowGroups,
        'numColumns': file.numColumns,
        'formatVersion': file.formatVersion,
        'serializedSize': file.serializedSize,
        'rowGroups': [
          for (final group in groups)
            {
              'numRows': group.numRows,
              'totalByteSize': group.totalByteSize,
              'columns': [
                for (var i = 0; i < group.numColumns; i++)
                  {
                    'pathInSchema': group.column(i).pathInSchema,
                    'physicalType': group.column(i).physicalType,
                    'numValues': group.column(i).numValues,
                    'compression': group.column(i).compression,
                    'encodings': group.column(i).encodings.toSet().toList()
                      ..sort(),
                    'totalCompressedSize': group.column(i).totalCompressedSize,
                    'totalUncompressedSize': group
                        .column(i)
                        .totalUncompressedSize,
                    'dataPageOffset': group.column(i).dataPageOffset,
                    'dictionaryPageOffset': group
                        .column(i)
                        .dictionaryPageOffset,
                  },
              ],
            },
        ],
      }, want);
    }
  });
}
