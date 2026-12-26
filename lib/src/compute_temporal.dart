part of 'core.dart';

// Temporal compute functions: component extraction, `*_between`
// differences, time-zone conversion and calendar rounding. Arrow computes
// them with Howard Hinnant's date library, whose 32-bit day counts and
// 16-bit years wrap far outside ±32767 years; the helpers below reproduce
// that arithmetic so that results match bit for bit. Formatting and parsing
// are in compute_temporal_format.dart.

/// PyArrow's `DayOfWeekOptions`: days are numbered from [weekStart]
/// (Monday=1 ... Sunday=7), starting at 0 with [countFromZero], else at 1.
final class DayOfWeekOptions extends FunctionOptions {
  const DayOfWeekOptions({this.countFromZero = true, this.weekStart = 1});
  final bool countFromZero;
  final int weekStart;
}

/// PyArrow's `WeekOptions` of `week`.
final class WeekOptions extends FunctionOptions {
  const WeekOptions({
    this.weekStartsMonday = true,
    this.countFromZero = false,
    this.firstWeekIsFullyInYear = false,
  });
  final bool weekStartsMonday;
  final bool countFromZero;
  final bool firstWeekIsFullyInYear;
}

/// PyArrow's `AssumeTimezoneOptions`: [ambiguous] and [nonexistent] local
/// times are `'raise'`, `'earliest'` or `'latest'`.
final class AssumeTimezoneOptions extends FunctionOptions {
  AssumeTimezoneOptions(
    this.timezone, {
    this.ambiguous = 'raise',
    this.nonexistent = 'raise',
  }) {
    if (!_choices.contains(ambiguous)) {
      throw ArgumentError(
        '"$ambiguous" is not a valid \'ambiguous\' timestamp handling',
      );
    }
    if (!_choices.contains(nonexistent)) {
      throw ArgumentError(
        '"$nonexistent" is not a valid \'nonexistent\' timestamp handling',
      );
    }
  }
  static const _choices = ['raise', 'earliest', 'latest'];
  final String timezone;
  final String ambiguous;
  final String nonexistent;
}

/// PyArrow's `StrftimeOptions`. Only the `C` locale is available.
final class StrftimeOptions extends FunctionOptions {
  const StrftimeOptions({this.format = '%Y-%m-%dT%H:%M:%S', this.locale = 'C'});
  final String format;
  final String locale;
}

/// PyArrow's `StrptimeOptions`: [unit] is a `TimeUnit` or `'s'`, `'ms'`,
/// `'us'`, `'ns'`.
final class StrptimeOptions extends FunctionOptions {
  StrptimeOptions(this.format, Object unit, {this.errorIsNull = false})
    : unit = _strptimeUnit(unit);
  final String format;
  final TimeUnit unit;
  final bool errorIsNull;
}

TimeUnit _strptimeUnit(Object unit) {
  try {
    return _timeUnit(unit);
  } on Object {
    throw ArgumentError('"$unit" is not a valid time unit');
  }
}

/// PyArrow's `RoundTemporalOptions`; [unit] is one of `'nanosecond'`,
/// `'microsecond'`, `'millisecond'`, `'second'`, `'minute'`, `'hour'`,
/// `'day'`, `'week'`, `'month'`, `'quarter'`, `'year'`.
final class RoundTemporalOptions extends FunctionOptions {
  RoundTemporalOptions({
    this.multiple = 1,
    this.unit = 'day',
    this.weekStartsMonday = true,
    this.ceilIsStrictlyGreater = false,
    this.calendarBasedOrigin = false,
  }) {
    if (!_calendarUnits.contains(unit)) {
      throw ArgumentError('"$unit" is not a valid Calendar unit');
    }
    if (multiple != multiple.toSigned(32)) {
      throw ArrowInvalid('value too large to convert to int');
    }
  }
  final int multiple;
  final String unit;
  final bool weekStartsMonday;
  final bool ceilIsStrictlyGreater;
  final bool calendarBasedOrigin;
}

const _calendarUnits = [
  'nanosecond', 'microsecond', 'millisecond', 'second', 'minute', 'hour', //
  'day', 'week', 'month', 'quarter', 'year',
];

// ------------------------------------------------ C++ integer widths --

int _i32(int v) => v.toSigned(32);
int _u32(int v) => v.toUnsigned(32);

/// C++ `%` (truncated remainder).
int _rem(int a, int b) => a.remainder(b);

/// date's `year_month_day::from_days`: (16-bit year, month, day).
(int, int, int) _ymdOf(int dp) {
  final z = _i32(dp + 719468);
  final era = _i32(z >= 0 ? z : z - 146096) ~/ 146097;
  final doe = _u32(z - era * 146097);
  final yoe = _u32(doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
  final y = _i32(yoe + era * 400);
  final doy = _u32(doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100));
  final mp = _u32(5 * doy + 2) ~/ 153;
  final d = _u32(doy - _u32(153 * mp + 2) ~/ 5 + 1);
  final m = mp < 10 ? mp + 3 : _u32(mp - 9);
  return ((y + (m <= 2 ? 1 : 0)).toSigned(16), m & 255, d & 255);
}

