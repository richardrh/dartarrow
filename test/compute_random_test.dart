// `random` draws from a generator of its own, so PyArrow cannot be its
// oracle: only the shape, the range and the seeding are checked.
import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:test/test.dart';

void main() {
  test('random gives n doubles in [0, 1)', () {
    final values = pc.random(1000);
    expect(values.type, pa.float64());
    expect(values.length, 1000);
    expect(values.nullCount, 0);
    for (final v in values.toDartList().cast<double>()) {
      expect(v, inInclusiveRange(0, 1));
      expect(v, lessThan(1));
    }
  });

  test('a seed repeats the draw, the system initializer does not', () {
    final a = pc.random(50, initializer: 7).toDartList();
    expect(pc.random(50, initializer: 7).toDartList(), a);
    expect(pc.random(50, initializer: 8).toDartList(), isNot(a));
    expect(pc.random(50).toDartList(), isNot(pc.random(50).toDartList()));
  });

  test('random of zero rows is empty; a bad initializer is rejected', () {
    expect(pc.random(0).length, 0);
    expect(
      () => pc.random(1, initializer: 'nope'),
      throwsA(isA<ArgumentError>()),
    );
  });
}
