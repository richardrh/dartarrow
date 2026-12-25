// Shared replay of the compute_math and compute_vector PyArrow oracles.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import '../conformance/fixture_loader.dart';
import 'arrow_error_class.dart';

/// A fixture of tool/conformance/oracle_compute_math.py's format.
final class ComputeFixture {
  ComputeFixture._(this.json)
    : _schemas = [
        for (final s in json['schemas']! as List) base64Decode(s as String),
      ],
      _data = json['data']! as List;

  static Future<ComputeFixture> load(String path) async => ComputeFixture._(
    jsonDecode(await loadFixture(path)) as Map<String, Object?>,
  );

  final Map<String, Object?> json;
  final List<Uint8List> _schemas;
  final List<Object?> _data;
  final _decoded = <int, Object>{};

  /// The datum stored at [index] of `data`.
  Object datum(int index) => _decoded.putIfAbsent(index, () {
    final [kind as String, schema as int, rest as String] =
        _data[index]! as List<Object?>;
    final bytes = BytesBuilder(copy: false)
      ..add(_schemas[schema])
      ..add(base64Decode(rest));
    final table = ipc.openStream(bytes.takeBytes()).readAll();
    if (kind == 'table') return table;
    final column = table.column(0);
    return switch (kind) {
      'chunked' => column,
      'array' => column.combineChunks(),
      _ => column.combineChunks()[0],
    };
  });

  Object? option(Object? value) => switch (value) {
    {'type': final String s} =>
      ipc.openStream(base64Decode(s)).readAll().schema.field(0).type,
    {'datum': final int i} => datum(i),
    final List<Object?> v => [for (final x in v) option(x)],
    final Map<String, Object?> v => {
      for (final MapEntry(:key, :value) in v.entries) key: option(value),
    },
    _ => value,
  };
}

/// Comparable form: exact values, with float signs of zero and NaN visible.
Object? plain(Object? value) => switch (value) {
  final pa.ChunkedArray v => plain(v.combineChunks()),
  final pa.Array v => [for (final s in v.scalars) plain(s)],
  final pa.Scalar v => plain(v.asDart()),
  final pa.Table v => plain(v.toDartList()),
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) '$key': plain(item),
  },
  _ => value,
};

/// [expected] with doubles replaced by matchers within [relative] error.
Object? approximately(Object? expected, double relative) => switch (expected) {
  final double v when v.isFinite && v != 0 => closeTo(v, v.abs() * relative),
  final List<Object?> v => [for (final x in v) approximately(x, relative)],
  _ => expected,
};

pa.DataType typeOf(Object value) => switch (value) {
  pa.Array(:final type) ||
  pa.ChunkedArray(:final type) ||
  pa.Scalar(:final type) => type,
  pa.Table(:final schema) => pa.struct(schema.fields),
  _ => throw StateError('No type for ${value.runtimeType}'),
};

void expectError(Object? expected, Object? Function() body) {
  try {
    final result = body();
    fail('Expected $expected, got ${plain(result)}');
  } on TestFailure {
    rethrow;
  } on Object catch (error) {
    expect(arrowErrorClass(error), expected, reason: '$error');
  }
}

String resultType(Object? Function() body) {
  try {
    return '${typeOf(body()!)}';
  } on Object catch (error) {
    return arrowErrorClass(error);
  }
}

void _expectTypes(Map<String, String> got, Map<String, String> want) {
  final wrong = [
    for (final MapEntry(:key, :value) in want.entries)
      if (got[key] != value) '$key: got ${got[key]}, want $value',
  ];
  if (wrong.isNotEmpty) {
    fail('${wrong.length} wrong:\n${wrong.take(60).join('\n')}');
  }
}

