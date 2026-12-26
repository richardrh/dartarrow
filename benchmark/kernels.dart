// Best-of-five timings of the array kernels at 100,000 rows, 10% null:
//
//     dart run benchmark/kernels.dart
import 'dart:math';

import 'package:dartarrow/arrow.dart' as pa;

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
  };
  for (final MapEntry(key: name, value: (array, fill)) in columns.entries) {
    _time('$name take', () => array.take(indices));
    _time('$name filter', () => array.filter(mask));
    _time('$name fillNull', () => array.fillNull(fill));
    _time('$name toDartList', array.toDartList);
    if (name.startsWith('list')) continue;
    _time('$name sort', array.sort);
    _time('$name unique', array.unique);
  }
  final table = pa.table({
    'a': columns['int64']!.$1,
    'b': columns['string']!.$1,
  });
  _time('table sortBy', () => table.sortBy('a'));
  _time('table filter', () => table.filter(mask));
}
