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
        callFunction,
        CountOptions,
        DayOfWeekOptions,
        ExtractRegexOptions,
        ExtractRegexSpanOptions,
        FunctionOptions,
        JoinOptions,
        listFunctions,
        MatchSubstringOptions,
        NullOptions,
        PadOptions,
        ReplaceSliceOptions,
        ReplaceSubstringOptions,
        RoundTemporalOptions,
        ScalarAggregateOptions,
        SliceOptions,
        SplitOptions,
        SplitPatternOptions,
        StrftimeOptions,
        StrptimeOptions,
        TrimOptions,
        Utf8NormalizeOptions,
        VarianceOptions,
        WeekOptions,
        ZeroFillOptions;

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
// ------------------------------------------------------------ strings --

/// The length of each string or binary in bytes.
dynamic binaryLength(Object? strings) =>
    callFunction('binary_length', [strings]);

/// The number of code points of each string.
dynamic utf8Length(Object? strings) => callFunction('utf8_length', [strings]);

/// Whether each string is all ASCII.
dynamic stringIsAscii(Object? strings) =>
    callFunction('string_is_ascii', [strings]);

/// Each ASCII string reversed; non-ASCII input is an `ArrowInvalid`.
dynamic asciiReverse(Object? strings) =>
    callFunction('ascii_reverse', [strings]);

/// Each string with its code points reversed.
dynamic utf8Reverse(Object? strings) => callFunction('utf8_reverse', [strings]);

/// Each binary value with its bytes reversed.
dynamic binaryReverse(Object? strings) =>
    callFunction('binary_reverse', [strings]);

/// Whether each string is non-empty and all `alnum` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsAlnum(Object? strings) =>
    callFunction('ascii_is_alnum', [strings]);

/// Whether each string is non-empty and all `alpha` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsAlpha(Object? strings) =>
    callFunction('ascii_is_alpha', [strings]);

/// Whether each string is non-empty and all `decimal` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsDecimal(Object? strings) =>
    callFunction('ascii_is_decimal', [strings]);

/// Whether each string is non-empty and all `lower` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsLower(Object? strings) =>
    callFunction('ascii_is_lower', [strings]);

/// Whether each string is non-empty and all `printable` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsPrintable(Object? strings) =>
    callFunction('ascii_is_printable', [strings]);

/// Whether each string is non-empty and all `space` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsSpace(Object? strings) =>
    callFunction('ascii_is_space', [strings]);

/// Whether each string is non-empty and all `title` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsTitle(Object? strings) =>
    callFunction('ascii_is_title', [strings]);

/// Whether each string is non-empty and all `upper` in ASCII terms (`printable` allows the empty string).
dynamic asciiIsUpper(Object? strings) =>
    callFunction('ascii_is_upper', [strings]);

/// Whether each string is non-empty and all `alnum` by Unicode (`printable` allows the empty string).
dynamic utf8IsAlnum(Object? strings) =>
    callFunction('utf8_is_alnum', [strings]);

/// Whether each string is non-empty and all `alpha` by Unicode (`printable` allows the empty string).
dynamic utf8IsAlpha(Object? strings) =>
    callFunction('utf8_is_alpha', [strings]);

/// Whether each string is non-empty and all `decimal` by Unicode (`printable` allows the empty string).
dynamic utf8IsDecimal(Object? strings) =>
    callFunction('utf8_is_decimal', [strings]);

/// Whether each string is non-empty and all `digit` by Unicode (`printable` allows the empty string).
dynamic utf8IsDigit(Object? strings) =>
    callFunction('utf8_is_digit', [strings]);

/// Whether each string is non-empty and all `lower` by Unicode (`printable` allows the empty string).
dynamic utf8IsLower(Object? strings) =>
    callFunction('utf8_is_lower', [strings]);

/// Whether each string is non-empty and all `numeric` by Unicode (`printable` allows the empty string).
dynamic utf8IsNumeric(Object? strings) =>
    callFunction('utf8_is_numeric', [strings]);

/// Whether each string is non-empty and all `printable` by Unicode (`printable` allows the empty string).
dynamic utf8IsPrintable(Object? strings) =>
    callFunction('utf8_is_printable', [strings]);

/// Whether each string is non-empty and all `space` by Unicode (`printable` allows the empty string).
dynamic utf8IsSpace(Object? strings) =>
    callFunction('utf8_is_space', [strings]);