/// date's `year_month_day::to_days`.
int _daysOfYmd(int y, int m, int d) {
  final yy = y - (m <= 2 ? 1 : 0);
  final era = (yy >= 0 ? yy : yy - 399) ~/ 400;
  final yoe = _u32(yy - era * 400);
  final doy = _u32((153 * (m > 2 ? m - 3 : m + 9) + 2) ~/ 5 + d - 1);
  final doe = _u32(yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy);
  return _i32(era * 146097 + _i32(doe) - 719468);
}

bool _isLeap(int y) => y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);

int _lastDay(int y, int m) {
  const lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  return (m != 2 || !_isLeap(y)) && m >= 1 && m <= 12 ? lengths[m - 1] : 29;
}

/// Weekday of a day count, Sunday = 0.
int _weekdayOf(int z) {
  final u = _u32(z);
  return z >= -4 ? _u32(u + 4) % 7 : u % 7;
}

/// date's `weekday - weekday`, in 0..6.
int _weekdayDiff(int x, int y) {
  final d = x - y;
  return d - (d >= 0 ? d : d - 6) ~/ 7 * 7;
}

/// Days of `y/m/wd[last]`.
int _lastWeekday(int y, int m, int wd) {
  final d = _daysOfYmd(y, m, _lastDay(y, m));
  return _i32(d - _weekdayDiff(_weekdayOf(d), wd));
}

/// Days of `y/m/wd[1]`.
int _firstWeekday(int y, int m, int wd) {
  final d = _daysOfYmd(y, m, 1);
  return _i32(d + _weekdayDiff(wd, _weekdayOf(d)));
}

/// `ymd + months{n}`: (year, month).
(int, int) _addMonths(int y, int m, int n) {
  var i = _i32(m - 1 + n);
  final dy = (i >= 0 ? i : i - 11) ~/ 12;
  i = i - dy * 12 + 1;
  return ((y + dy).toSigned(16), i & 255);
}

// ------------------------------------------------------ durations --

const _nsPerDay = 86400000000000;
const _nsPerWeek = 7 * _nsPerDay;

/// Nanoseconds per tick of a temporal type's counter.
int _periodOf(DataType t) => switch (t) {
  DateType(:final unit) => unit == DateUnit.day ? _nsPerDay : 1000000,
  TimeType(:final unit) ||
  TimestampType(:final unit) ||
  DurationType(:final unit) => switch (unit) {
    TimeUnit.second => 1000000000,
    TimeUnit.millisecond => 1000000,
    TimeUnit.microsecond => 1000,
    TimeUnit.nanosecond => 1,
  },
  _ => throw StateError('Not temporal: $t'),
};

/// Whether a chrono duration of [period] has a 32-bit count (days, weeks).
bool _narrow(int period) => period >= _nsPerDay;

/// `duration_cast` of [d] ticks of period [from] to period [to].
int _cast(int d, int from, int to) {
  final v = to <= from ? d * (from ~/ to) : d ~/ (to ~/ from);
  return _narrow(to) ? _i32(v) : v;
}

/// `floor<To>` of [d] ticks of period [from] to period [to].
int _floor(int d, int from, int to) {
  if (to <= from) return _cast(d, from, to);
  final r = to ~/ from;
  var q = d ~/ r;
  if (_narrow(to)) q = _i32(q);
  if (q * r > d) q = _narrow(to) ? _i32(q - 1) : q - 1;
  return q;
}

/// The finer of two periods: the one chrono computes mixed results in.
int _common(int a, int b) => a < b ? a : b;

// --------------------------------------------------------- zones --

/// A stretch of time with one UTC offset, in UTC seconds.
final class _ZoneSpan {
  const _ZoneSpan(this.start, this.end, this.offset, this.dst, this.abbr);
  final int start;
  final int end;
  final int offset;
  final bool dst;
  final String abbr;
}

const _spanMax = 0x7fffffffffffffff;
const _spanMin = -0x8000000000000000;

/// Looks up spans of a zone, keeping the last one for neighbouring values.
final class _ZoneLookup {
  _ZoneLookup(this.zone);
  final _Zone zone;
  _ZoneSpan? _last;

  _ZoneSpan at(int seconds) {
    final last = _last;
    if (last != null && seconds >= last.start && seconds < last.end) {
      return last;
    }
    return _last = _load(seconds);
  }

  _ZoneSpan _load(int seconds) {
    final fixed = zone._fixed;
    if (fixed != null) {
      final minutes = fixed.abs() ~/ 60;
      return _ZoneSpan(
        _spanMin,
        _spanMax,
        fixed,
        false,
        '${fixed < 0 ? '-' : '+'}${_pad(minutes ~/ 60, 2)}${_pad(minutes % 60, 2)}',
      );
    }
    const clamp = 8640000000000;
    final s = seconds.clamp(-clamp, clamp);
    final info = zone._location!.lookupTimeZone(s * 1000);
    return _ZoneSpan(
      info.start <= -8640000000000000 ? _spanMin : info.start ~/ 1000,
      info.end >= 8640000000000000 ? _spanMax : info.end ~/ 1000,
      info.timeZone.offset.inSeconds,
      info.timeZone.isDst,
      info.timeZone.abbreviation,
    );
  }

