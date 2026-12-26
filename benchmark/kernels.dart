// Best-of-five timings of the array kernels at 100,000 rows, 10% null:
//
//     dart run benchmark/kernels.dart
import 'dart:math';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;

const _rows = 100000;

void _time(String name, Object? Function() body) {
  var best = 1 << 30;
  for (var i = 0; i < 5; i++) {
    final watch = Stopwatch()..start();
    body();
    best = min(best, watch.elapsedMicroseconds);
  }
  print('${name.padRight(24)}${(best / 1000).toStringAsFixed(2)} ms');
}

void main() {
  final random = Random(1);
  pa.Array column(Object Function(int) value) =>
      pa.array([for (var i = 0; i < _rows; i++) i % 10 == 0 ? null : value(i)]);
  final indices = pa.array([
    for (var i = 0; i < _rows; i++) random.nextInt(_rows),
  ]);
  final mask = pa.array([for (var i = 0; i < _rows; i++) random.nextBool()]);
  final columns = <String, (pa.Array, Object)>{
    'int64': (column((_) => random.nextInt(1 << 30)), 1),
    'float64': (column((_) => random.nextDouble()), 1.0),
    'string': (column((_) => 'value${random.nextInt(50000)}'), 'x'),
    'list<int64>': (column((i) => [i, i + 1]), [1]),
    'struct': (column((i) => {'x': i, 'y': 'v${i % 100}'}), {'x': 1, 'y': 'x'}),
    'map': (
      pa.array([
        for (var i = 0; i < _rows; i++)
          i % 10 == 0 ? null : [('a', i), ('b', i + 1)],
      ], type: pa.mapType(pa.string(), pa.int64())),
      [('a', 1)],
    ),
  };
  for (final MapEntry(key: name, value: (array, fill)) in columns.entries) {
    _time('$name take', () => array.take(indices));
    _time('$name filter', () => array.filter(mask));
    _time('$name fillNull', () => array.fillNull(fill));
    _time('$name toDartList', array.toDartList);
    if (name.startsWith('list') || name == 'struct' || name == 'map') continue;
    _time('$name sort', array.sort);
    _time('$name unique', array.unique);
  }
  final values = {
    for (final name in ['int64', 'string', 'list<int64>', 'struct', 'map'])
      name: columns[name]!.$1.toDartList(),
  };
  for (final MapEntry(key: name, value: items) in values.entries) {
    final type = columns[name]!.$1.type;
    _time('$name array', () => pa.array(items, type: type));
    _time('$name builder', () {
      final builder = pa.ArrayBuilder(type);
      items.forEach(builder.append);
      return builder.finish();
    });
  }
  final table = pa.table({
    'a': columns['int64']!.$1,
    'b': columns['string']!.$1,
  });
  _time('table sortBy', () => table.sortBy('a'));
  _time('table filter', () => table.filter(mask));
  final integers = columns['int64']!.$1;
  final floats = columns['float64']!.$1;
  final strings = columns['string']!.$1;
  _time('int64 add', () => pc.add(integers, integers));
  _time('int64 greater', () => pc.greater(integers, 1 << 29));
  _time('float64 multiply', () => pc.multiply(floats, 2.0));
  _time('string equal', () => pc.equal(strings, 'value7'));
  final numbers = integers.cast(pa.string());
  final decimals = floats.cast(pa.string());
  _time('int64 to int32', () => integers.cast(pa.int32()));
  _time('int64 to float64', () => integers.cast(pa.float64()));
  _time('float64 to int64', () => floats.cast(pa.int64(), safe: false));
  _time('float64 to float32', () => floats.cast(pa.float32()));
  _time('int64 to string', () => integers.cast(pa.string()));
  _time('float64 to string', () => floats.cast(pa.string()));
  _time('string to int64', () => numbers.cast(pa.int64()));
  _time('string to float64', () => decimals.cast(pa.float64()));
  _time('int64 sum', () => pc.sum(integers));
  _time('float64 mean', () => pc.mean(floats));
  final grouped = pa.table({
    'k': pa.array([for (var i = 0; i < _rows; i++) random.nextInt(1000)]),
    's': strings,
    'v': floats,
  });
  _time(
    'group by int64',
    () => grouped.groupBy('k').aggregate([('v', 'sum'), ('v', 'max')]),
  );
  _time(
    'group by string',
    () => grouped.groupBy('s').aggregate([('v', 'mean')]),
  );
}
