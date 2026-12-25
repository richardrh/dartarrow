// Replays tool/conformance/oracle_orc.py: what PyArrow 26 reads from ORC
// files of PyArrow and other writers, the file properties it reports and
// the writer options and types it rejects.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/orc.dart' as orc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/orc_pyarrow.json';

/// Cases where this package deliberately differs from PyArrow.
final _errors = <RegExp, String?>{
  // PyArrow raises OSError, the class of corrupt files, for a name that is
  // not in the file; it is an argument error here.
  RegExp(r"^columns \[.*'(zz|s\.zz|a\.b)'.*\]"): 'ArgumentError',
  // ZLIB data marked as LZO: PyArrow finds it corrupt, LZO is unsupported
  // here.
  RegExp('^compression lzo'): 'ArrowNotImplementedError',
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

Matcher _throwsClass(Object error) =>
    throwsA(predicate((e) => arrowErrorClass(e!) == error, 'is $error'));

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final files = [
    for (final file in fixture['files']! as List) base64Decode(file as String),
  ];
  Object sourceOf(Object? file) => switch (file) {
    final int index => files[index],
    final Object? path => path! as String,
  };

  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    test(id, () {
      final source = sourceOf(c['file']);
      final arguments = c['arguments']! as Map<String, Object?>;
      final columns = (arguments['columns'] as List?)?.cast<Object>();
      final expected = c['expected']! as Map<String, Object?>;

      pa.Table read() {
        switch (c['how']) {
          case 'table':
            return orc.readTable(source, columns: columns);
          case 'stripe':
            final file = orc.ORCFile(source);
            addTearDown(file.close);
            return pa.Table.fromBatches([
              file.readStripe(arguments['stripe']! as int, columns: columns),
            ]);
          default:
            final file = orc.ORCFile(source);
            addTearDown(file.close);
            return file.read(columns: columns);
        }
      }

      final override = _errors.entries.where((e) => e.key.hasMatch(id));
      final error = override.isEmpty ? expected['error'] : override.first.value;
      if (error != null) {
        expect(read, _throwsClass(error));
        return;
      }
      final want = ipc
          .openStream(base64Decode(expected['value']! as String))
          .readAll();
      var actual = read();
      expect(actual.numRows, expected['rows']);
      if (expected['chunks'] case final List<Object?> chunks?) {
        expect([
          if (actual.numColumns > 0)
            for (final chunk in actual.columns[0].chunks) chunk.length,
        ], chunks);
      }
      actual.validate(full: true);
      if (expected['sample'] case final List<Object?> rows?) {
        actual = actual.take(rows.cast<int>());
      }
      expect(actual.schema.toString(), want.schema.toString());
      for (var i = 0; i < want.numColumns; i++) {
        expect(
          _plain(actual.columns[i].toDartList()),
          _plain(want.columns[i].toDartList()),
          reason: want.schema.fields[i].name,
        );
      }
    });
  }

  test('properties', () {
    final lzo = [
      for (final c in fixture['cases']! as List)
        if ((c as Map)['id'] == 'compression lzo') c['file'],
    ].single;
    for (final raw in fixture['properties']! as List) {
      final p = raw as Map<String, Object?>;
      final want = p['expected']! as Map<String, Object?>;
      final source = sourceOf(p['file']);
      if (want['error'] case final String error) {
        expect(
          () => orc.ORCFile(source),
          _throwsClass(p['file'] == lzo ? 'ArrowNotImplementedError' : error),
        );
        continue;
      }
      final file = orc.ORCFile(source);
      Object? get(Object? Function() property) {
        try {
          return property();
        } on Object catch (e) {
          return {'error': arrowErrorClass(e)};
        }
      }

      if (want['schema'] case final String schema) {
        want['schema'] = ipc.openStream(base64Decode(schema)).schema.toString();
      }
      expect(
        {
          'nrows': get(() => file.nrows),
          'nstripes': get(() => file.nstripes),
          'nstripe_statistics': get(() => file.nstripeStatistics),
          'file_version': get(() => file.fileVersion),
          'software_version': get(() => file.softwareVersion),
          'compression': get(() => file.compression),
          'compression_size': get(() => file.compressionSize),
          'writer': get(() => file.writer),
          'writer_version': get(() => file.writerVersion),
          'row_index_stride': get(() => file.rowIndexStride),
          'stripe_statistics_length': get(() => file.stripeStatisticsLength),
          'content_length': get(() => file.contentLength),
          'file_length': get(() => file.fileLength),
          'file_postscript_length': get(() => file.filePostscriptLength),
          'file_footer_length': get(() => file.fileFooterLength),
          'metadata': get(
            () => {
              for (final MapEntry(:key, :value) in file.metadata.entries)
                utf8.decode(key): latin1.decode(value),
            },
          ),
          'schema': get(() => file.schema.toString()),
        },
        want,
        reason: '${p['file']}',
      );
      file.close();
    }
  });

  test('writes', () {
    final simple = pa.Table.fromDartMap({
      'a': [1, null],
      's': [
        {'x': 1},
        null,
      ],
    });
    for (final raw in fixture['writes']! as List) {
      final w = raw as Map<String, Object?>;
      final error = w['error'] as String?;
      void write() {
        if (w['schema'] case final String schema) {
          final table = ipc.openStream(base64Decode(schema)).readAll();
          orc.writeTable(table, BytesBuilder());
          return;
        }
        final o = w['options']! as Map<String, Object?>;
        double? real(String name) => (o[name] as num?)?.toDouble();
        orc.writeTable(
          simple,
          BytesBuilder(),
          fileVersion: o['file_version'] as String? ?? '0.12',
          batchSize: o['batch_size'] as int? ?? 1024,
          stripeSize: o['stripe_size'] as int? ?? 67108864,
          compression: o['compression'] as String? ?? 'uncompressed',
          compressionBlockSize: o['compression_block_size'] as int? ?? 65536,
          compressionStrategy: o['compression_strategy'] as String? ?? 'speed',
          rowIndexStride: o['row_index_stride'] as int? ?? 10000,
          paddingTolerance: real('padding_tolerance') ?? 0,
          dictionaryKeySizeThreshold:
              real('dictionary_key_size_threshold') ?? 0,
          bloomFilterColumns: (o['bloom_filter_columns'] as List?)
              ?.cast<Object>(),
          bloomFilterFpp: real('bloom_filter_fpp') ?? 0.05,
        );
      }

      if (error == null) {
        expect(write, returnsNormally, reason: '$w');
      } else {
        expect(write, _throwsClass(error), reason: '$w');
      }
    }
  });

  test('foreign files read by path and as bytes agree', () {
    const path = 'test/conformance/fixtures/orc_testing/TestOrcFile.test1.orc';
    final fromPath = orc.readTable(path);
    final fromBytes = orc.readTable(File(path).readAsBytesSync());
    expect(fromPath.equals(fromBytes), isTrue);
  });
}
