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
        AssumeTimezoneOptions,
        CountOptions,
        DayOfWeekOptions,
        FunctionOptions,
        NullOptions,
        RoundTemporalOptions,
        ScalarAggregateOptions,
        StrftimeOptions,
        StrptimeOptions,
        VarianceOptions,
        WeekOptions,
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

// ---------------------------------------------------------- temporal --
//
// Dates and timestamps with a time zone are converted to local time first.

dynamic _temporal(String name, Object? x, [FunctionOptions? options]) =>
    callFunction(name, [x], options);

/// The year of each date or timestamp.
dynamic year(Object? x) => _temporal('year', x);

/// The US epidemiological year (weeks start on Sunday).
dynamic usYear(Object? x) => _temporal('us_year', x);

/// The ISO 8601 week-numbering year.
dynamic isoYear(Object? x) => _temporal('iso_year', x);

/// The quarter, 1 to 4.
dynamic quarter(Object? x) => _temporal('quarter', x);

/// The month, January = 1.
dynamic month(Object? x) => _temporal('month', x);

/// The week of the year, numbered as the options say.
dynamic week(
  Object? x, {
  bool weekStartsMonday = true,
  bool countFromZero = false,
  bool firstWeekIsFullyInYear = false,
}) => _temporal(
  'week',
  x,
  WeekOptions(
    weekStartsMonday: weekStartsMonday,
    countFromZero: countFromZero,
    firstWeekIsFullyInYear: firstWeekIsFullyInYear,
  ),
);

/// The ISO 8601 week of the year, 1 to 53.
dynamic isoWeek(Object? x) => _temporal('iso_week', x);

/// The US week of the year (weeks start on Sunday), 1 to 53.
dynamic usWeek(Object? x) => _temporal('us_week', x);

/// The day of the month.
dynamic day(Object? x) => _temporal('day', x);

/// The day of the week: [weekStart] (Monday = 1 ... Sunday = 7) is 0, or 1
/// without [countFromZero].
dynamic dayOfWeek(Object? x, {bool countFromZero = true, int weekStart = 1}) =>
    _temporal(
      'day_of_week',
      x,
      DayOfWeekOptions(countFromZero: countFromZero, weekStart: weekStart),
    );

/// The day of the year, January 1 = 1.
dynamic dayOfYear(Object? x) => _temporal('day_of_year', x);

/// The hour of each time or timestamp.
dynamic hour(Object? x) => _temporal('hour', x);

/// The minute.
dynamic minute(Object? x) => _temporal('minute', x);

/// The second.
dynamic second(Object? x) => _temporal('second', x);

/// Milliseconds since the last full second.
dynamic millisecond(Object? x) => _temporal('millisecond', x);

/// Microseconds since the last full millisecond.
dynamic microsecond(Object? x) => _temporal('microsecond', x);

/// Nanoseconds since the last full microsecond.
dynamic nanosecond(Object? x) => _temporal('nanosecond', x);

/// The fraction of a second since the last full second, as a double.
dynamic subsecond(Object? x) => _temporal('subsecond', x);

/// A struct of `iso_year`, `iso_week` and `iso_day_of_week` (Monday = 1).
dynamic isoCalendar(Object? x) => _temporal('iso_calendar', x);

/// A struct of `year`, `month` and `day`.
dynamic yearMonthDay(Object? x) => _temporal('year_month_day', x);

/// Whether the year is a leap year.
dynamic isLeapYear(Object? x) => _temporal('is_leap_year', x);

/// Whether a zoned timestamp is in daylight saving time.
dynamic isDst(Object? x) => _temporal('is_dst', x);

/// A zoned timestamp's local wall-clock time, without a zone.
dynamic localTimestamp(Object? x) => _temporal('local_timestamp', x);

/// Reads naive timestamps as local times of [timezone]. [ambiguous] and
/// [nonexistent] local times are `'raise'`, `'earliest'` or `'latest'`.
dynamic assumeTimezone(
  Object? x,
  String timezone, {
  String ambiguous = 'raise',
  String nonexistent = 'raise',
}) => _temporal(
  'assume_timezone',
  x,
  AssumeTimezoneOptions(
    timezone,
    ambiguous: ambiguous,
    nonexistent: nonexistent,
  ),
);

/// Formats temporal values with a C `strftime` [format]; only the `C`
/// [locale] exists.
dynamic strftime(
  Object? x, {
  String format = '%Y-%m-%dT%H:%M:%S',
  String locale = 'C',
}) => _temporal('strftime', x, StrftimeOptions(format: format, locale: locale));

