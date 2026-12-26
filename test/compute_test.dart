// The typed functions of compute.dart and host arguments; the kernels
// themselves are covered by compute_oracle_test.dart.
import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:test/test.dart';

void main() {
  test('element-wise functions compute what they are named', () {
    final x = pa.array([-7, null, 2], type: pa.int8());
    final results = <String, (dynamic, List<Object?>)>{
      'add': (pc.add(x, 1), [-6, null, 3]),
      'addChecked': (pc.addChecked(x, 1), [-6, null, 3]),
      'subtract': (pc.subtract(x, 1), [-8, null, 1]),
      'subtractChecked': (pc.subtractChecked(x, 1), [-8, null, 1]),
      'multiply': (pc.multiply(x, 3), [-21, null, 6]),
      'multiplyChecked': (pc.multiplyChecked(x, 3), [-21, null, 6]),
      'divide': (pc.divide(x, 2), [-3, null, 1]),
      'divideChecked': (pc.divideChecked(x, 2), [-3, null, 1]),
      'negate': (pc.negate(x), [7, null, -2]),
      'negateChecked': (pc.negateChecked(x), [7, null, -2]),
      'abs': (pc.abs(x), [7, null, 2]),
      'absChecked': (pc.absChecked(x), [7, null, 2]),
      'sign': (pc.sign(x), [-1, null, 1]),
      'equal': (pc.equal(x, 2), [false, null, true]),
      'notEqual': (pc.notEqual(x, 2), [true, null, false]),
      'less': (pc.less(x, 2), [true, null, false]),
      'lessEqual': (pc.lessEqual(x, 2), [true, null, true]),
      'greater': (pc.greater(x, 2), [false, null, false]),
      'greaterEqual': (pc.greaterEqual(x, 2), [false, null, true]),
      'isNull': (pc.isNull(x), [false, true, false]),
      'isValid': (pc.isValid(x), [true, false, true]),
      'isNan': (pc.isNan([double.nan, null, 1.0]), [true, null, false]),
      'isNull nan': (
        pc.isNull([double.nan, null, 1.0], nanIsNull: true),
        [true, true, false],
      ),
    };
    final a = pa.array([true, true, false, null]);
    final b = pa.array([true, false, null, true]);
    results.addAll({
      'and': (pc.and(a, b), [true, false, null, null]),
      'andKleene': (pc.andKleene(a, b), [true, false, false, null]),
      'or': (pc.or(a, b), [true, true, null, null]),
      'orKleene': (pc.orKleene(a, b), [true, true, null, true]),
      'xor': (pc.xor(a, b), [false, true, null, null]),
      'andNot': (pc.andNot(a, b), [false, true, null, null]),
      'andNotKleene': (pc.andNotKleene(a, b), [false, true, false, false]),
      'invert': (pc.invert(a), [false, false, true, null]),
    });
    for (final MapEntry(key: name, value: (actual, expected))
        in results.entries) {
      expect((actual as pa.Array).toDartList(), expected, reason: name);
    }
  });

  test('aggregates compute what they are named and pass their options', () {
    final x = pa.array([4, null, 1, 4]);
    final flags = pa.array([true, null, false]);
    final results = <String, (pa.Scalar, Object?)>{
      'sum': (pc.sum(x), 9),
      'sum skipNulls': (pc.sum(x, skipNulls: false), null),
      'sum minCount': (pc.sum(x, minCount: 4), null),
      'product': (pc.product(x), 16),
      'mean': (pc.mean(x), 3.0),
      'min': (pc.min(x), 1),
      'max': (pc.max(x), 4),
      'minMax': (pc.minMax(x), {'min': 1, 'max': 4}),
      'count': (pc.count(x), 3),
      'count all': (pc.count(x, mode: 'all'), 4),
      'countDistinct': (pc.countDistinct(x), 2),
      'countDistinct null': (pc.countDistinct(x, mode: 'only_null'), 1),
      'any': (pc.any(flags), true),
      'all': (pc.all(flags), false),
      'first': (pc.first(x), 4),
      'last': (pc.last(x.slice(0, 3)), 1),
      'last skipNulls': (pc.last(x.slice(0, 2), skipNulls: false), null),
      'variance': (pc.variance(x), 2.0),
      'variance ddof': (pc.variance(x, ddof: 1), 3.0),
      'variance minCount': (pc.variance(x, minCount: 4), null),
      'stddev': (pc.stddev([1, 3]), 1.0),
    };
    for (final MapEntry(key: name, value: (actual, expected))
        in results.entries) {
      expect(actual.asDart(), expected, reason: name);
    }
  });

  test('results follow the arguments: scalar, array or chunked array', () {
    expect((pc.add(1, 2) as pa.Scalar).asDart(), 3);
    expect(pc.add([1], 2), isA<pa.Array>());
    final chunked = pa.chunkedArray([
      [1],
      [2],
    ]);
    expect(pc.add(chunked, 2), isA<pa.ChunkedArray>());
    expect(pc.add(pa.array([1], type: pa.int8()), 1).type, pa.int64());
    expect(
      pc
          .add(pa.array([1], type: pa.int8()), pa.scalar(1, type: pa.int8()))
          .type,
      pa.int8(),
    );
  });

  test('masks and groupings work on tables', () {
    final table = pa.table({
      'k': ['a', 'b', 'a'],
      'v': [1, 2, 3],
    });
    expect(table.filter(pc.greater(table.column('v'), 1)).numRows, 2);
    expect(table.groupBy('k').aggregate([('v', 'sum')]).toDartMap(), {
      'k': ['a', 'b'],
      'v_sum': [4, 2],
    });
    expect(
      () =>
          table.groupBy('k').aggregate([('v', 'sum', const pc.CountOptions())]),
      throwsA(isA<pa.ArrowTypeError>()),
    );
    expect(() => table.groupBy('k').aggregate(['v']), throwsArgumentError);
  });
}