/// Whether each string is non-empty and all `title` by Unicode (`printable` allows the empty string).
dynamic utf8IsTitle(Object? strings) =>
    callFunction('utf8_is_title', [strings]);

/// Whether each string is non-empty and all `upper` by Unicode (`printable` allows the empty string).
dynamic utf8IsUpper(Object? strings) =>
    callFunction('utf8_is_upper', [strings]);

/// Each string in upper case, changing ASCII letters only.
dynamic asciiUpper(Object? strings) => callFunction('ascii_upper', [strings]);

/// Each string in upper case, by code point.
dynamic utf8Upper(Object? strings) => callFunction('utf8_upper', [strings]);

/// Each string in lower case, changing ASCII letters only.
dynamic asciiLower(Object? strings) => callFunction('ascii_lower', [strings]);

/// Each string in lower case, by code point.
dynamic utf8Lower(Object? strings) => callFunction('utf8_lower', [strings]);

/// Each string in swapcase case, changing ASCII letters only.
dynamic asciiSwapcase(Object? strings) =>
    callFunction('ascii_swapcase', [strings]);

/// Each string in swapcase case, by code point.
dynamic utf8Swapcase(Object? strings) =>
    callFunction('utf8_swapcase', [strings]);

/// Each string in capitalize case, changing ASCII letters only.
dynamic asciiCapitalize(Object? strings) =>
    callFunction('ascii_capitalize', [strings]);

/// Each string in capitalize case, by code point.
dynamic utf8Capitalize(Object? strings) =>
    callFunction('utf8_capitalize', [strings]);

/// Each string in title case, changing ASCII letters only.
dynamic asciiTitle(Object? strings) => callFunction('ascii_title', [strings]);

/// Each string in title case, by code point.
dynamic utf8Title(Object? strings) => callFunction('utf8_title', [strings]);

/// Each string with leading and trailing whitespace removed.
dynamic asciiTrimWhitespace(Object? strings) =>
    callFunction('ascii_trim_whitespace', [strings]);

/// Each string with leading whitespace removed.
dynamic asciiLtrimWhitespace(Object? strings) =>
    callFunction('ascii_ltrim_whitespace', [strings]);

/// Each string with trailing whitespace removed.
dynamic asciiRtrimWhitespace(Object? strings) =>
    callFunction('ascii_rtrim_whitespace', [strings]);

/// Each string with leading and trailing whitespace removed.
dynamic utf8TrimWhitespace(Object? strings) =>
    callFunction('utf8_trim_whitespace', [strings]);

/// Each string with leading whitespace removed.
dynamic utf8LtrimWhitespace(Object? strings) =>
    callFunction('utf8_ltrim_whitespace', [strings]);

/// Each string with trailing whitespace removed.
dynamic utf8RtrimWhitespace(Object? strings) =>
    callFunction('utf8_rtrim_whitespace', [strings]);

/// Each string with the characters of [characters] removed from the both ends.
dynamic asciiTrim(Object? strings, String characters) =>
    callFunction('ascii_trim', [strings], TrimOptions(characters));

/// Each string with the characters of [characters] removed from the start.
dynamic asciiLtrim(Object? strings, String characters) =>
    callFunction('ascii_ltrim', [strings], TrimOptions(characters));

/// Each string with the characters of [characters] removed from the end.
dynamic asciiRtrim(Object? strings, String characters) =>
    callFunction('ascii_rtrim', [strings], TrimOptions(characters));

/// Each string padded on both sides to [width] bytes with [padding].
dynamic asciiCenter(
  Object? strings,
  int width, {
  String padding = ' ',
  bool leanLeftOnOddPadding = true,
}) => callFunction(
  'ascii_center',
  [strings],
  PadOptions(
    width,
    padding: padding,
    leanLeftOnOddPadding: leanLeftOnOddPadding,
  ),
);

/// Each string padded on the left to [width] bytes with [padding].
dynamic asciiLpad(
  Object? strings,
  int width, {
  String padding = ' ',
  bool leanLeftOnOddPadding = true,
}) => callFunction(
  'ascii_lpad',
  [strings],
  PadOptions(
    width,
    padding: padding,
    leanLeftOnOddPadding: leanLeftOnOddPadding,
  ),
);

