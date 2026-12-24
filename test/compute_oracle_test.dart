// Replays tool/conformance/oracle_compute.py: PyArrow 26 results for
// pyarrow.compute and Table.group_by.
import 'dart:convert';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/compute_pyarrow.json';

/// Cases where this package deliberately differs from PyArrow 26.
final _deviations = <RegExp, String>{
  RegExp(r'^subtract(_checked)?\.time(64)?\.dur$'):
      'PyArrow range-checks the arbitrary bytes under null slots',
};

/// PyArrow numbers groups in the order its hash table resolves them, which is
/// not always the order of first occurrence kept here: compared unordered.
const _reordered = {'f.distinct', 'f.distinct.all', 'keys.f'};

/// The rows of [table], with the items of each row and the rows sorted.
List<String> _unordered(pa.Table table) => [
  for (final row in table.toDartList())
    '${[
      for (final value in row.values) value is List ? ([for (final v in value) '$v']..sort()) : value,
    ]}',
]..sort();

/// Computed with a different summation order than Arrow's.
final _approximate = RegExp('variance|stddev');

pa.Table _table(String stream) =>
    ipc.openStream(base64Decode(stream)).readAll();

Object _decode(Object? encoded) {
  final [kind as String, stream as String] = encoded! as List<Object?>;
  final table = _table(stream);
  if (kind == 'table') return table;
  final column = table.column(0);
  return switch (kind) {
    'chunked' => column,
    'array' => column.combineChunks(),
    _ => column.combineChunks()[0],
  };
}

pc.FunctionOptions? _options(String? kind, Map<String, Object?> options) {
  bool skipNulls() => options['skip_nulls'] as bool? ?? true;
  return switch (kind) {
    'count' => pc.CountOptions(mode: options['mode'] as String),
    'scalar' => pc.ScalarAggregateOptions(
      skipNulls: skipNulls(),
      minCount: options['min_count'] as int? ?? 1,
    ),
    'variance' => pc.VarianceOptions(
      ddof: options['ddof'] as int? ?? 0,
      skipNulls: skipNulls(),
      minCount: options['min_count'] as int? ?? 0,
    ),
    'null' => pc.NullOptions(nanIsNull: options['nan_is_null'] as bool),
    _ => null,
  };
}

String? _optionKind(String function, Map<String, Object?> options) =>
    options.isEmpty
    ? null
    : switch (function) {
        'count' || 'count_distinct' => 'count',
        'variance' || 'stddev' => 'variance',
        'is_null' => 'null',
        _ => 'scalar',
      };