  /// The spans whose wall clock shows local second [local]: one, two
  /// (ambiguous) or none (nonexistent; then the transition instant).
  (List<_ZoneSpan>, int) localSpans(int local) {
    final current = at(local);
    final spans = [
      if (current.start != _spanMin) _load(current.start - 1),
      current,
      if (current.end != _spanMax) _load(current.end),
    ];
    final found = [
      for (final span in spans)
        if ((span.start == _spanMin || local - span.offset >= span.start) &&
            (span.end == _spanMax || local - span.offset < span.end))
          span,
    ];
    var transition = 0;
    if (found.isEmpty) {
      for (var i = 0; i + 1 < spans.length; i++) {
        if (local - spans[i].offset >= spans[i].end &&
            local - spans[i + 1].offset < spans[i + 1].start) {
          transition = spans[i + 1].start;
        }
      }
    }
    return (found, transition);
  }
}

/// Converts a temporal type's counters to and from local wall-clock time,
/// as Arrow's `NonZonedLocalizer`/`ZonedLocalizer`.
final class _Localizer {
  _Localizer(DataType type)
    : period = _periodOf(type),
      _zone = switch (_zoneOf(_zoneNameOf(type))) {
        final _Zone zone => _ZoneLookup(zone),
        null => null,
      };
  final int period;
  final _ZoneLookup? _zone;

  bool get zoned => _zone != null;
  int get _perSecond => 1000000000 ~/ period;

  /// The local counter of a UTC counter [t].
  int local(int t) {
    final zone = _zone;
    if (zone == null) return t;
    final perSecond = _perSecond;
    return t + zone.at(_floor(t, period, 1000000000)).offset * perSecond;
  }

  /// `ConvertDays`: a round trip through year/month/day when zoned.
  int days(int d) {
    if (_zone == null) return d;
    final (y, m, day) = _ymdOf(d);
    return _daysOfYmd(y, m, day);
  }

  /// `ConvertLocalToSys`: the UTC counter of local counter [l].
  int toSys(int l) {
    final zone = _zone;
    if (zone == null) return l;
    final (spans, _) = zone.localSpans(_floor(l, period, 1000000000));
    if (spans.length == 1) return l - spans[0].offset * _perSecond;
    throw ArrowInvalid(
      spans.isEmpty ? 'Local time does not exist' : 'Local time is ambiguous',
    );
  }

  int floorDays(int t) => _floor(local(t), period, _nsPerDay);

  (int, int, int) ymd(int t) => _ymdOf(floorDays(t));
}

// ------------------------------------------------------ registry --

bool _isDateOrTimestamp(DataType t) => t is DateType || t is TimestampType;
bool _isTimeOrTimestamp(DataType t) => t is TimeType || t is TimestampType;
bool _isDateTimeOrTimestamp(DataType t) =>
    t is DateType || t is TimeType || t is TimestampType;
bool _isRoundable(DataType t) => _isDateTimeOrTimestamp(t) || t is DurationType;

/// The options of [name] of class [O], or [fallback] when none are given.
O _optionsOf<O extends FunctionOptions>(
  String name,
  FunctionOptions? options,
  O fallback,
) => switch (options) {
  null => fallback,
  final O value => value,
  _ => throw ArrowTypeError(
    "Function '$name' expects ${fallback.runtimeType}, got "
    '${options.runtimeType}',
  ),
};

/// A unary temporal function: [accepts] picks the input types, [outType]
/// gives the result type and [kernel] fills it from a non-empty array. An
/// empty input skips the kernel, as Arrow does.
_ComputeFunction _temporalUnary(
  String name,
  bool Function(DataType) accepts,
  DataType Function(DataType, FunctionOptions?) outType,
  Array Function(Array, Uint8List?, FunctionOptions?) kernel,
) =>
    (args, options) => _elementwise(name, 1, (ops, n) {
      final input = ops[0].array;
      final type = input.type;
      if (!accepts(type)) throw _noKernel(name, [type]);
      final out = outType(type, options);
      if (n == 0) return _nullArray(out, 0);
      return kernel(input, _jointValidity(ops, n), options);
    })(args, null);

/// A unary function giving one int64 per value.
_ComputeFunction _intUnary(
  String name,
  bool Function(DataType) accepts,
  int Function(int) Function(DataType, FunctionOptions?) prepare,
) => _temporalUnary(name, accepts, (_, _) => int64(), (input, valid, opts) {
  final at = prepare(input.type, opts);
  final values = _int64s(input);
  final out = Int64List(values.length);
  for (var i = 0; i < out.length; i++) {
    if (valid == null || _bitAt(valid, i)) out[i] = at(values[i]);
  }
  return _fromInt64s(int64(), out, valid);
});

DayOfWeekOptions _dayOfWeekOptions(String name, FunctionOptions? options) {
  final o = _optionsOf(name, options, const DayOfWeekOptions());
  if (o.weekStart < 1 || o.weekStart > 7) {
    throw ArrowInvalid(
      'week_start must follow ISO convention (Monday=1, Sunday=7). '
      'Got week_start=${o.weekStart}',
    );
  }
  return o;
}

/// ISO (Thursday) or US (Wednesday) year of local day [t].
int _weekYear(_Localizer l, int t, int wd) {
  var y = _ymdOf(_i32(t + 3)).$1;
  final start = _i32(l.days(_lastWeekday((y - 1).toSigned(16), 12, wd)) + 4);
  if (t < start) y = (y - 1).toSigned(16);
  return y;
}

