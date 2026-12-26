// Replays tool/conformance/oracle_parquet_statistics.py: the statistics
// PyArrow 26 reads from Parquet files, row groups skipped by them in
// read_table(filters=...), and page checksum verification.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/parquet.dart' as pq;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/parquet_statistics_pyarrow.json';

/// A raw bound as the fixture writes PyArrow's `min_raw`.
Object? _raw(Uint8List? bytes, String physical) {
  if (bytes == null) return null;
  final data = ByteData.sublistView(bytes);
  Object? float(double v) => v.isNaN || v.isInfinite
      ? {'float': v.isNaN ? 'nan' : (v > 0 ? 'inf' : '-inf')}
      : v;
  return switch (physical) {
    'BOOLEAN' => bytes.single != 0,
    'INT32' => data.getInt32(0, Endian.little),
    'INT64' => data.getInt64(0, Endian.little),
    'FLOAT' => float(data.getFloat32(0, Endian.little)),
    'DOUBLE' => float(data.getFloat64(0, Endian.little)),
    _ => {
      'hex': [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')]
          .join(),
    },
  };
}

Object? _native(Object? value) => switch (value) {
  final BigInt v => {'int': '$v'},
  final double v when v.isNaN || v.isInfinite => {
    'float': v.isNaN ? 'nan' : (v > 0 ? 'inf' : '-inf'),
  },
  _ => value,
};

List<Object?> _rows(pa.ChunkedArray column) => [
  for (final v in column.toDartList()) v is double && v.isNaN ? 'nan' : v,
];

List<Object?>? _filters(Object? json) => switch (json) {
  null => null,
  [[String(), ...], ...] || [] => [
    for (final [column, op, value] in (json as List).cast<List<Object?>>())
      (column! as String, op! as String, value),
  ],
  _ => [for (final group in json as List) _filters(group)],
};

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final files = [
    for (final file in fixture['files']! as List) base64Decode(file as String),
  ];

  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    final source = switch (c['file']) {
      final int index => files[index],
      final Object? path => path! as String,
    };
    final expected = c['expected']! as Map<String, Object?>;
    final error = expected['error'];
    test(id, () {
      if (c['kind'] == 'statistics') {
        List<Object?> actual() {
          final meta = pq.readMetadata(source);
          return [
            for (var g = 0; g < meta.numRowGroups; g++) ...[
              for (var i = 0; i < meta.rowGroup(g).numColumns; i++)
                () {
                  final column = meta.rowGroup(g).column(i);
                  final s = column.statistics;
                  return {
                    'group': g,
                    'column': i,
                    'isStatsSet': column.isStatsSet,
                    'hasDictionaryPage': column.hasDictionaryPage,
                    'hasColumnIndex': column.hasColumnIndex,
                    'hasOffsetIndex': column.hasOffsetIndex,
                    'bloomFilterOffset': column.bloomFilterOffset,
                    'bloomFilterLength': column.bloomFilterLength,
                    if (s != null)
                      'statistics': {
                        'hasMinMax': s.hasMinMax,
                        'nullCount': s.nullCount,
                        'distinctCount': s.distinctCount,
                        'numValues': s.numValues,
                        'physicalType': s.physicalType,
                        'logicalType': s.logicalType,
                        'convertedType': s.convertedType,
                        'minRaw': s.hasMinMax
                            ? _raw(s.minRaw, s.physicalType)
                            : null,
                        'maxRaw': s.hasMinMax
                            ? _raw(s.maxRaw, s.physicalType)
                            : null,
                        'min': null,
                        'max': null,
                      },
                  };
                }(),
              if (meta.rowGroup(g).sortingColumns.isNotEmpty)
                {
                  'group': g,
                  'sorting': [
                    for (final s in meta.rowGroup(g).sortingColumns)
                      [s.columnIndex, s.descending, s.nullsFirst],
                  ],
                },
            ],
          ];
        }

        if (error != null) {
          expect(
            actual,
            throwsA(predicate((e) => arrowErrorClass(e!) == error, '$error')),
          );
          return;
        }
        final want = expected['columns']! as List;
        final got = actual();
        expect(got.length, want.length);
        final meta = pq.readMetadata(source);
        for (var k = 0; k < want.length; k++) {
          final w = Map.of(want[k] as Map<String, Object?>);
          final stats = w['statistics'] as Map<String, Object?>?;
          if (stats != null) {
            // Decoded bounds: compared where PyArrow gives a JSON value.
            final s = meta
                .rowGroup(w['group']! as int)
                .column(w['column']! as int)
                .statistics!;
            for (final key in ['min', 'max']) {
              if (stats[key] != null) {
                expect(
                  _native(key == 'min' ? s.min : s.max),
                  stats[key],
                  reason: '$key of $w',
                );
              }
            }
            w['statistics'] = {...stats, 'min': null, 'max': null};
          }
          expect(got[k], w);
        }
        return;
      }
      final arguments = c['arguments']! as Map<String, Object?>;
      pa.Table read() => c['kind'] == 'filter'
          ? pq.readTable(
              source,
              filters: _filters(arguments['filters']),
              columns: (arguments['columns'] as List?)?.cast<String>(),
            )
          : pq.readTable(
              source,
              pageChecksumVerification: arguments['verify']! as bool,
            );
      if (error != null) {
        expect(
          read,
          throwsA(predicate((e) => arrowErrorClass(e!) == error, '$error')),
        );
        return;
      }
      final want = ipc
          .openStream(base64Decode(expected['value']! as String))
          .readAll();
      final actual = read();
      actual.validate(full: true);
      expect(actual.numRows, expected['rows']);
      expect(actual.schema.toArrowString(), want.schema.toArrowString());
      for (var i = 0; i < want.numColumns; i++) {
        expect(_rows(actual.columns[i]), _rows(want.columns[i]));
      }
    });
  }
}