/// Each string padded on the right to [width] bytes with [padding].
dynamic asciiRpad(
  Object? strings,
  int width, {
  String padding = ' ',
  bool leanLeftOnOddPadding = true,
}) => callFunction(
  'ascii_rpad',
  [strings],
  PadOptions(
    width,
    padding: padding,
    leanLeftOnOddPadding: leanLeftOnOddPadding,
  ),
);

/// Each string split at runs of whitespace, at most [maxSplits] times
/// (from the end if [reverse]).
dynamic asciiSplitWhitespace(
  Object? strings, {
  int? maxSplits,
  bool reverse = false,
}) => callFunction('ascii_split_whitespace', [
  strings,
], SplitOptions(maxSplits: maxSplits, reverse: reverse));

/// Each string with the characters of [characters] removed from the both ends.
dynamic utf8Trim(Object? strings, String characters) =>
    callFunction('utf8_trim', [strings], TrimOptions(characters));

/// Each string with the characters of [characters] removed from the start.
dynamic utf8Ltrim(Object? strings, String characters) =>
    callFunction('utf8_ltrim', [strings], TrimOptions(characters));

/// Each string with the characters of [characters] removed from the end.
dynamic utf8Rtrim(Object? strings, String characters) =>
    callFunction('utf8_rtrim', [strings], TrimOptions(characters));

/// Each string padded on both sides to [width] code points with [padding].
dynamic utf8Center(
  Object? strings,
  int width, {
  String padding = ' ',
  bool leanLeftOnOddPadding = true,
}) => callFunction(
  'utf8_center',
  [strings],
  PadOptions(
    width,
    padding: padding,
    leanLeftOnOddPadding: leanLeftOnOddPadding,
  ),
);

/// Each string padded on the left to [width] code points with [padding].
dynamic utf8Lpad(
  Object? strings,
  int width, {
  String padding = ' ',
  bool leanLeftOnOddPadding = true,
}) => callFunction(
  'utf8_lpad',
  [strings],
  PadOptions(
    width,
    padding: padding,
    leanLeftOnOddPadding: leanLeftOnOddPadding,
  ),
);

/// Each string padded on the right to [width] code points with [padding].
dynamic utf8Rpad(
  Object? strings,
  int width, {
  String padding = ' ',
  bool leanLeftOnOddPadding = true,
}) => callFunction(
  'utf8_rpad',
  [strings],
  PadOptions(
    width,
    padding: padding,
    leanLeftOnOddPadding: leanLeftOnOddPadding,
  ),
);

/// Each string split at runs of whitespace, at most [maxSplits] times
/// (from the end if [reverse]).
dynamic utf8SplitWhitespace(
  Object? strings, {
  int? maxSplits,
  bool reverse = false,
}) => callFunction('utf8_split_whitespace', [
  strings,
], SplitOptions(maxSplits: maxSplits, reverse: reverse));

/// Each string left-padded with [padding] to [width] code points, after any
/// leading `+` or `-`.
dynamic utf8ZeroFill(Object? strings, int width, {String padding = '0'}) =>
    callFunction('utf8_zero_fill', [
      strings,
    ], ZeroFillOptions(width, padding: padding));

/// The code points `[start:stop:step]` of each string, as a Python slice.
dynamic utf8SliceCodeunits(
  Object? strings,
  int start, {
  int? stop,
  int step = 1,
}) => callFunction('utf8_slice_codeunits', [
  strings,
], SliceOptions(start, stop: stop, step: step));

/// The bytes `[start:stop:step]` of each binary value, as a Python slice.
dynamic binarySlice(Object? strings, int start, {int? stop, int step = 1}) =>
    callFunction('binary_slice', [
      strings,
    ], SliceOptions(start, stop: stop, step: step));

/// Each string with code points `[start:stop]` replaced by [replacement].
dynamic utf8ReplaceSlice(
  Object? strings,
  int start,
  int stop,
  String replacement,
) => callFunction('utf8_replace_slice', [
  strings,
], ReplaceSliceOptions(start, stop, replacement));

/// Each value with bytes `[start:stop]` replaced by [replacement].
dynamic binaryReplaceSlice(
  Object? strings,
  int start,
  int stop,
  String replacement,
) => callFunction('binary_replace_slice', [
  strings,
], ReplaceSliceOptions(start, stop, replacement));