int Function(int) _week(DataType type, WeekOptions o) {
  final l = _Localizer(type);
  final wd = o.weekStartsMonday
      ? (o.firstWeekIsFullyInYear ? 1 : 4)
      : (o.firstWeekIsFullyInYear ? 0 : 3);
  final offset = o.countFromZero ? 0 : 3;
  return (v) {
    final t = l.floorDays(v);
    var y = _ymdOf(_i32(t + offset)).$1;
    int start(int y) => o.firstWeekIsFullyInYear
        ? l.days(_firstWeekday(y, 1, wd))
        : _i32(l.days(_lastWeekday((y - 1).toSigned(16), 12, wd)) + 4);
    var s = start(y);
    if (!o.countFromZero && t < s) {
      y = (y - 1).toSigned(16);
      s = start(y);
    }
    return _floor(_i32(t - s), _nsPerDay, _nsPerWeek) + 1;
  };
}

StructType _calendarStruct(List<String> names) =>
    StructType([for (final name in names) Field(name, int64())]);

final _isoCalendarType = _calendarStruct([
  'iso_year',
  'iso_week',
  'iso_day_of_week',
]);
final _yearMonthDayType = _calendarStruct(['year', 'month', 'day']);

/// A struct of three int64 fields per value.
_ComputeFunction _structUnary(
  String name,
  StructType type,
  (int, int, int) Function(int) Function(_Localizer) prepare,
) =>
    _temporalUnary(name, _isDateOrTimestamp, (_, _) => type, (input, valid, _) {
      final at = prepare(_Localizer(input.type));
      final values = _int64s(input);
      final n = values.length;
      final fields = [Int64List(n), Int64List(n), Int64List(n)];
      for (var i = 0; i < n; i++) {
        if (valid != null && !_bitAt(valid, i)) continue;
        final (a, b, c) = at(values[i]);
        fields[0][i] = a;
        fields[1][i] = b;
        fields[2][i] = c;
      }
      return _owned(
        type,
        n,
        [valid],
        [for (final f in fields) _fromInt64s(int64(), f, null)],
      );
    });

int _subsecondTicks(int v, int period) =>
    v - _floor(v, period, 1000000000) * (1000000000 ~/ period);

