/// Compute functions, as PyArrow's `pyarrow.compute`. Import with a prefix:
///
/// ```dart
/// import 'package:dartarrow/arrow.dart' as pa;
/// import 'package:dartarrow/compute.dart' as pc;
///
/// final prices = pa.array([10, null, 30]);
/// pc.add(prices, 1);                     // [11, null, 31]
/// pc.sum(prices).asDart();               // 40
/// table.filter(pc.greater(table.column('price'), 10));
/// ```
///
/// Arguments are an `Array`, `ChunkedArray` or `Scalar`; a Dart list is
/// converted to an array and any other value to a scalar, which is repeated
/// for every row. Mixed types are promoted as in Arrow: a Dart `int` is an
/// int64 and a `double` a float64, so give a typed `pa.scalar` to keep
/// narrower columns narrow.
///
/// Element-wise functions return `dynamic` because the result follows the
/// arguments, as in PyArrow: a `Scalar` for scalars only, a `ChunkedArray` if
/// any argument is chunked, and an `Array` otherwise. A null argument gives a
/// null result except in the Kleene functions. Aggregates return a `Scalar`.
///
/// Unsupported type combinations raise `ArrowNotImplementedError`; overflow
/// in the `...Checked` functions and integer division by zero `ArrowInvalid`.
library dartarrow_compute;

import 'src/core.dart';

export 'src/core.dart'
    show
        CountOptions,
        FunctionOptions,
        NullOptions,
        ScalarAggregateOptions,
        VarianceOptions,
        callFunction,
        listFunctions;

/// [left] + [right]; integers wrap on overflow.
dynamic add(Object? left, Object? right) => callFunction('add', [left, right]);

/// [add] raising `ArrowInvalid` on integer overflow.
dynamic addChecked(Object? left, Object? right) =>
    callFunction('add_checked', [left, right]);

/// [left] - [right]; integers wrap on overflow. Two dates, times or
/// timestamps give a duration.
dynamic subtract(Object? left, Object? right) =>
    callFunction('subtract', [left, right]);

/// [subtract] raising `ArrowInvalid` on integer overflow.
dynamic subtractChecked(Object? left, Object? right) =>
    callFunction('subtract_checked', [left, right]);

/// [left] * [right]; integers wrap on overflow.
dynamic multiply(Object? left, Object? right) =>
    callFunction('multiply', [left, right]);

/// [multiply] raising `ArrowInvalid` on integer overflow.
dynamic multiplyChecked(Object? left, Object? right) =>
    callFunction('multiply_checked', [left, right]);

/// [left] / [right]. Integers truncate toward zero and raise `ArrowInvalid`
/// when divided by zero; floats give an infinity or NaN.
dynamic divide(Object? left, Object? right) =>
    callFunction('divide', [left, right]);

/// [divide] raising `ArrowInvalid` on overflow and any division by zero.
dynamic divideChecked(Object? left, Object? right) =>
    callFunction('divide_checked', [left, right]);

/// -[x]; integers wrap on overflow.
dynamic negate(Object? x) => callFunction('negate', [x]);

/// [negate] raising `ArrowInvalid` on integer overflow.
dynamic negateChecked(Object? x) => callFunction('negate_checked', [x]);

/// The absolute value of [x]; integers wrap on overflow.
dynamic abs(Object? x) => callFunction('abs', [x]);

/// [abs] raising `ArrowInvalid` on integer overflow.
dynamic absChecked(Object? x) => callFunction('abs_checked', [x]);

/// -1, 0 or 1 by the sign of [x]; NaN for NaN.
dynamic sign(Object? x) => callFunction('sign', [x]);

/// [left] == [right] per row. NaN equals nothing.
dynamic equal(Object? left, Object? right) =>
    callFunction('equal', [left, right]);

/// [left] != [right] per row.
dynamic notEqual(Object? left, Object? right) =>
    callFunction('not_equal', [left, right]);

/// [left] < [right] per row. Strings compare by code point.
dynamic less(Object? left, Object? right) =>
    callFunction('less', [left, right]);

/// [left] <= [right] per row.
dynamic lessEqual(Object? left, Object? right) =>
    callFunction('less_equal', [left, right]);

/// [left] > [right] per row.
dynamic greater(Object? left, Object? right) =>
    callFunction('greater', [left, right]);