/// Replays the `types` and `cases` of [fixture]. [options] builds an
/// options object from its class name and keyword arguments; [helper]
/// calls a module function by PyArrow name.
void replay(
  ComputeFixture fixture, {
  required pc.FunctionOptions? Function(String cls, Map<String, Object?> kw)
  options,
  Object? Function(String fn, List<Object> args, Map<String, Object?> kw)?
  helper,
  Map<RegExp, String> deviations = const {},
  Object? Function(Map<String, Object?> c, List<Object> args, Object value)?
  project,
}) {
  Map<String, Object?> decodeOptions(Map<String, Object?> raw, Object? x) => {
    for (final MapEntry(:key, :value) in raw.entries)
      if (key != 'class') key: value == r'$x' ? x : fixture.option(value),
  };

  group('result types', () {
    final tables = fixture.json['types']! as Map<String, Object?>;
    final schema = ipc
        .openStream(base64Decode(tables['schema']! as String))
        .readAll()
        .schema;
    final types = schema.types;
    final results = (tables['results']! as List).cast<String>();
    for (final raw in tables['rows']! as List) {
      final row = raw as Map<String, Object?>;
      final label = row['label']! as String;
      test(label, () {
        final indices = (row['results']! as List).cast<int>();
        final got = <String, String>{};
        final want = <String, String>{};
        for (var i = 0; i < types.length; i++) {
          if (results[indices[i]] == 'crash') continue;
          final x = pa.nulls(1, type: types[i]);
          final key = '$i ${types[i]}';
          want[key] = results[indices[i]];
          got[key] = resultType(() {
            final rawOptions = row['options'] as Map<String, Object?>?;
            return pc.callFunction(
              row['fn']! as String,
              [
                for (final a in row['args']! as List)
                  a == r'$x' ? x : fixture.datum(a! as int),
              ],
              rawOptions == null
                  ? null
                  : options(
                      rawOptions['class']! as String,
                      decodeOptions(rawOptions, x),
                    ),
            );
          });
        }
        _expectTypes(got, want);
      });
    }
    final binary = tables['binary']! as Map<String, Object?>;
    for (final MapEntry(key: function, value: rows) in binary.entries) {
      test('$function(*, *)', () {
        final got = <String, String>{};
        final want = <String, String>{};
        for (var i = 0; i < types.length; i++) {
          final row = ((rows! as List)[i] as List).cast<int>();
          for (var j = 0; j < types.length; j++) {
            final key = '${types[i]}, ${types[j]}';
            want[key] = results[row[j]];
            got[key] = resultType(
              () => pc.callFunction(function, [
                pa.nulls(1, type: types[i]),
                pa.nulls(1, type: types[j]),
              ]),
            );
          }
        }
        _expectTypes(got, want);
      });
    }
  });

  group('values', () {
    for (final raw in fixture.json['cases']! as List) {
      final c = raw as Map<String, Object?>;
      final id = c['id']! as String;
      final skip = deviations.entries
          .where((e) => e.key.hasMatch(id))
          .firstOrNull
          ?.value;
      test(id, skip: skip, () {
        final function = c['fn']! as String;
        final args = [
          for (final a in c['args']! as List) fixture.datum(a! as int),
        ];
        final rawOptions = c['options'] as Map<String, Object?>?;
        Object? run() {
          if (rawOptions?['class'] == 'helper') {
            return helper!(function, args, decodeOptions(rawOptions!, null));
          }
          return pc.callFunction(
            function,
            args,
            rawOptions == null
                ? null
                : options(
                    rawOptions['class']! as String,
                    decodeOptions(rawOptions, null),
                  ),
          );
        }

        final expected = c['expected']! as Map<String, Object?>;
        if (expected['error'] case final Object error) {
          expectError(error, run);
          return;
        }
        final result = run()!;
        final want = fixture.datum(expected['value']! as int);
        expect('${typeOf(result)}', '${typeOf(want)}');
        if (project?.call(c, args, want) case final Object projected) {
          expect(project!(c, args, result), projected);
        } else if (c['approx'] == true) {
          final relative = typeOf(want) == pa.float32() ? 1e-4 : 1e-11;
          expect(plain(result), approximately(plain(want), relative));
        } else {
          expect(plain(result), plain(want));
        }
        if (result is pa.Array) result.validate(full: true);
        if (expected['chunks'] case final List<Object?> chunks) {
          expect(result, isA<pa.ChunkedArray>());
          expect([
            for (final chunk in (result as pa.ChunkedArray).chunks)
              chunk.length,
          ], chunks);
        }
      });
    }
  });
}

