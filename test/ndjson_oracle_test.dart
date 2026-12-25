// Replays tool/conformance/oracle_ndjson.py: what PyArrow 26 reads from
// line-delimited JSON.
import 'dart:convert';
import 'dart:io';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/ndjson.dart' as json;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/ndjson_pyarrow.json';

Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final tmp = Directory.systemTemp.createTempSync('ndjson_oracle');
  tearDownAll(() => tmp.deleteSync(recursive: true));

  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    final expected = c['expected']! as Map<String, Object?>;
    test(id, () {
      pa.Table run() {
        final o = c['options']! as Map<String, Object?>;
        final schema = o['explicit_schema'] as String?;
        final readOptions = json.ReadOptions(
          blockSize: o['block_size'] as int? ?? 1 << 20,
        );
        final parseOptions = json.ParseOptions(
          explicitSchema: schema == null
              ? null
              : ipc.openStream(base64Decode(schema)).schema,
          newlinesInValues: o['newlines_in_values'] as bool? ?? false,
          unexpectedFieldBehavior:
              o['unexpected_field_behavior'] as String? ?? 'infer',
        );
        Object source = base64Decode(c['data']! as String);
        if (c['path'] case final String path) {
          source = (File(
            '${tmp.path}/$path',
          )..writeAsBytesSync(source as List<int>)).path;
        }
        if (c['how'] == 'read') {
          return json.readJson(
            source,
            readOptions: readOptions,
            parseOptions: parseOptions,
          );
        }
        final reader = json.openJson(
          source,
          readOptions: readOptions,
          parseOptions: parseOptions,
        );
        final batches = reader.toList();
        expect([for (final b in batches) b.numRows], expected['lengths']);
        return pa.Table.fromBatches(batches, schema: reader.schema);
      }

      if (expected['error'] case final String error) {
        expect(
          run,
          throwsA(predicate((e) => arrowErrorClass(e!) == error, 'is $error')),
        );
        return;
      }
      final want = ipc
          .openStream(base64Decode(expected['value']! as String))
          .readAll();
      final actual = run();
      expect(actual.schema.toArrowString(), want.schema.toArrowString());
      expect(actual.numRows, expected['rows']);
      actual.validate(full: true);
      for (var i = 0; i < want.numColumns; i++) {
        expect(
          _plain(actual.columns[i].toDartList()),
          _plain(want.columns[i].toDartList()),
          reason: want.schema.fields[i].name,
        );
      }
    });
  }
}