/// Parses strings with a C `strptime` [format] into timestamps of [unit];
/// a string that does not parse is `ArrowInvalid`, or null with
/// [errorIsNull].
dynamic strptime(
  Object? x, {
  required String format,
  required Object unit,
  bool errorIsNull = false,
}) => _temporal(
  'strptime',
  x,
  StrptimeOptions(format, unit, errorIsNull: errorIsNull),
);

RoundTemporalOptions _round(
  int multiple,
  String unit,
  bool weekStartsMonday,
  bool ceilIsStrictlyGreater,
  bool calendarBasedOrigin,
) => RoundTemporalOptions(
  multiple: multiple,
  unit: unit,
  weekStartsMonday: weekStartsMonday,
  ceilIsStrictlyGreater: ceilIsStrictlyGreater,
  calendarBasedOrigin: calendarBasedOrigin,
);

/// Rounds down to a [multiple] of [unit] (`'nanosecond'` ... `'year'`).
dynamic floorTemporal(
  Object? x, {
  int multiple = 1,
  String unit = 'day',
  bool weekStartsMonday = true,
  bool ceilIsStrictlyGreater = false,
  bool calendarBasedOrigin = false,
}) => _temporal(
  'floor_temporal',
  x,
  _round(
    multiple,
    unit,
    weekStartsMonday,
    ceilIsStrictlyGreater,
    calendarBasedOrigin,
  ),
);

/// Rounds up to a [multiple] of [unit].
dynamic ceilTemporal(
  Object? x, {
  int multiple = 1,
  String unit = 'day',
  bool weekStartsMonday = true,
  bool ceilIsStrictlyGreater = false,
  bool calendarBasedOrigin = false,
}) => _temporal(
  'ceil_temporal',
  x,
  _round(
    multiple,
    unit,
    weekStartsMonday,
    ceilIsStrictlyGreater,
    calendarBasedOrigin,
  ),
);

/// Rounds to the nearest [multiple] of [unit]; ties round up.
dynamic roundTemporal(
  Object? x, {
  int multiple = 1,
  String unit = 'day',
  bool weekStartsMonday = true,
  bool ceilIsStrictlyGreater = false,
  bool calendarBasedOrigin = false,
}) => _temporal(
  'round_temporal',
  x,
  _round(
    multiple,
    unit,
    weekStartsMonday,
    ceilIsStrictlyGreater,
    calendarBasedOrigin,
  ),
);

/// Year boundaries crossed from [start] to [end].
dynamic yearsBetween(Object? start, Object? end) =>
    callFunction('years_between', [start, end]);

/// Quarter boundaries crossed from [start] to [end].
dynamic quartersBetween(Object? start, Object? end) =>
    callFunction('quarters_between', [start, end]);

/// Week boundaries crossed from [start] to [end], weeks starting on
/// [weekStart] (Monday = 1).
dynamic weeksBetween(
  Object? start,
  Object? end, {
  bool countFromZero = true,
  int weekStart = 1,
}) => callFunction('weeks_between', [
  start,
  end,
], DayOfWeekOptions(countFromZero: countFromZero, weekStart: weekStart));

/// Day boundaries crossed from [start] to [end].
dynamic daysBetween(Object? start, Object? end) =>
    callFunction('days_between', [start, end]);

/// Hour boundaries crossed from [start] to [end].
dynamic hoursBetween(Object? start, Object? end) =>
    callFunction('hours_between', [start, end]);

/// Minute boundaries crossed from [start] to [end].
dynamic minutesBetween(Object? start, Object? end) =>
    callFunction('minutes_between', [start, end]);

/// Second boundaries crossed from [start] to [end].
dynamic secondsBetween(Object? start, Object? end) =>
    callFunction('seconds_between', [start, end]);

/// Millisecond boundaries crossed from [start] to [end].
dynamic millisecondsBetween(Object? start, Object? end) =>
    callFunction('milliseconds_between', [start, end]);

/// Microsecond boundaries crossed from [start] to [end].
dynamic microsecondsBetween(Object? start, Object? end) =>
    callFunction('microseconds_between', [start, end]);

/// Nanosecond boundaries crossed from [start] to [end].
dynamic nanosecondsBetween(Object? start, Object? end) =>
    callFunction('nanoseconds_between', [start, end]);

/// Months between [start] and [end] as a month interval.
dynamic monthIntervalBetween(Object? start, Object? end) =>
    callFunction('month_interval_between', [start, end]);

/// Months, days and nanoseconds between [start] and [end].
dynamic monthDayNanoIntervalBetween(Object? start, Object? end) =>
    callFunction('month_day_nano_interval_between', [start, end]);

/// Days and milliseconds between [start] and [end].
dynamic dayTimeIntervalBetween(Object? start, Object? end) =>
    callFunction('day_time_interval_between', [start, end]);