final Map<String, _ComputeFunction> _temporalFunctions = {
  for (final (name, at) in <(String, int Function((int, int, int)))>[
    ('year', (d) => d.$1),
    ('month', (d) => d.$2),
    ('day', (d) => d.$3),
    ('quarter', (d) => (d.$2 - 1) ~/ 3 + 1),
  ])
    name: _intUnary(name, _isDateOrTimestamp, (type, _) {
      final l = _Localizer(type);
      return (v) => at(l.ymd(v));
    }),
  'day_of_year': _intUnary('day_of_year', _isDateOrTimestamp, (type, _) {
    final l = _Localizer(type);
    return (v) {
      final t = l.floorDays(v);
      return _i32(t - l.days(_daysOfYmd(_ymdOf(t).$1, 1, 0)));
    };
  }),
  'day_of_week': _intUnary('day_of_week', _isDateOrTimestamp, (type, opts) {
    final o = _dayOfWeekOptions('day_of_week', opts);
    final l = _Localizer(type);
    final table = [
      for (var i = 0; i < 7; i++)
        (i + 8 - o.weekStart > 6 ? i + 1 - o.weekStart : i + 8 - o.weekStart) +
            (o.countFromZero ? 0 : 1),
    ];
    return (v) {
      final wd = _weekdayOf(l.floorDays(v));
      return table[(wd == 0 ? 7 : wd) - 1];
    };
  }),
  for (final (name, wd) in [('iso_year', 4), ('us_year', 3)])
    name: _intUnary(name, _isDateOrTimestamp, (type, _) {
      final l = _Localizer(type);
      return (v) => _weekYear(l, l.floorDays(v), wd);
    }),
  for (final (name, fallback) in [
    ('week', const WeekOptions()),
    ('iso_week', const WeekOptions()),
    ('us_week', const WeekOptions(weekStartsMonday: false)),
  ])
    name: _intUnary(
      name,
      _isDateOrTimestamp,
      (type, opts) => _week(type, _optionsOf(name, opts, fallback)),
    ),
  'is_leap_year': _temporalUnary(
    'is_leap_year',
    _isDateOrTimestamp,
    (_, _) => boolType(),
    (input, valid, _) {
      final l = _Localizer(input.type);
      final values = _int64s(input);
      return _booleans(
        values.length,
        valid,
        (i) => _isLeap(l.ymd(values[i]).$1),
      );
    },
  ),
  'iso_calendar': _structUnary(
    'iso_calendar',
    _isoCalendarType,
    (l) => (v) {
      final t = l.floorDays(v);
      var y = _ymdOf(_i32(t + 3)).$1;
      int start(int y) =>
          _i32(l.days(_lastWeekday((y - 1).toSigned(16), 12, 4)) + 4);
      var s = start(y);
      if (t < s) {
        y = (y - 1).toSigned(16);
        s = start(y);
      }
      final (yy, m, d) = _ymdOf(t);
      final wd = _weekdayOf(_daysOfYmd(yy, m, d));
      return (y, _i32(t - s) ~/ 7 + 1, wd == 0 ? 7 : wd);
    },
  ),
  'year_month_day': _structUnary(
    'year_month_day',
    _yearMonthDayType,
    (l) => l.ymd,
  ),
  'hour': _intUnary('hour', _isTimeOrTimestamp, (type, _) {
    final l = _Localizer(type);
    final p = l.period;
    return (v) {
      final t = l.local(v);
      return (t - _floor(t, p, _nsPerDay) * (_nsPerDay ~/ p)) ~/
          (3600000000000 ~/ p);
    };
  }),
  'minute': _intUnary('minute', _isTimeOrTimestamp, (type, _) {
    final l = _Localizer(type);
    final p = l.period;
    return (v) {
      final t = l.local(v);
      return (t - _floor(t, p, 3600000000000) * (3600000000000 ~/ p)) ~/
          (60000000000 ~/ p);
    };
  }),
  'second': _intUnary('second', _isTimeOrTimestamp, (type, _) {
    _Localizer(type);
    final p = _periodOf(type);
    return (v) =>
        (v - _floor(v, p, 60000000000) * (60000000000 ~/ p)) ~/
        (1000000000 ~/ p);
  }),
  for (final (name, divisor) in [
    ('millisecond', 1000000),
    ('microsecond', 1000),
    ('nanosecond', 1),
  ])
    name: _intUnary(name, _isTimeOrTimestamp, (type, _) {
      _Localizer(type);
      final p = _periodOf(type);
      return (v) => _rem(_subsecondTicks(v, p) * p ~/ divisor, 1000);
    }),
  'subsecond': _temporalUnary(
    'subsecond',
    _isTimeOrTimestamp,
    (_, _) => float64(),
    (input, valid, _) {
      _Localizer(input.type);
      final p = _periodOf(input.type);
      final values = _int64s(input);
      final out = Float64List(values.length);
      for (var i = 0; i < out.length; i++) {
        if (valid == null || _bitAt(valid, i)) {
          out[i] = _subsecondTicks(values[i], p) / (1000000000 ~/ p);
        }
      }
      return _fromFloat64s(float64(), out, valid);
    },
  ),
  'is_dst': _temporalUnary(
    'is_dst',
    (t) => t is TimestampType,
    (_, _) => boolType(),
    (input, valid, _) {
      final zone = _zoneOf(_zoneNameOf(input.type));
      if (zone == null) {
        throw ArrowInvalid(
          'Timestamps have no timezone. Cannot determine DST.',
        );
      }
      final lookup = _ZoneLookup(zone);
      final p = _periodOf(input.type);
      final values = _int64s(input);
      return _booleans(
        values.length,
        valid,
        (i) => lookup.at(_floor(values[i], p, 1000000000)).dst,
      );
    },
  ),
  'local_timestamp': _temporalUnary(
    'local_timestamp',
    (t) => t is TimestampType,
    (t, _) => TimestampType((t as TimestampType).unit),
    (input, valid, _) {
      final l = _Localizer(input.type);
      return _mapCounters(input, valid, l.local, timestamp(_unitOfType(input)));
    },
  ),
  'assume_timezone': (args, options) {
    if (options == null) {
      throw ArrowInvalid(
        "Function 'assume_timezone' cannot be called without options",
      );
    }
    final o = _optionsOf(
      'assume_timezone',
      options,
      AssumeTimezoneOptions('UTC'),
    );
    return _temporalUnary(
      'assume_timezone',
      (t) => t is TimestampType,
      (t, _) => TimestampType((t as TimestampType).unit, timeZone: o.timezone),
      (input, valid, _) => _assumeTimezone(input, valid, o),
    )(args, options);
  },
  for (final name in ['floor_temporal', 'ceil_temporal', 'round_temporal'])
    name: _temporalUnary(name, _isRoundable, (t, _) => t, (input, valid, opts) {
      final o = _optionsOf(name, opts, RoundTemporalOptions());
      final round = _rounder(name, input.type, o);
      return _mapCounters(input, valid, round, input.type);
    }),
  ..._betweenFunctions,
  ..._formatFunctions,
};

TimeUnit _unitOfType(Array input) => (input.type as TimestampType).unit;

/// Applies [at] to each valid counter of [input], giving a [type] array.
Array _mapCounters(
  Array input,
  Uint8List? valid,
  int Function(int) at,
  DataType type,
) {
  final values = _int64s(input);
  final out = Int64List(values.length);
  for (var i = 0; i < out.length; i++) {
    if (valid == null || _bitAt(valid, i)) out[i] = at(values[i]);
  }
  if (_byteWidth(type) == 4) {
    for (var i = 0; i < out.length; i++) {
      out[i] = _i32(out[i]);
    }
  }
  return _fromInt64s(type, out, valid);
}

