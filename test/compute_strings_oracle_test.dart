// Replays tool/conformance/oracle_compute_strings.py: PyArrow 26 results for
// the string and binary functions of pyarrow.compute.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/compute_strings_pyarrow.json';

/// Cases where this package deliberately differs from PyArrow 26.
final _deviations = <RegExp, String>{
  RegExp(r'^binary_join_element_wise\.\w+\.skip'):
      'PyArrow drops the row whose values are all skipped nulls',
  RegExp(r'^binary_slice\.(0\.None\.2|-1\.None\.-2)$'):
      'PyArrow writes zero bytes for a stepped slice without stop',
};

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

/// The options of [function] from PyArrow's keyword arguments.
pc.FunctionOptions? _options(String function, Map<String, Object?> o) {
  if (o.isEmpty) return null;
  String text(String key) => o[key]! as String;
  int? integer(String key) => o[key] as int?;
  if (function.endsWith('pad') || function.endsWith('center')) {
    return pc.PadOptions(
      integer('width')!,
      padding: o['padding'] as String? ?? ' ',
      leanLeftOnOddPadding: o['lean_left_on_odd_padding'] as bool? ?? true,
    );
  }
  if (function.endsWith('trim')) return pc.TrimOptions(text('characters'));
  if (function.endsWith('split_whitespace')) {
    return pc.SplitOptions(
      maxSplits: integer('max_splits'),
      reverse: o['reverse'] as bool? ?? false,
    );
  }
  return switch (function) {
    'utf8_slice_codeunits' || 'binary_slice' => pc.SliceOptions(
      integer('start')!,
      stop: integer('stop'),
      step: integer('step') ?? 1,
    ),
    'utf8_replace_slice' || 'binary_replace_slice' => pc.ReplaceSliceOptions(
      integer('start')!,
      integer('stop')!,
      text('replacement'),
    ),
    'utf8_normalize' => pc.Utf8NormalizeOptions(text('form')),
    'utf8_zero_fill' => pc.ZeroFillOptions(
      integer('width')!,
      padding: o['padding'] as String? ?? '0',
    ),
    'extract_regex' => pc.ExtractRegexOptions(text('pattern')),
    'extract_regex_span' => pc.ExtractRegexSpanOptions(text('pattern')),
    'replace_substring' ||
    'replace_substring_regex' => pc.ReplaceSubstringOptions(
      text('pattern'),
      text('replacement'),
      maxReplacements: integer('max_replacements'),
    ),
    'split_pattern' || 'split_pattern_regex' => pc.SplitPatternOptions(
      text('pattern'),
      maxSplits: integer('max_splits'),
      reverse: o['reverse'] as bool? ?? false,
    ),
    'binary_join_element_wise' => pc.JoinOptions(
      nullHandling: o['null_handling'] as String? ?? 'emit_null',
      nullReplacement: o['null_replacement'] as String? ?? '',
    ),
    _ => pc.MatchSubstringOptions(
      text('pattern'),
      ignoreCase: o['ignore_case'] as bool? ?? false,
    ),
  };
}

/// Comparable form, as the oracle's JSON: bytes become `{'hex': ...}`.
Object? _plain(Object? value) => switch (value) {
  final pa.ChunkedArray v => _plain(v.combineChunks()),
  final pa.Array v => [for (final s in v.scalars) _plain(s)],
  final pa.Scalar v => _plain(v.asDart()),
  final Uint8List v => {
    'hex': [for (final b in v) b.toRadixString(16).padLeft(2, '0')].join(),
  },
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

pa.DataType _typeOf(Object value) => switch (value) {
  pa.Array(:final type) ||
  pa.ChunkedArray(:final type) ||
  pa.Scalar(:final type) => type,
  _ => throw StateError('No type for ${value.runtimeType}'),
};

String _attempt(Object Function() body) {
  try {
    return '${_typeOf(body())}';
  } on Object catch (error) {
    return arrowErrorClass(error);
  }
}

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final inputs = fixture['inputs']! as List;

  group('result types', () {
    final tables = fixture['types']! as Map<String, Object?>;
    final types = _table(tables['schema']! as String).schema.types;
    final results = (tables['results']! as List).cast<String>();
    final options = tables['options']! as Map<String, Object?>;
    final functions = tables['functions']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: row) in functions.entries) {
      test(function, () {
        final given = _options(
          function,
          (options[function] as Map<String, Object?>?) ?? const {},
        );
        List<Object> args(pa.DataType type) {
          final x = pa.nulls(1, type: type);
          return switch (function) {
            'binary_join' => [pa.nulls(1, type: pa.listType(type)), x],
            'binary_join_element_wise' => [x, x],
            'binary_repeat' => [
              x,
              pa.array([1]),
            ],
            _ => [x],
          };
        }

        final indices = (row! as List).cast<int>();
        expect(
          {
            for (var i = 0; i < types.length; i++)
              '${types[i]}': _attempt(
                () => pc.callFunction(function, args(types[i]), given),
              ),
          },
          {
            for (var i = 0; i < types.length; i++)
              '${types[i]}': results[indices[i]],
          },
        );
      });
    }
  });

  test('every function is registered', () {
    final functions =
        (fixture['types']! as Map<String, Object?>)['functions']! as Map;
    expect(pc.listFunctions(), containsAll(functions.keys));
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
        Object run() => pc.callFunction(function, [
          for (final arg in c['args']! as List) _decode(inputs[arg as int]),
        ], _options(function, c['options']! as Map<String, Object?>));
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
        expect('${_typeOf(result)}', expected['type']);
        expect(switch (result) {
          pa.Scalar() => 'scalar',
          _ => 'array',
        }, expected['kind']);
        expect(_plain(result), expected['value']);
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
}