/// Comparable form: exact values, with float signs of zero and NaN visible.
Object? _plain(Object? value) => switch (value) {
  final pa.ChunkedArray v => _plain(v.combineChunks()),
  final pa.Array v => [for (final s in v.scalars) _plain(s)],
  final pa.Scalar v => _plain(v.asDart()),
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

Matcher _matches(Object? expected, {required bool approximate}) {
  if (!approximate) return equals(expected);
  Object? soften(Object? value) => switch (value) {
    final double v => closeTo(v, v.abs() * 1e-12),
    final List<Object?> v => [for (final item in v) soften(item)],
    _ => value,
  };
  return switch (soften(expected)) {
    final Matcher m => m,
    final Object? v => equals(v),
  };
}

pa.DataType _typeOf(Object value) => switch (value) {
  pa.Array(:final type) ||
  pa.ChunkedArray(:final type) ||
  pa.Scalar(:final type) => type,
  _ => throw StateError('No type for ${value.runtimeType}'),
};

void _expectError(Object? expected, Object? Function() body) {
  try {
    final result = body();
    fail('Expected $expected, got ${_plain(result)}');
  } on TestFailure {
    rethrow;
  } on Object catch (error) {
    expect(arrowErrorClass(error), expected, reason: '$error');
  }
}

/// PyArrow's registry has `and` and `or`; its module functions `and_`, `or_`.
String _registered(String function) => function.endsWith('_')
    ? function.substring(0, function.length - 1)
    : function;

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;

  group('result types', () {
    final tables = fixture['types']! as Map<String, Object?>;
    final types = _table(tables['schema']! as String).schema.types;
    final results = (tables['results']! as List).cast<String>();
    String attempt(Object Function() body) {
      try {
        return '${_typeOf(body())}';
      } on Object catch (error) {
        return arrowErrorClass(error);
      }
    }

    void row(
      String label,
      Object? expected,
      Object Function(pa.Array) evaluate,
    ) {
      final indices = (expected! as List).cast<int>();
      expect(
        {
          for (var i = 0; i < types.length; i++)
            if (results[indices[i]] != 'crash')
              '$i $label ${types[i]}': attempt(
                () => evaluate(pa.nulls(1, type: types[i])),
              ),
        },
        {
          for (var i = 0; i < types.length; i++)
            if (results[indices[i]] != 'crash')
              '$i $label ${types[i]}': results[indices[i]],
        },
      );
    }

    final binary = tables['binary']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: rows) in binary.entries) {
      for (var i = 0; i < types.length; i++) {
        test('$function(${types[i]}, *) #$i', () {
          final left = pa.nulls(1, type: types[i]);
          row(
            '$function(${types[i]}, *)',
            (rows! as List)[i],
            (right) => pc.callFunction(function, [left, right]),
          );
        });
      }
    }
    final unary = tables['unary']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: expected) in unary.entries) {
      test(function, () {
        row(function, expected, (x) => pc.callFunction(function, [x]));
      });
    }
    final grouped = tables['grouped']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: expected) in grouped.entries) {
      test('grouped $function', () {
        row(
          function,
          expected,
          (x) => pa
              .table({
                'k': [1],
                'v': x,
              })
              .groupBy('k')
              .aggregate([('v', function)])
              .column(1),
        );
      });
    }
  });

  group('values', () {
    for (final raw in fixture['cases']! as List) {
      final c = raw as Map<String, Object?>;
      final id = c['id']! as String;
      final skip = _deviations.entries
          .where((e) => e.key.hasMatch(id))
          .firstOrNull
          ?.value;
      test(id, skip: skip, () {
        final function = c['fn']! as String;
        final options = c['options']! as Map<String, Object?>;
        Object run() => pc.callFunction(_registered(function), [
          for (final arg in c['args']! as List) _decode(arg),
        ], _options(_optionKind(function, options), options));
        final expected = c['expected']! as Map<String, Object?>;
        if (expected['error'] case final Object error) {
          _expectError(error, run);
          return;
        }
        final result = run();
        final want = _decode(expected['value']);
        expect('${_typeOf(result)}', '${_typeOf(want)}');
        expect(
          _plain(result),
          _matches(_plain(want), approximate: _approximate.hasMatch(function)),
        );
        if (result is pa.Array) result.validate(full: true);
        if (expected['chunks'] case final List<Object?> chunks) {
          expect([
            for (final chunk in (result as pa.ChunkedArray).chunks)
              chunk.length,
          ], chunks);
        }
      });
    }
  });

  group('group by', () {
    for (final raw in fixture['groups']! as List) {
      final c = raw as Map<String, Object?>;
      test(c['id']! as String, () {
        final keys = c['keys'];
        pa.Table run() => (_decode(c['table']) as pa.Table)
            .groupBy(keys is List ? keys.cast<String>() : keys!)
            .aggregate([
              for (final raw in c['aggregations']! as List)
                switch (raw) {
                  [
                    final Object column,
                    final String function,
                    final String? kind,
                    final Map<String, Object?> options,
                  ] =>
                    (column, function, _options(kind, options)),
                  _ => throw StateError('Unexpected aggregation $raw'),
                },
            ]);
        final expected = c['expected']! as Map<String, Object?>;
        if (expected['error'] case final Object error) {
          _expectError(error, run);
          return;
        }
        final result = run();
        final want = _decode(expected['value']) as pa.Table;
        expect('${result.schema}', '${want.schema}');
        expect(result.numRows, want.numRows);
        if (_reordered.contains(c['id'])) {
          expect(_unordered(result), _unordered(want));
          return;
        }
        for (var i = 0; i < want.numColumns; i++) {
          final name = want.columnNames[i];
          expect(
            _plain(result.column(i)),
            _matches(
              _plain(want.column(i)),
              approximate: _approximate.hasMatch(name),
            ),
            reason: name,
          );
          expect(result.column(i).numChunks, want.column(i).numChunks);
        }
      });
    }
  });
}