Array _assumeTimezone(Array input, Uint8List? valid, AssumeTimezoneOptions o) {
  final zone = input.type as TimestampType;
  if (zone.timeZone != null) {
    throw ArrowInvalid(
      "Timestamps already have a timezone: '${zone.timeZone}'. Cannot "
      "localize to '${o.timezone}'.",
    );
  }
  final target = _zoneOf(o.timezone);
  final lookup = target == null ? null : _ZoneLookup(target);
  final p = _periodOf(zone);
  final perSecond = 1000000000 ~/ p;
  int at(int l) {
    if (lookup == null) return l;
    final (spans, transition) = lookup.localSpans(_floor(l, p, 1000000000));
    if (spans.length == 1) return l - spans[0].offset * perSecond;
    if (spans.isEmpty) {
      return switch (o.nonexistent) {
        'earliest' => transition * perSecond - 1,
        'latest' => transition * perSecond,
        _ => throw ArrowInvalid(
          "Timestamp doesn't exist in timezone '${o.timezone}'",
        ),
      };
    }
    return switch (o.ambiguous) {
      'earliest' => l - spans[0].offset * perSecond,
      'latest' => l - spans[1].offset * perSecond,
      _ => throw ArrowInvalid(
        "Timestamp is ambiguous in timezone '${o.timezone}'",
      ),
    };
  }

  return _mapCounters(
    input,
    valid,
    at,
    TimestampType(zone.unit, timeZone: o.timezone),
  );
}

// ------------------------------------------------------- rounding --

const _unitPeriods = {
  'nanosecond': 1,
  'microsecond': 1000,
  'millisecond': 1000000,
  'second': 1000000000,
  'minute': 60000000000,
  'hour': 3600000000000,
  'day': _nsPerDay,
};

/// The `floor_temporal`, `ceil_temporal` or `round_temporal` of one
/// counter of [type], as Arrow's `FloorTemporal`/`CeilTemporal`/
/// `RoundTemporal`.
int Function(int) _rounder(String name, DataType type, RoundTemporalOptions o) {
  var unit = o.unit;
  var multiple = o.multiple;
  if (type is DurationType) {
    if (o.calendarBasedOrigin) {
      throw ArrowInvalid(
        'calendar_based_origin is not supported for duration inputs',
      );
    }
    if (unit == 'week') {
      unit = 'day';
      multiple = o.multiple * 7;
      if (multiple != _i32(multiple)) {
        throw ArrowInvalid(
          'Duration week multiple would not fit in 32-bit integer',
        );
      }
    } else if (unit == 'month' || unit == 'quarter' || unit == 'year') {
      throw ArrowInvalid(
        'Duration values can only be rounded using units from nanoseconds '
        'through weeks',
      );
    }
  }
  // PyArrow 26 divides by zero (SIGFPE) on a zero multiple.
  if (multiple == 0) throw ArrowInvalid('multiple must be nonzero');
  final l = _Localizer(type);
  final p = l.period;
  final kind = name.substring(0, name.indexOf('_'));
  // date32 counts days in 32 bits: its sums and differences wrap.
  int fit(int v) => _narrow(p) ? _i32(v) : v;
  if (_unitPeriods[unit] case final int u) {
    int floor(int arg) => _floorTimePoint(l, arg, u, multiple, o);
    int ceil(int arg) {
      final f = floor(arg);
      final cl = l.local(f);
      final cs = l.toSys(cl);
      if (o.ceilIsStrictlyGreater || cs < arg) {
        return l.toSys(fit(cl + _cast(multiple, u, p)));
      }
      return cs;
    }

    return _roundKind(kind, floor, ceil, fit);
  }
  if (unit == 'week') {
    final offset = _cast(o.weekStartsMonday ? 3 : 4, _nsPerDay, p);
    int floor(int arg) => _floorWeek(l, arg, multiple, o, offset);
    int ceil(int arg) {
      final f = floor(arg);
      final cl = l.local(f);
      final cs = l.toSys(cl);
      if (o.ceilIsStrictlyGreater || cs < arg) {
        return l.toSys(fit(cl + _cast(multiple, _nsPerWeek, p)));
      }
      return cs;
    }

    return _roundKind(kind, floor, ceil, fit);
  }
  int sysOfDays(int days) => l.toSys(_cast(days, _nsPerDay, p));
  if (unit == 'year') {
    int yearOf(int arg) => _ymdOf(l.floorDays(arg)).$1;
    int at(int y) => sysOfDays(_daysOfYmd(y.toSigned(16), 1, 1));
    return switch (kind) {
      'floor' => (arg) => at(yearOf(arg) ~/ multiple * multiple),
      'ceil' => (arg) => at((yearOf(arg) ~/ multiple + 1) * multiple),
      _ => (arg) {
        final t0 = l.local(arg);
        final y = (yearOf(arg) ~/ multiple * multiple).toSigned(16);
        final f = at(y);
        final c = at(y + multiple);
        return fit(t0 - f) >= fit(c - t0) ? c : f;
      },
    };
  }
  final months = unit == 'quarter' ? 3 * multiple : multiple;
  int at((int, int) ym) => sysOfDays(_daysOfYmd(ym.$1, ym.$2, 1));
  (int, int) floored(int arg) => _flooredMonth(l, arg, months, o);
  (int, int) next((int, int) ym) => _addMonths(ym.$1, ym.$2, _i32(months));
  return switch (kind) {
    'floor' => (arg) => at(floored(arg)),
    'ceil' => (arg) => at(next(floored(arg))),
    _ => (arg) {
      final t0 = l.local(arg);
      final ym = floored(arg);
      final f = at(ym);
      final c = at(next(ym));
      return fit(t0 - f) >= fit(c - t0) ? c : f;
    },
  };
}

