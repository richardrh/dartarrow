// Replays tool/conformance/oracle_compute_vector.py: PyArrow 26 results for
// the vector, nested and aggregate functions of pyarrow.compute and its
// helpers top_k_unstable, bottom_k_unstable, fill_null and index.
import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;

import 'support/compute_fixture.dart';

List<String> _sorted(Object values) =>
    [for (final v in plain(values)! as List) '$v']..sort();

/// The order PyArrow returns ties in from `select_k_unstable` and the order
/// inside the two sides of `partition_nth_indices` are unspecified: these
/// compare the selected values instead of the indices.
Object? _project(Map<String, Object?> c, List<Object> args, Object value) {
  final fn = c['fn'];
  if (value is! pa.Array || args.isEmpty) return null;
  final input = args.first;
  pa.Array take(pa.Array indices) => switch (input) {
    final pa.Array a => a.take(indices),
    final pa.ChunkedArray a => a.combineChunks().take(indices),
    final pa.Table t => pa.Array.fromStructArrays([
      for (final column in t.columns) column.combineChunks().take(indices),
    ], names: t.columnNames),
    _ => throw StateError('No input'),
  };
  switch (fn) {
    case 'quantile':
      // PyArrow selects among equal 0.0 and -0.0 in no fixed order.
      return [for (final v in plain(value)! as List) v == '-0.0' ? 0.0 : v];
    case 'select_k_unstable' || 'top_k_unstable' || 'bottom_k_unstable':
      // Ties of 0.0 and -0.0 come in either order.
      return [
        for (final v in plain(take(value))! as List) v == '-0.0' ? 0.0 : v,
      ];
    case 'partition_nth_indices':
      final pivot = (c['options']! as Map)['pivot'] as int;
      final values = take(value);
      if (pivot < 0 || pivot > values.length) return _sorted(values);
      return [
        _sorted(values.slice(0, pivot)),
        if (pivot < values.length) plain(values[pivot]),
        _sorted(values.slice(pivot)),
      ];
  }
  return null;
}

List<String>? _names(Object? keys) => (keys as List?)
    ?.map((k) => k is List ? k[0] as String : k as String)
    .toList();

/// PyArrow zips the sort keys with `null_placements`, so a string gives
/// one placement per character.
List<String>? _placements(Object? raw) => switch (raw) {
  final String s => s.split(''),
  final List<Object?> l => l.cast<String>(),
  _ => null,
};

Object? _helper(String fn, List<Object> args, Map<String, Object?> kw) =>
    switch (fn) {
      'top_k_unstable' => pc.topKUnstable(
        args[0],
        kw['k']! as int,
        sortKeys: _names(kw['sort_keys']),
        nullPlacements: _placements(kw['null_placements']),
      ),
      'bottom_k_unstable' => pc.bottomKUnstable(
        args[0],
        kw['k']! as int,
        sortKeys: _names(kw['sort_keys']),
        nullPlacements: _placements(kw['null_placements']),
      ),
      'fill_null' => pc.fillNull(args[0], kw['fill_value']),
      'index' => pc.index(
        args[0],
        kw['value'],
        start: kw['start'] as int?,
        end: kw['end'] as int?,
      ),
      _ => throw StateError('Unknown helper $fn'),
    };

Future<void> main() async {
  final fixture = await ComputeFixture.load(
    'test/conformance/fixtures/compute_vector_pyarrow.json',
  );
  replay(
    fixture,
    options: buildOptions,
    helper: _helper,
    project: _project,
    deviations: {
      RegExp(r'^partition_nth_indices\.chunked$'):
          'PyArrow 26 returns indices of a ChunkedArray that do not partition '
          'it',
    },
  );
}