/// [left] >= [right] per row.
dynamic greaterEqual(Object? left, Object? right) =>
    callFunction('greater_equal', [left, right]);

/// Logical and, null if either side is (PyArrow's `and_`).
dynamic and(Object? left, Object? right) => callFunction('and', [left, right]);

/// Logical and, where false and null is false.
dynamic andKleene(Object? left, Object? right) =>
    callFunction('and_kleene', [left, right]);

/// Logical or, null if either side is (PyArrow's `or_`).
dynamic or(Object? left, Object? right) => callFunction('or', [left, right]);

/// Logical or, where true or null is true.
dynamic orKleene(Object? left, Object? right) =>
    callFunction('or_kleene', [left, right]);

/// Exclusive or.
dynamic xor(Object? left, Object? right) => callFunction('xor', [left, right]);

/// [left] and not [right].
dynamic andNot(Object? left, Object? right) =>
    callFunction('and_not', [left, right]);

/// [left] and not [right] with the null rules of [andKleene].
dynamic andNotKleene(Object? left, Object? right) =>
    callFunction('and_not_kleene', [left, right]);

/// Logical not.
dynamic invert(Object? x) => callFunction('invert', [x]);

/// Whether each value is null, counting NaN with [nanIsNull].
dynamic isNull(Object? x, {bool nanIsNull = false}) =>
    callFunction('is_null', [x], NullOptions(nanIsNull: nanIsNull));

/// Whether each value is not null.
dynamic isValid(Object? x) => callFunction('is_valid', [x]);

/// Whether each value is NaN.
dynamic isNan(Object? x) => callFunction('is_nan', [x]);

Scalar _aggregate(String name, Object? x, FunctionOptions options) =>
    callFunction(name, [x], options) as Scalar;

ScalarAggregateOptions _scalar(bool skipNulls, int minCount) =>
    ScalarAggregateOptions(skipNulls: skipNulls, minCount: minCount);

/// The sum of [x] as int64, uint64, double or a decimal. Integers wrap.
Scalar sum(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('sum', x, _scalar(skipNulls, minCount));

/// The product of [x], typed as [sum] (decimals keep their type).
Scalar product(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('product', x, _scalar(skipNulls, minCount));

/// The mean of [x] as a double, or a decimal rounded to the input's scale.
Scalar mean(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('mean', x, _scalar(skipNulls, minCount));

/// The smallest value of [x], ignoring NaN.
Scalar min(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('min', x, _scalar(skipNulls, minCount));

/// The largest value of [x], ignoring NaN.
Scalar max(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('max', x, _scalar(skipNulls, minCount));

/// [min] and [max] of [x] as a struct scalar with fields `min` and `max`.
Scalar minMax(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('min_max', x, _scalar(skipNulls, minCount));

/// The number of values of [x]; [mode] is `'only_valid'`, `'only_null'` or
/// `'all'`.
Scalar count(Object? x, {String mode = 'only_valid'}) =>
    _aggregate('count', x, CountOptions(mode: mode));

/// The number of distinct values of [x], with the [mode]s of [count].
Scalar countDistinct(Object? x, {String mode = 'only_valid'}) =>
    _aggregate('count_distinct', x, CountOptions(mode: mode));

/// Whether any boolean of [x] is true.
Scalar any(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('any', x, _scalar(skipNulls, minCount));

/// Whether all booleans of [x] are true.
Scalar all(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('all', x, _scalar(skipNulls, minCount));

/// The first value of [x], or the first valid one with [skipNulls].
Scalar first(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('first', x, _scalar(skipNulls, minCount));

/// The last value of [x], or the last valid one with [skipNulls].
Scalar last(Object? x, {bool skipNulls = true, int minCount = 1}) =>
    _aggregate('last', x, _scalar(skipNulls, minCount));

/// The variance of [x], dividing by the count minus [ddof].
Scalar variance(
  Object? x, {
  int ddof = 0,
  bool skipNulls = true,
  int minCount = 0,
}) => _aggregate(
  'variance',
  x,
  VarianceOptions(ddof: ddof, skipNulls: skipNulls, minCount: minCount),
);

/// The square root of the [variance] of [x].
Scalar stddev(
  Object? x, {
  int ddof = 0,
  bool skipNulls = true,
  int minCount = 0,
}) => _aggregate(
  'stddev',
  x,
  VarianceOptions(ddof: ddof, skipNulls: skipNulls, minCount: minCount),
);
