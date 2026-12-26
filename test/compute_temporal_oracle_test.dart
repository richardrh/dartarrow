// Replays tool/conformance/oracle_compute_temporal.py: PyArrow 26 results
// for the temporal functions of pyarrow.compute.
import 'dart:convert';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/compute_temporal_pyarrow.json';

/// Cases where this package deliberately differs from PyArrow 26.
final _deviations = <RegExp, String>{};

pa.Table _table(String stream) =>
    ipc.openStream(base64Decode(stream)).readAll();

Object _decode(Object? encoded) {
  final [kind as String, stream as String] = encoded! as List<Object?>;
  final column = _table(stream).column(0);
  return switch (kind) {
    'chunked' => column,
    'array' => column.combineChunks(),
    _ => column.combineChunks()[0],
  };
}

pc.FunctionOptions? _options(String function, Map<String, Object?> o) {
  if (o.isEmpty) return null;
  T get<T>(String key, T fallback) => o[key] as T? ?? fallback;
  return switch (function) {
    'week' => pc.WeekOptions(
      weekStartsMonday: get('week_starts_monday', true),
      countFromZero: get('count_from_zero', false),
      firstWeekIsFullyInYear: get('first_week_is_fully_in_year', false),
    ),
    'day_of_week' || 'weeks_between' => pc.DayOfWeekOptions(
      countFromZero: get('count_from_zero', true),
      weekStart: get('week_start', 1),
    ),
    'assume_timezone' => pc.AssumeTimezoneOptions(
      o['timezone']! as String,
      ambiguous: get('ambiguous', 'raise'),
      nonexistent: get('nonexistent', 'raise'),
    ),
    'strftime' => pc.StrftimeOptions(
      format: get('format', '%Y-%m-%dT%H:%M:%S'),
      locale: get('locale', 'C'),
    ),
    'strptime' => pc.StrptimeOptions(
      o['format']! as String,
      o['unit']! as String,
      errorIsNull: get('error_is_null', false),
    ),
    _ => pc.RoundTemporalOptions(
      multiple: get('multiple', 1),
      unit: get('unit', 'day'),
      weekStartsMonday: get('week_starts_monday', true),
      ceilIsStrictlyGreater: get('ceil_is_strictly_greater', false),
      calendarBasedOrigin: get('calendar_based_origin', false),
    ),
  };
}

/// Comparable form: exact values, with NaN and the sign of zero visible.
Object? _plain(Object? value) => switch (value) {
  final pa.ChunkedArray v => _plain(v.combineChunks()),
  final pa.Array v => [for (final s in v.scalars) _plain(s)],
  final pa.Scalar v => _plain(v.asDart()),
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final pa.IntervalValue v => '$v',
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  null => null,
  _ => '$value',
};

/// The PyArrow values of an interval function, received as int32/int64.
Object? _interval(String as, Object? value) => switch (value) {
  null => null,
  final int v when as == 'int32' => '${pa.IntervalValue.yearMonth(v)}',
  final int v => '${pa.IntervalValue.dayTime(v.toSigned(32), v >> 32)}',
  _ => throw StateError('Unexpected $value'),
};

pa.DataType _typeOf(Object value) => switch (value) {
  pa.Array(:final type) ||
  pa.ChunkedArray(:final type) ||
  pa.Scalar(:final type) => type,
  _ => throw StateError('No type for ${value.runtimeType}'),
};

String _attempt(Object Function() body) {
  try {
    final result = body();
    return switch (_typeOf(result)) {
      pa.IntervalType(unit: pa.IntervalUnit.yearMonth) => 'month_interval',
      pa.IntervalType(unit: pa.IntervalUnit.dayTime) => 'day_time_interval',
      final type => '$type',
    };
  } on Object catch (error) {
    return arrowErrorClass(error);
  }
}

Object _unary(String function, Object x) => switch (function) {
  'strptime' => pc.strptime(x, format: '%Y', unit: 's'),
  'assume_timezone' => pc.assumeTimezone(x, 'UTC'),
  _ => pc.callFunction(function, [x]),
};

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final arrays = fixture['arrays']! as List;

  group('result types', () {
    final tables = fixture['types']! as Map<String, Object?>;
    final types = _table(tables['schema']! as String).schema.types;
    final results = (tables['results']! as List).cast<String>();
    Map<String, String> row(
      List<Object?> expected,
      String Function(pa.DataType) attempt,
    ) => {
      for (var i = 0; i < types.length; i++)
        '$i ${types[i]}': attempt(types[i]),
    };
    Map<String, String> want(List<Object?> expected) => {
      for (var i = 0; i < types.length; i++)
        '$i ${types[i]}': results[expected[i]! as int],
    };
    final unary = tables['unary']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: expected) in unary.entries) {
      test(function, () {
        final indices = expected! as List<Object?>;
        expect(
          row(
            indices,
            (t) => _attempt(() => _unary(function, pa.nulls(1, type: t))),
          ),
          want(indices),
        );
      });
    }
    final binary = tables['binary']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: rows) in binary.entries) {
      for (var i = 0; i < types.length; i++) {
        test('$function(${types[i]}, *)', () {
          final indices = (rows! as List)[i] as List<Object?>;
          final left = pa.nulls(1, type: types[i]);
          expect(
            row(
              indices,
              (t) => _attempt(
                () => pc.callFunction(function, [left, pa.nulls(1, type: t)]),
              ),
            ),
            want(indices),
          );
        });
      }
    }
  });

  test('every function is registered', () {
    final names = pc.listFunctions().toSet();
    final tables = fixture['types']! as Map<String, Object?>;
    for (final key in ['unary', 'binary']) {
      for (final name in (tables[key]! as Map).keys) {
        expect(names, contains(name));
      }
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
        Object run() => pc.callFunction(function, [
          for (final arg in c['args']! as List) _decode(arrays[arg as int]),
        ], _options(function, options));
        final expected = c['expected']! as Map<String, Object?>;
        if (expected['error'] case final Object error) {
          try {
            final result = run();
            fail('Expected $error, got ${_plain(result)}');
          } on TestFailure {
            rethrow;
          } on Object catch (e) {
            expect(arrowErrorClass(e), error, reason: '$e');
          }
          return;
        }
        final result = run();
        final want = _decode(arrays[expected['value']! as int]);
        if (c['as'] case final String time when time.startsWith('time')) {
          expect('${_typeOf(result)}', time);
          final counters = _typeOf(want);
          expect(_plain((result as pa.Array).view(counters)), _plain(want));
        } else if (c['as'] case final String reinterpreted) {
          final values = (want as pa.Array).toDartList();
          expect(_plain(result), [
            for (final v in values) _interval(reinterpreted, v),
          ]);
        } else {
          expect('${_typeOf(result)}', '${_typeOf(want)}');
          expect(_plain(result), _plain(want));
        }
        // Rounded times may leave the day, as in PyArrow: not valid data.
        final time =
            c['as'] is String && (c['as']! as String).startsWith('time');
        if (result is pa.Array && !time) result.validate(full: true);
        if (expected['chunks'] case final List<Object?> chunks) {
          expect([
            for (final chunk in (result as pa.ChunkedArray).chunks)
              chunk.length,
          ], chunks);
        }
      });
    }
  });
}