/// Each string in Unicode normalization [form]: `'NFC'`, `'NFKC'`, `'NFD'`
/// or `'NFKD'`.
dynamic utf8Normalize(Object? strings, String form) =>
    callFunction('utf8_normalize', [strings], Utf8NormalizeOptions(form));

/// Each value repeated [numRepeats] times (an integer or integer array).
dynamic binaryRepeat(Object? strings, Object? numRepeats) =>
    callFunction('binary_repeat', [strings, numRepeats]);

/// The items of each list joined by [separator]; null if any item is.
dynamic binaryJoin(Object? strings, Object? separator) =>
    callFunction('binary_join', [strings, separator]);

/// The values of each row of [strings] joined by the last argument, the
/// separator; [nullHandling] is `'emit_null'`, `'skip'` or `'replace'`.
dynamic binaryJoinElementWise(
  List<Object?> strings, {
  String nullHandling = 'emit_null',
  String nullReplacement = '',
}) => callFunction(
  'binary_join_element_wise',
  strings,
  JoinOptions(nullHandling: nullHandling, nullReplacement: nullReplacement),
);

/// Whether each value contains [pattern].
dynamic matchSubstring(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('match_substring', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// Whether each value contains a match of the RE2 [pattern].
dynamic matchSubstringRegex(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('match_substring_regex', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// Whether each value matches the SQL LIKE [pattern] (`%`, `_`, `\\` escapes).
dynamic matchLike(Object? strings, String pattern, {bool ignoreCase = false}) =>
    callFunction('match_like', [
      strings,
    ], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// Whether each value starts with [pattern].
dynamic startsWith(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('starts_with', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// Whether each value ends with [pattern].
dynamic endsWith(Object? strings, String pattern, {bool ignoreCase = false}) =>
    callFunction('ends_with', [
      strings,
    ], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// The byte index of the first [pattern] in each value, or -1.
dynamic findSubstring(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('find_substring', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// The byte index of the first match of the RE2 [pattern], or -1.
dynamic findSubstringRegex(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('find_substring_regex', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// The number of non-overlapping [pattern]s in each value.
dynamic countSubstring(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('count_substring', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// The number of non-overlapping matches of the RE2 [pattern].
dynamic countSubstringRegex(
  Object? strings,
  String pattern, {
  bool ignoreCase = false,
}) => callFunction('count_substring_regex', [
  strings,
], MatchSubstringOptions(pattern, ignoreCase: ignoreCase));

/// Each value with [pattern] replaced by [replacement], at most
/// [maxReplacements] times.
dynamic replaceSubstring(
  Object? strings,
  String pattern,
  String replacement, {
  int? maxReplacements,
}) => callFunction(
  'replace_substring',
  [strings],
  ReplaceSubstringOptions(
    pattern,
    replacement,
    maxReplacements: maxReplacements,
  ),
);

/// Each value with matches of the RE2 [pattern] replaced by [replacement]
/// (`\\0` to `\\9` insert groups), at most [maxReplacements] times.
dynamic replaceSubstringRegex(
  Object? strings,
  String pattern,
  String replacement, {
  int? maxReplacements,
}) => callFunction(
  'replace_substring_regex',
  [strings],
  ReplaceSubstringOptions(
    pattern,
    replacement,
    maxReplacements: maxReplacements,
  ),
);

/// Each value split at [pattern], at most [maxSplits] times.
dynamic splitPattern(
  Object? strings,
  String pattern, {
  int? maxSplits,
  bool reverse = false,
}) => callFunction('split_pattern', [
  strings,
], SplitPatternOptions(pattern, maxSplits: maxSplits, reverse: reverse));

/// Each value split at matches of the RE2 [pattern].
dynamic splitPatternRegex(
  Object? strings,
  String pattern, {
  int? maxSplits,
  bool reverse = false,
}) => callFunction('split_pattern_regex', [
  strings,
], SplitPatternOptions(pattern, maxSplits: maxSplits, reverse: reverse));

/// A struct of the named groups of the RE2 [pattern] in each value; null
/// where it does not match.
dynamic extractRegex(Object? strings, String pattern) =>
    callFunction('extract_regex', [strings], ExtractRegexOptions(pattern));

/// As [extractRegex], with the byte offset and length of each group.
dynamic extractRegexSpan(Object? strings, String pattern) => callFunction(
  'extract_regex_span',
  [strings],
  ExtractRegexSpanOptions(pattern),
);