/// The options object PyArrow builds from [cls] and its keyword arguments.
pc.FunctionOptions? buildOptions(String cls, Map<String, Object?> kw) {
  T? get<T>(String name) => kw[name] as T?;
  return switch (cls) {
    'RoundOptions' => pc.RoundOptions(
      ndigits: get('ndigits') ?? 0,
      roundMode: get('round_mode') ?? 'half_to_even',
    ),
    'RoundToMultipleOptions' => pc.RoundToMultipleOptions(
      multiple: get('multiple') ?? 1.0,
      roundMode: get('round_mode') ?? 'half_to_even',
    ),
    'RoundBinaryOptions' => pc.RoundBinaryOptions(
      roundMode: get('round_mode') ?? 'half_to_even',
    ),
    'ElementWiseAggregateOptions' => pc.ElementWiseAggregateOptions(
      skipNulls: get('skip_nulls') ?? true,
    ),
    'SetLookupOptions' => pc.SetLookupOptions(
      get('value_set')!,
      skipNulls: get('skip_nulls') ?? false,
    ),
    'CastOptions' => pc.CastOptions(
      targetType: get('target_type'),
      allowIntOverflow: get('allow_int_overflow') ?? false,
      allowTimeTruncate: get('allow_time_truncate') ?? false,
      allowTimeOverflow: get('allow_time_overflow') ?? false,
      allowDecimalTruncate: get('allow_decimal_truncate') ?? false,
      allowFloatTruncate: get('allow_float_truncate') ?? false,
      allowInvalidUtf8: get('allow_invalid_utf8') ?? false,
    ),
    'TakeOptions' => pc.TakeOptions(boundscheck: get('boundscheck') ?? true),
    'FilterOptions' => pc.FilterOptions(
      nullSelectionBehavior: get('null_selection_behavior') ?? 'drop',
    ),
    'ArraySortOptions' => pc.ArraySortOptions(
      order: get('order') ?? 'ascending',
      nullPlacement: get('null_placement') ?? 'at_end',
    ),
    'SortOptions' => pc.SortOptions(
      sortKeys: _keys(kw['sort_keys']) ?? const [],
      nullPlacement: get('null_placement'),
    ),
    'PartitionNthOptions' => pc.PartitionNthOptions(
      get('pivot')!,
      nullPlacement: get('null_placement') ?? 'at_end',
    ),
    'SelectKOptions' => pc.SelectKOptions(get('k')!, _keys(kw['sort_keys'])!),
    'RankOptions' => pc.RankOptions(
      sortKeys:
          _keys(kw['sort_keys']) ?? get<String>('sort_keys') ?? 'ascending',
      nullPlacement: get('null_placement'),
      tiebreaker: get('tiebreaker') ?? 'first',
    ),
    'RankQuantileOptions' => pc.RankQuantileOptions(
      sortKeys:
          _keys(kw['sort_keys']) ?? get<String>('sort_keys') ?? 'ascending',
      nullPlacement: get('null_placement'),
    ),
    'DictionaryEncodeOptions' => pc.DictionaryEncodeOptions(
      nullEncoding: get('null_encoding') ?? 'mask',
    ),
    'RunEndEncodeOptions' => pc.RunEndEncodeOptions(
      runEndType: get('run_end_type'),
    ),
    'CumulativeOptions' => pc.CumulativeOptions(
      start: kw['start'],
      skipNulls: get('skip_nulls') ?? false,
    ),
    'PairwiseOptions' => pc.PairwiseOptions(period: get('period') ?? 1),
    'InversePermutationOptions' => pc.InversePermutationOptions(
      maxIndex: get('max_index') ?? -1,
      outputType: get('output_type'),
    ),
    'ScatterOptions' => pc.ScatterOptions(maxIndex: get('max_index') ?? -1),
    'WinsorizeOptions' => pc.WinsorizeOptions(
      get<num>('lower_limit')!.toDouble(),
      get<num>('upper_limit')!.toDouble(),
    ),
    'SearchSortedOptions' => pc.SearchSortedOptions(
      side: get('side') ?? 'left',
    ),
    'ListFlattenOptions' => pc.ListFlattenOptions(
      recursive: get('recursive') ?? false,
    ),
    'ListSliceOptions' => pc.ListSliceOptions(
      get('start')!,
      stop: get('stop'),
      step: get('step') ?? 1,
      returnFixedSizeList: get('return_fixed_size_list'),
    ),
    'MakeStructOptions' => pc.MakeStructOptions(
      fieldNames: get<List<Object?>>('field_names')?.cast<String>() ?? const [],
      fieldNullability: get<List<Object?>>('field_nullability')?.cast<bool>(),
      fieldMetadata: [
        for (final m in get<List<Object?>>('field_metadata') ?? const [])
          (m! as Map).cast<String, String>(),
      ].nullIfEmpty,
    ),
    'StructFieldOptions' => pc.StructFieldOptions(
      get<List<Object?>>('indices')!.cast<Object>(),
    ),
    'MapLookupOptions' => pc.MapLookupOptions(
      kw['query_key'],
      get('occurrence')!,
    ),
    'ModeOptions' => pc.ModeOptions(
      n: get('n') ?? 1,
      skipNulls: get('skip_nulls') ?? true,
      minCount: get('min_count') ?? 0,
    ),
    'QuantileOptions' => pc.QuantileOptions(
      q: kw['q'] ?? 0.5,
      interpolation: get('interpolation') ?? 'linear',
      skipNulls: get('skip_nulls') ?? true,
      minCount: get('min_count') ?? 0,
    ),
    'TDigestOptions' => pc.TDigestOptions(
      q: kw['q'] ?? 0.5,
      delta: get('delta') ?? 100,
      bufferSize: get('buffer_size') ?? 500,
      skipNulls: get('skip_nulls') ?? true,
      minCount: get('min_count') ?? 0,
    ),
    'SkewOptions' => pc.SkewOptions(
      skipNulls: get('skip_nulls') ?? true,
      biased: get('biased') ?? true,
      minCount: get('min_count') ?? 0,
    ),
    'ScalarAggregateOptions' => pc.ScalarAggregateOptions(
      skipNulls: get('skip_nulls') ?? true,
      minCount: get('min_count') ?? 1,
    ),
    'IndexOptions' => pc.IndexOptions(kw['value']),
    'PivotWiderOptions' => pc.PivotWiderOptions(
      get<List<Object?>>('key_names')!.cast<String>(),
      unexpectedKeyBehavior: get('unexpected_key_behavior') ?? 'ignore',
    ),
    _ => throw StateError('Unknown options class $cls'),
  };
}

extension on List<Map<String, String>> {
  List<Map<String, String>>? get nullIfEmpty => this.isEmpty ? null : this;
}

/// JSON sort keys ([name, order] or [name, order, placement]) as records.
List<Record>? _keys(Object? raw) => switch (raw) {
  final List<Object?> keys => [
    for (final k in keys)
      switch (k) {
        [final String n, final String o] => (n, o),
        [final String n, final String o, final String p] => (n, o, p),
        _ => throw StateError('Bad sort key $k'),
      },
  ],
  _ => null,
};
