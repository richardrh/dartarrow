// Best-of-five timings of Table.join on 1,000,000 x 100,000 int64 rows:
//
//     dart run benchmark/join.dart
import 'dart:math';

import 'package:dartarrow/arrow.dart' as pa;

void main() {
  const n = 1000000, m = 100000;
  final random = Random(1);
  final left = pa.table({
    'k': pa.array([for (var i = 0; i < n; i++) random.nextInt(2 * m)]),
    'v': pa.array([for (var i = 0; i < n; i++) i]),
  });
  final right = pa.table({
    'k': pa.array([for (var i = 0; i < m; i++) i * 2]),
    'w': pa.array([for (var i = 0; i < m; i++) i]),
  });
  for (final joinType in ['inner', 'left outer', 'full outer']) {
    var best = 1 << 30;
    for (var i = 0; i < 5; i++) {
      final watch = Stopwatch()..start();
      left.join(right, 'k', joinType: joinType);
      best = min(best, watch.elapsedMicroseconds);
    }
    print('${joinType.padRight(12)}${(best / 1000).toStringAsFixed(1)} ms');
  }
}
