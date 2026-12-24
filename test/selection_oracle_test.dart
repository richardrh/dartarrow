import 'dart:convert';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

/// Table/RecordBatch take, filter, sortBy and dropNull against PyArrow 26
/// (tool/conformance/oracle_selection.py).
Future<void> main() async {
  final cases = jsonDecode(
    await loadFixture('test/conformance/fixtures/selection_pyarrow.json'),
  ) as List<Object?>;
  for (final raw in cases) {
    final c = raw! as Map<String, Object?>;
    final input = c['input']! as Map<String, Object?>;
    test(c['id'], () {
      Object? actual;
      try {
        actual = {'ok': _normalize(_run(input))};
      } on Object catch (error) {
        actual = {'error': arrowErrorClass(error)};
      }
      expect(actual, c['expected']);
    });
  }
}

pa.DataType _type(String name) => switch (name) {
  'int64' => pa.int64(),
  'float64' => pa.float64(),
  'string' => pa.string(),
  'bool' => pa.boolType(),
  _ => throw StateError(name),
};

Object? _host(Object? v) => v == 'NaN' ? double.nan : v;

Object? _json(Object? v) => v is double && v.isNaN ? 'NaN' : v;

Object _build(Map<String, Object?> spec) {
  final specs = (spec['columns']! as List).cast<Map<String, Object?>>();
  final columns = [
    for (final s in specs)
      pa.chunkedArray([
        for (final chunk in s['chunks']! as List)
          pa.array([
            for (final v in chunk as List) _host(v),
          ], type: _type(s['type']! as String)),
      ], type: _type(s['type']! as String)),
  ];
  var table = pa.Table.fromArrays(
    columns,
    names: [for (final s in specs) s['name']! as String],
  );
  final metadata = spec['metadata'] as Map?;
  if (metadata != null) {
    table = table.replaceSchemaMetadata(metadata.cast<Object, Object>());
  }
  if (spec['batch'] != true) return table;
  final combined = table.combineChunks();
  return pa.RecordBatch.fromArrays([
    for (final column in combined.columns) column.combineChunks(),
  ], schema: combined.schema);
}

Object _argument(Object? a) {
  if (a is Map && a.containsKey('chunks')) {
    final type = _type(a['type'] as String);
    return pa.chunkedArray([
      for (final chunk in a['chunks'] as List)
        pa.array(chunk as List, type: type),
    ], type: type);
  }
  if (a is Map && a.containsKey('array')) {
    return pa.array(a['array'] as List, type: _type(a['type'] as String));
  }
  return a!;
}

Object _sorting(Object? sorting) => sorting is List
    ? [
        for (final key in sorting.cast<List>())
          key.length == 2
              ? (key[0]!, key[1]! as String)
              : (key[0]!, key[1]! as String, key[2]! as String),
      ]
    : sorting!;

Object _run(Map<String, Object?> input) {
  final target = _build(input['table']! as Map<String, Object?>);
  final behavior = input['behavior'] as String? ?? 'drop';
  final placement = input['placement'] as String?;
  return switch ((target, input['op'])) {
    (pa.Table t, 'take') => t.take(_argument(input['indices'])),
    (pa.RecordBatch b, 'take') => b.take(_argument(input['indices'])),
    (pa.Table t, 'filter') => t.filter(
      _argument(input['mask']),
      nullSelectionBehavior: behavior,
    ),
    (pa.RecordBatch b, 'filter') => b.filter(
      _argument(input['mask']),
      nullSelectionBehavior: behavior,
    ),
    (pa.Table t, 'sort_by') => t.sortBy(
      _sorting(input['sorting']),
      nullPlacement: placement,
    ),
    (pa.RecordBatch b, 'sort_by') => b.sortBy(
      _sorting(input['sorting']),
      nullPlacement: placement,
    ),
    (pa.Table t, 'drop_null') => t.dropNull(),
    (pa.RecordBatch b, 'drop_null') => b.dropNull(),
    _ => throw StateError('${input['op']}'),
  };
}

Map<String, Object?> _normalize(Object result) {
  final (schema, rows, data, layout) = switch (result) {
    pa.Table t => (
      t.schema,
      t.numRows,
      t.toDartMap(),
      [
        for (final c in t.columns) [for (final k in c.chunks) k.length],
      ],
    ),
    pa.RecordBatch b => (b.schema, b.numRows, b.toDartMap(), null),
    _ => throw StateError('$result'),
  };
  final metadata = schema.metadata;
  return {
    'rows': rows,
    'layout': layout,
    'data': {
      for (final MapEntry(:key, :value) in data.entries)
        key: [for (final v in value) _json(v)],
    },
    'metadata': metadata == null
        ? null
        : {
            for (final MapEntry(:key, :value) in metadata.entries)
              utf8.decode(key): utf8.decode(value),
          },
  };
}