int Function(int) _roundKind(
  String kind,
  int Function(int) floor,
  int Function(int) ceil,
  int Function(int) fit,
) => switch (kind) {
  'floor' => floor,
  'ceil' => ceil,
  _ => (arg) {
    final f = floor(arg);
    final c = ceil(arg);
    return fit(arg - f) >= fit(c - arg) ? c : f;
  },
};

int _floorTimePoint(
  _Localizer l,
  int arg,
  int u,
  int multiple,
  RoundTemporalOptions o,
) {
  final p = l.period;
  final t = l.local(arg);
  if (multiple == 1) {
    // Scaling to a finer unit and back is the identity once the C++
    // compiler folds the overflowing multiplication away.
    return l.toSys(u <= p ? t : _cast(_floor(t, p, u), u, p));
  }
  if (o.calendarBasedOrigin) {
    final int origin;
    switch (u) {
      case _nsPerDay:
        final (y, m, _) = _ymdOf(_floor(t, p, _nsPerDay));
        origin = _cast(l.days(_daysOfYmd(y, m, 1)), _nsPerDay, p);
      case 3600000000000:
        final (y, m, d) = _ymdOf(_floor(t, p, _nsPerDay));
        origin = _cast(l.days(_daysOfYmd(y, m, d)), _nsPerDay, p);
      default:
        final coarser =
            u * (u == 60000000000 ? 60 : (u == 1000000000 ? 60 : 1000));
        origin = _cast(_floor(t, p, coarser), coarser, p);
    }
    // ((t - origin) / unit * unit + origin) in the finer period, then cast.
    final c = _common(p, u);
    int fit(int v) => _narrow(c) ? _i32(v) : v;
    final diff = fit((_narrow(p) ? _i32(t - origin) : t - origin) * (p ~/ c));
    final step = multiple * (u ~/ c);
    return l.toSys(
      _cast(fit(fit(diff ~/ step * step) + origin * (p ~/ c)), c, p),
    );
  }
  final d = _floor(t, p, u);
  final narrow = _narrow(u);
  int fit(int v) => narrow ? _i32(v) : v;
  final m = d >= 0
      ? fit(d ~/ multiple * multiple)
      : fit(fit(fit(d - multiple) + 1) ~/ multiple * multiple);
  return l.toSys(_cast(m, u, p));
}

int _floorWeek(
  _Localizer l,
  int arg,
  int multiple,
  RoundTemporalOptions o,
  int offset,
) {
  final p = l.period;
  int fit(int v) => _narrow(p) ? _i32(v) : v;
  final t = fit(l.local(arg) + offset);
  final d = _floor(t, p, _nsPerWeek);
  if (multiple == 1) return fit(l.toSys(_cast(d, _nsPerWeek, p)) - offset);
  if (o.calendarBasedOrigin) {
    final y = _ymdOf(_floor(t, p, _nsPerDay)).$1;
    final start = _i32(
      l.days(
            _lastWeekday((y - 1).toSigned(16), 12, o.weekStartsMonday ? 4 : 3),
          ) +
          4,
    );
    final c = _common(p, _nsPerDay);
    int fitc(int v) => _narrow(c) ? _i32(v) : v;
    final diff = fitc(t * (p ~/ c) - start * (_nsPerDay ~/ c));
    final unit = multiple * (_nsPerWeek ~/ c);
    final m = fitc(diff ~/ unit * unit + start * (_nsPerDay ~/ c));
    return l.toSys(_cast(m, c, p));
  }
  final m = d >= 0
      ? _i32(d ~/ multiple * multiple)
      : _i32(_i32(_i32(d - multiple) + 1) ~/ multiple * multiple);
  return fit(l.toSys(_cast(m, _nsPerWeek, p)) - offset);
}

/// Arrow's `GetFlooredYmd`: the (year, month) a month or quarter rounding
/// starts from.
(int, int) _flooredMonth(
  _Localizer l,
  int arg,
  int multiple,
  RoundTemporalOptions o,
) {
  final (y, m, _) = l.ymd(arg);
  if (multiple == 1) return (y, m);
  if (o.calendarBasedOrigin) {
    final step = _u32(o.unit == 'month' ? o.multiple : o.multiple * 3);
    if (o.unit == 'month' || o.unit == 'quarter') {
      return _addMonths(y, 1, _i32(_u32(m - 1) ~/ step * step));
    }
    return (y, m);
  }
  var total = _i32(y * 12 + m - 1 - 1970 * 12);
  total = total >= 0
      ? _i32(total ~/ multiple * multiple)
      : _i32(_i32(total - multiple + 1) ~/ multiple * multiple);
  return _addMonths(1970, 1, total);
}

// -------------------------------------------------------- between --

