import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

void main() {
  final left = pa.table({
    'k': pa.array([2, 1, null, 2, 4]),
    'a': pa.array(['l0', 'l1', 'l2', 'l3', 'l4']),
  });
  final right = pa.table({
    'k': pa.array([2, 3, 2, null, 1]),
    'b': pa.array(['r0', 'r1', 'r2', 'r3', 'r4']),
  });

  test('rows come in left order, matches in right order, then right rows', () {
    final full = left.join(right, 'k', joinType: 'full outer');
    expect(full.toDartMap(), {
      'k': [2, 2, 1, null, 2, 2, 4, 3, null],
      'a': ['l0', 'l0', 'l1', 'l2', 'l3', 'l3', 'l4', null, null],
      'b': ['r0', 'r2', 'r4', null, 'r0', 'r2', null, 'r1', 'r3'],
    });
    expect(left.join(right, 'k', joinType: 'right outer').toDartMap(), {
      'a': ['l0', 'l0', 'l1', 'l3', 'l3', null, null],
      'k': [2, 2, 1, 2, 2, 3, null],
      'b': ['r0', 'r2', 'r4', 'r0', 'r2', 'r1', 'r3'],
    });
    expect(left.join(right, 'k', joinType: 'right semi').toDartMap(), {
      'k': [2, 2, 1],
      'b': ['r0', 'r2', 'r4'],
    });
    expect(left.join(right, 'k', joinType: 'left anti').toDartMap(), {
      'k': [null, 4],
      'a': ['l2', 'l4'],
    });
  });

  test('nested payloads are joined (PyArrow refuses them)', () {
    final nested = right.appendColumn(
      'n',
      pa.array([
        [1],
        null,
        [2, 3],
        <int>[],
        [4],
      ]),
    );
    expect(left.join(nested, 'k', joinType: 'inner').column('n').toDartList(), [
      [1],
      [2, 3],
      [4],
      [1],
      [2, 3],
    ]);
  });

  test('keys must be column names', () {
    expect(() => left.join(right, 0), throwsArgumentError);
  });
}
