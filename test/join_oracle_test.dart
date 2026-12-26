// Replays tool/conformance/oracle_join.py: PyArrow 26 results for
// Table.join and Table.join_asof.
import 'dart:convert';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';
import 'support/expression.dart';

const _fixture = 'test/conformance/fixtures/join_pyarrow.json';

/// Payload types PyArrow refuses (`ArrowInvalid`) and this package joins.
final _superset = RegExp(r'^nested\.');

/// Comparable form: exact values, with float signs of zero and NaN visible.
Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

/// The rows of [table] as strings; sorted unless [ordered], as PyArrow's
/// join order is unspecified.
List<String> _rows(pa.Table table, {required bool ordered}) {
  final columns = [for (final c in table.columns) _plain(c.toDartList())];
  final rows = [
    for (var i = 0; i < table.numRows; i++)
      '${[for (final c in columns) (c! as List)[i]]}',
  ];
  return ordered ? rows : (rows..sort());
}

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final tables = [
    for (final encoded in fixture['tables']! as List)
      ipc.openStream(base64Decode(encoded as String)).readAll(),
  ];
  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    test(id, () {
      final left = tables[c['left']! as int];
      final right = tables[c['right']! as int];
      final args = c['args']! as Map<String, Object?>;
      final asof = c['kind'] == 'asof';
      pa.Table run() => asof
          ? left.joinAsof(
              right,
              args['on']! as String,
              args['by']!,
              args['tolerance']! as int,
              rightOn: args['right_on'] as String?,
              rightBy: args['right_by'],
            )
          : left.join(
              right,
              args['keys']!,
              rightKeys: args['right_keys'],
              joinType: args['join_type'] as String? ?? 'left outer',
              leftSuffix: args['left_suffix'] as String?,
              rightSuffix: args['right_suffix'] as String?,
              coalesceKeys: args['coalesce_keys'] as bool? ?? true,
              filterExpression: args['filter_expression'] == null
                  ? null
                  : expression(args['filter_expression']),
            );
      final expected = c['expected']! as Map<String, Object?>;
      if (_superset.hasMatch(id)) {
        expect(expected['error'], 'ArrowInvalid');
        final result = run();
        expect(result.schema.names.last, anyOf('p', 'q'));
        return;
      }
      if (expected['error'] case final String error) {
        try {
          final result = run();
          fail('Expected $error, got ${result.schema}');
        } on TestFailure {
          rethrow;
        } on Object catch (e) {
          expect(arrowErrorClass(e), error, reason: '$e');
        }
        return;
      }
      final want = tables[expected['value']! as int];
      final got = run();
      expect(got.schema.names, want.schema.names);
      expect('${got.schema.types}', '${want.schema.types}');
      expect(_rows(got, ordered: asof), _rows(want, ordered: asof));
    });
  }
}