/// A binary temporal function over arguments of one type: [prepare] gets a
/// localizer, the options and a per-row side list (the nanoseconds of
/// month_day_nano results) and gives each pair's value.
_ComputeFunction _between(
  String name,
  bool Function(DataType) accepts,
  DataType out,
  int Function(int, int, int) Function(_Localizer, FunctionOptions?, Int64List)
  prepare,
) =>
    (args, options) => _elementwise(name, 2, (ops, n) {
      final a = ops[0].type;
      final b = ops[1].type;
      final same = a is TimestampType && b is TimestampType
          ? a.unit == b.unit
          : a == b;
      if (!accepts(a) || !same) throw _noKernel(name, [a, b]);
      if ((_zoneNameOf(a) ?? '') != (_zoneNameOf(b) ?? '')) {
        throw ArrowTypeError(
          "Got differing time zone '${_zoneNameOf(b) ?? ''}' for argument 2; "
          "expected '${_zoneNameOf(a) ?? ''}'",
        );
      }
      if (n == 0) return _nullArray(out, 0);
      final side = Int64List(n);
      final at = prepare(_Localizer(a), options, side);
      final valid = _jointValidity(ops, n);
      final x = _int64s(ops[0].array);
      final y = _int64s(ops[1].array);
      final sx = ops[0].stride;
      final sy = ops[1].stride;
      final values = Int64List(n);
      for (var i = 0; i < n; i++) {
        if (valid == null || _bitAt(valid, i)) {
          values[i] = at(x[i * sx], y[i * sy], i);
        }
      }
      if (out is IntervalType && out.unit == IntervalUnit.monthDayNano) {
        final bytes = Uint8List(n * 16);
        final data = ByteData.sublistView(bytes);
        for (var i = 0; i < n; i++) {
          if (valid != null && !_bitAt(valid, i)) continue;
          data
            ..setInt64(i * 16, values[i], Endian.little)
            ..setInt64(i * 16 + 8, side[i], Endian.little);
        }
        return _primitive(out, n, valid, bytes);
      }
      return _fromInt64s(out, values, valid);
    })(args, null);

int _monthsBetween((int, int, int) from, (int, int, int) to) =>
    _i32((to.$1 - from.$1) * 12 + to.$2 - from.$2);

/// Ticks of [t] past its day's midnight, in period [to].
int _timeOfDay(int t, int p, int to) =>
    _cast(t - _cast(_floor(t, p, _nsPerDay), _nsPerDay, p), p, to);

final Map<String, _ComputeFunction> _betweenFunctions = {
  'years_between': _between(
    'years_between',
    _isDateOrTimestamp,
    int64(),
    (l, _, _) =>
        (a, b, _) => l.ymd(b).$1 - l.ymd(a).$1,
  ),
  'quarters_between': _between(
    'quarters_between',
    _isDateOrTimestamp,
    int64(),
    (l, _, _) {
      int quarters((int, int, int) d) => d.$1 * 4 + (d.$2 - 1) ~/ 3;
      return (a, b, _) => quarters(l.ymd(b)) - quarters(l.ymd(a));
    },
  ),
  'month_interval_between': _between(
    'month_interval_between',
    _isDateOrTimestamp,
    const IntervalType(IntervalUnit.yearMonth),
    (l, _, _) =>
        (a, b, _) => _monthsBetween(l.ymd(a), l.ymd(b)),
  ),
  'weeks_between': _between('weeks_between', _isDateOrTimestamp, int64(), (
    l,
    opts,
    _,
  ) {
    final start = _dayOfWeekOptions('weeks_between', opts).weekStart % 7;
    int weekStart(int d) {
      final dow = _weekdayOf(d);
      if (dow == start) return d;
      return _i32(d - (7 - _weekdayDiff(start, dow)));
    }

    return (a, b, _) =>
        _i32(weekStart(l.floorDays(b)) - weekStart(l.floorDays(a))) ~/ 7;
  }),
  'month_day_nano_interval_between': _between(
    'month_day_nano_interval_between',
    _isDateTimeOrTimestamp,
    monthDayNanoInterval(),
    (l, _, side) => (a, b, i) {
      final from = l.local(a);
      final to = l.local(b);
      final f = _ymdOf(_floor(from, l.period, _nsPerDay));
      final t = _ymdOf(_floor(to, l.period, _nsPerDay));
      side[i] = _timeOfDay(to, l.period, 1) - _timeOfDay(from, l.period, 1);
      return _u32(_monthsBetween(f, t)) | (_i32(t.$3 - f.$3) << 32);
    },
  ),
  'day_time_interval_between': _between(
    'day_time_interval_between',
    _isDateTimeOrTimestamp,
    const IntervalType(IntervalUnit.dayTime),
    (l, _, _) => (a, b, _) {
      final p = l.period;
      final from = l.local(a);
      final to = l.local(b);
      final days = _i32(_floor(to, p, _nsPerDay) - _floor(from, p, _nsPerDay));
      final ms = _i32(
        _i32(_timeOfDay(to, p, 1000000)) - _i32(_timeOfDay(from, p, 1000000)),
      );
      return _u32(days) | (ms << 32);
    },
  ),
  for (final (name, unit) in [
    ('days_between', _nsPerDay),
    ('hours_between', 3600000000000),
    ('minutes_between', 60000000000),
    ('seconds_between', 1000000000),
    ('milliseconds_between', 1000000),
    ('microseconds_between', 1000),
    ('nanoseconds_between', 1),
  ])
    name: _between(
      name,
      unit == _nsPerDay ? _isDateOrTimestamp : _isDateTimeOrTimestamp,
      int64(),
      (l, _, _) => (a, b, _) {
        final d =
            _floor(l.local(b), l.period, unit) -
            _floor(l.local(a), l.period, unit);
        return _narrow(unit) ? _i32(d) : d;
      },
    ),
};
