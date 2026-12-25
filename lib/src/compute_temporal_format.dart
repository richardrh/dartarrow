part of 'core.dart';

// `strftime` and `strptime`. Arrow formats with the date library's
// `to_stream`, which hands some conversions to the C library (the `C`
// locale's names, `%c`, `%x`, `%X`, `%r` and the `E`/`O` forms), and parses
// with glibc's `strptime`; both are reproduced here for the `C` locale.

const _weekdayNames = [
  'Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', //
  'Saturday',
];
const _monthNames = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', //
  'August', 'September', 'October', 'November', 'December',
];

final Map<String, _ComputeFunction> _formatFunctions = {
  'strftime': _temporalUnary(
    'strftime',
    _isDateTimeOrTimestamp,
    (_, _) => string(),
    (input, valid, options) => _strftime(
      input,
      valid,
      _optionsOf('strftime', options, const StrftimeOptions()),
    ),
  ),
  'strptime': (args, options) {
    if (options == null) {
      throw ArrowInvalid(
        "Function 'strptime' cannot be called without options",
      );
    }
    final o = _optionsOf('strptime', options, StrptimeOptions('', 's'));
    final type = TimestampType(o.unit, timeZone: _strptimeZone(o.format));
    return _temporalUnary(
      'strptime',
      (t) => t is Utf8Type && t.offsetWidth != OffsetWidth.view,
      (_, _) => type,
      (input, valid, _) => _strptime(input, valid, o, type),
    )(args, options);
  },
};

// ------------------------------------------------------- strftime --

String _twoDigits(int v) => v < 10 && v >= 0 ? '0$v' : '$v';

/// C++ stream output of [v] right-aligned in [width] with [fill].
String _padded(int v, int width, String fill) => '$v'.padLeft(width, fill);

/// date's `operator<<(year)`: sign, then at least four digits.
String _yearText(int y) {
  final text = '${y < 0 ? '-' : ''}${_pad(y.abs(), 4)}';
  return y == -32768 ? '$text is not a valid year' : text;
}

Array _strftime(Array input, Uint8List? valid, StrftimeOptions o) {
  final format = o.format;
  if (format.contains('%c') && o.locale != 'C') {
    throw ArrowInvalid('%c flag is not supported in non-C locales.');
  }
  final type = input.type;
  final zoneName = _zoneNameOf(type);
  if (zoneName == null && (format.contains('%z') || format.contains('%Z'))) {
    throw ArrowInvalid(
      'Timezone not present, cannot convert to string with timezone: $format',
    );
  }
  final zone = _ZoneLookup(_zoneOf(zoneName) ?? _Zone.fixed(0));
  final utcAbbreviation = zoneName == null || _utcZoneNames.contains(zoneName)
      ? (zoneName != null &&
                (zoneName.contains('GMT') || zoneName.contains('Greenwich'))
            ? 'GMT'
            : 'UTC')
      : null;
  if (o.locale != 'C' && o.locale != 'POSIX') {
    throw ArrowInvalid("Cannot find locale '${o.locale}'");
  }
  final p = _periodOf(type);
  final ct = _common(p, 1000000000);
  final values = _int64s(input);
  final n = values.length;
  final offsets = Int32List(n + 1);
  final bytes = BytesBuilder(copy: false);
  for (var i = 0; i < n; i++) {
    if (valid == null || _bitAt(valid, i)) {
      final v = values[i];
      final span = zone.at(_floor(v, p, 1000000000));
      final t = _cast(v, p, ct) + span.offset * (1000000000 ~/ ct);
      final text = _formatFields(
        format,
        _Fields(t, ct),
        span.offset,
        utcAbbreviation ?? span.abbr,
      );
      bytes.add(utf8.encode(text));
    }
    offsets[i + 1] = bytes.length;
  }
  return _owned(string(), n, [
    valid,
    Uint8List.sublistView(offsets),
    bytes.takeBytes(),
  ]);
}

/// The calendar fields and time of day of a local time point, as date's
/// `fields<CT>`.
final class _Fields {
  _Fields(int t, this.period) {
    final days = _floor(t, period, _nsPerDay);
    final (y, m, d) = _ymdOf(days);
    year = y;
    month = m;
    day = d;
    final tod = t - days * (_nsPerDay ~/ period);
    negative = tod < 0;
    duration = tod;
    final a = tod.abs();
    final perSecond = 1000000000 ~/ period;
    hours = a ~/ (3600 * perSecond);
    minutes = a ~/ (60 * perSecond) - hours * 60;
    seconds = a ~/ perSecond - (hours * 3600 + minutes * 60);
    fraction = a - a ~/ perSecond * perSecond;
  }
  final int period;
  late final int year;
  late final int month;
  late final int day;
  late final bool negative;
  late final int duration;
  late final int hours;
  late final int minutes;
  late final int seconds;
  late final int fraction;

  bool get ok => year != -32768;
  int get localDays => _daysOfYmd(year, month, day);
  int get weekday => _weekdayOf(localDays);

  /// `%S`: two digits, then the fraction to the precision of the period.
  String get secondsText {
    final digits = switch (period) {
      1000000 => 3,
      1000 => 6,
      1 => 9,
      _ => 0,
    };
    return digits == 0
        ? _twoDigits(seconds)
        : '${_twoDigits(seconds)}.${_pad(fraction, digits)}';
  }

  /// date's `make12`.
  int get hours12 => hours == 0 ? 12 : (hours > 12 ? hours - 12 : hours);

  /// The hour glibc sees in `struct tm`: an `int`.
  int get cHours => _i32(hours);

  /// glibc's `%I`.
  int get cHours12 => cHours > 12 ? cHours - 12 : (cHours == 0 ? 12 : cHours);

  /// glibc's `%p`.
  String get amPm => cHours > 11 ? 'PM' : 'AM';

  /// glibc's `%H:%M:%S`.
  String get clock =>
      '${_twoDigits(cHours)}:${_twoDigits(minutes)}:${_twoDigits(seconds)}';

  /// glibc's `%y`.
  String get cYear2 => _twoDigits((year % 100 + 100) % 100);

  int get isoYear {
    final ld = localDays;
    var y = _ymdOf(_i32(ld + 3)).$1;
    if (ld < _i32(_lastWeekday((y - 1).toSigned(16), 12, 4) + 4)) {
      y = (y - 1).toSigned(16);
    }
    return y;
  }
}

ArrowInvalid _formatFailure() =>
    ArrowInvalid('Failed formatting timestamp: ios_base::failbit set');

/// date's `to_stream` for a zoned time in the `C` locale.
String _formatFields(String fmt, _Fields f, int offset, String abbr) {
  final out = StringBuffer();
  var command = false;
  var modified = '';
  var insertNegative = f.negative;
  void fail() => throw _formatFailure();
  void literal(String c) {
    out.write('%$modified$c');
    modified = '';
    command = false;
  }

  void negative() {
    if (insertNegative) {
      out.write('-');
      insertNegative = false;
    }
  }

  int weekNumber(int start) {
    final ld = f.localDays;
    return ld < start ? 0 : _i32(ld - start) ~/ 7 + 1;
  }

  String weekText(int start) {
    final ld = f.localDays;
    return ld < start ? '00' : _twoDigits(weekNumber(start));
  }

  int isoWeek() {
    final ld = f.localDays;
    var y = _ymdOf(_i32(ld + 3)).$1;
    int start(int y) => _i32(_lastWeekday((y - 1).toSigned(16), 12, 4) + 4);
    var st = start(y);
    if (ld < st) {
      y = (y - 1).toSigned(16);
      st = start(y);
    }
    return _i32(ld - st) ~/ 7 + 1;
  }

  void done() {
    command = false;
    modified = '';
  }

  for (var i = 0; i < fmt.length; i++) {
    final c = fmt[i];
    if (!command && c != '%') {
      out.write(c);
      continue;
    }
    switch (c) {
      case 'a' || 'A':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        final name = _weekdayNames[f.weekday];
        out.write(c == 'a' ? name.substring(0, 3) : name);
        done();
      case 'b' || 'B' || 'h':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        final name = _monthNames[f.month - 1];
        out.write(c == 'B' ? name : name.substring(0, 3));
        done();
      case 'c' || 'x':
        if (modified == 'O') {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        if (c == 'c') {
          final name = _weekdayNames[f.weekday].substring(0, 3);
          final month = _monthNames[f.month - 1].substring(0, 3);
          out.write(
            '$name $month ${_padded(f.day, 2, ' ')} ${f.clock} ${f.year}',
          );
        } else {
          out.write('${_twoDigits(f.month)}/${_twoDigits(f.day)}/${f.cYear2}');
        }
        done();
      case 'C':
        if (modified == 'O') {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        final y = f.year;
        if (modified == 'E') {
          out.write((y / 100).floor());
        } else if (y >= 0) {
          out.write(_padded(y ~/ 100, 2, '0'));
        } else {
          out.write('-${_padded(-(y - 99) ~/ 100, 2, '0')}');
        }
        done();
      case 'd' || 'e':
        if (modified == 'E') {
          literal(c);
          break;
        }
        out.write(_padded(f.day, 2, c == 'd' ? '0' : ' '));
        done();
      case 'D':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        out.write(
          '${_twoDigits(f.month)}/${_twoDigits(f.day)}/'
          '${_padded(_rem(f.year, 100), 2, '0')}',
        );
        done();
      case 'F':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        out.write(
          '${_padded(f.year, 4, '0')}-${_twoDigits(f.month)}-'
          '${_twoDigits(f.day)}',
        );
        done();
      case 'g' || 'G':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        final y = f.isoYear;
        out.write(c == 'G' ? _yearText(y) : _twoDigits(y.abs() % 100));
        done();
      case 'H' || 'I':
        if (modified == 'E') {
          literal(c);
          break;
        }
        negative();
        out.write(
          _twoDigits(
            modified == 'O'
                ? (c == 'I' ? f.cHours12 : f.cHours)
                : (c == 'I' ? f.hours12 : f.hours),
          ),
        );
        done();
      case 'j':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        final doy = f.ok
            ? _i32(f.localDays - _daysOfYmd(f.year, 1, 1) + 1)
            : f.duration ~/ (_nsPerDay ~/ f.period);
        out.write(_padded(doy, 3, '0'));
        done();
      case 'm':
        if (modified == 'E') {
          literal(c);
          break;
        }
        out.write(_twoDigits(f.month));
        done();
      case 'M':
        if (modified == 'E') {
          literal(c);
          break;
        }
        negative();
        out.write(_twoDigits(f.minutes));
        done();
      case 'n' || 't':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write(c == 'n' ? '\n' : '\t');
        done();
      case 'p':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write(f.amPm);
        done();
      case 'Q' || 'q':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write(
          c == 'Q'
              ? f.duration
              : switch (f.period) {
                  1000000 => 'ms',
                  1000 => 'µs',
                  1 => 'ns',
                  _ => 's',
                },
        );
        done();
      case 'r':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write(
          '${_twoDigits(f.cHours12)}:${_twoDigits(f.minutes)}:'
          '${_twoDigits(f.seconds)} ${f.amPm}',
        );
        done();
      case 'R':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write('${_twoDigits(f.hours)}:${_twoDigits(f.minutes)}');
        done();
      case 'S':
        if (modified == 'E') {
          literal(c);
          break;
        }
        negative();
        out.write(modified == 'O' ? _twoDigits(f.seconds) : f.secondsText);
        done();
      case 'T':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write(
          '${f.negative ? '-' : ''}${_twoDigits(f.hours)}:'
          '${_twoDigits(f.minutes)}:${f.secondsText}',
        );
        done();
      case 'u' || 'w':
        if (modified == 'E') {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        final wd = f.weekday;
        out.write(c == 'u' && wd == 0 ? 7 : wd);
        done();
      case 'U' || 'W' || 'V':
        if (modified == 'E') {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        out.write(
          c == 'V'
              ? _twoDigits(isoWeek())
              : weekText(_firstWeekday(f.year, 1, c == 'U' ? 0 : 1)),
        );
        done();
      case 'X':
        if (modified == 'O') {
          literal(c);
          break;
        }
        out.write(f.clock);
        done();
      case 'y':
        if (!f.ok) fail();
        out.write(modified.isEmpty ? _twoDigits(f.year.abs() % 100) : f.cYear2);
        done();
      case 'Y':
        if (modified == 'O') {
          literal(c);
          break;
        }
        if (!f.ok) fail();
        out.write(modified == 'E' ? '${f.year}' : _yearText(f.year));
        done();
      case 'z':
        final total = offset ~/ 60;
        final m = total.abs();
        out.write(
          '${total < 0 ? '-' : '+'}${_twoDigits(m ~/ 60)}'
          '${modified.isEmpty ? '' : ':'}${_twoDigits(m % 60)}',
        );
        done();
      case 'Z':
        if (modified.isNotEmpty) {
          literal(c);
          break;
        }
        out.write(abbr);
        done();
      case 'E' || 'O':
        if (modified.isEmpty) {
          modified = c;
        } else {
          literal(c);
        }
      case '%':
        if (!command) {
          command = true;
        } else if (modified.isEmpty) {
          out.write('%');
          command = false;
        } else {
          literal('%');
        }
      default:
        out
          ..write('%')
          ..write(modified)
          ..write(c);
        done();
    }
  }
  if (command) out.write('%$modified');
  return out.toString();
}

// ------------------------------------------------------- strptime --

/// The zone of strptime's result: `UTC` when the format has `%z`.
String? _strptimeZone(String format) {
  var count = 0;
  for (var i = 0; i < format.length - 1; i++) {
    if (format[i] == '%') {
      count++;
      if (format[i + 1] == 'z' && count.isOdd) return 'UTC';
    } else {
      count = 0;
    }
  }
  return null;
}

Array _strptime(
  Array input,
  Uint8List? valid,
  StrptimeOptions o,
  TimestampType type,
) {
  final read = _byteReader(input);
  final format = utf8.encode(o.format);
  final scale = 1000000000 ~/ _periodOf(type);
  final n = input.length;
  final out = Int64List(n);
  Uint8List? validity = valid == null ? null : Uint8List.fromList(valid);
  for (var i = 0; i < n; i++) {
    if (valid != null && !_bitAt(valid, i)) continue;
    final text = read(i);
    final seconds = _GlibcStrptime(text, format).parse();
    final value = seconds == null ? null : seconds * scale;
    if (value != null && value ~/ scale == seconds) {
      out[i] = value;
      continue;
    }
    if (!o.errorIsNull) {
      throw ArrowInvalid(
        "Failed to parse string: '${utf8.decode(text, allowMalformed: true)}' "
        'as a scalar of type $type',
      );
    }
    validity ??= Uint8List((n + 7) ~/ 8)..fillRange(0, (n + 7) ~/ 8, 255);
    validity[i >> 3] &= ~(1 << (i & 7));
  }
  return _fromInt64s(type, out, validity);
}

bool _isCSpace(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0d);

/// glibc's `strptime` in the `C` locale, then Arrow's conversion of the
/// broken-down time to seconds since the epoch.
final class _GlibcStrptime {
  _GlibcStrptime(this.input, this.format);
  final Uint8List input;
  final List<int> format;
  var _rp = 0;

  int year = 0, mon = 0, mday = 0, hour = 0, min = 0, sec = 0;
  int gmtoff = 0, wday = 0, yday = 0;
  bool haveI = false, isPm = false, wantCentury = false, wantXday = false;
  bool haveWday = false, haveYday = false, haveMon = false, haveMday = false;
  bool haveUweek = false, haveWweek = false;
  int weekNo = 0, century = -1;

  /// The C string ends at the first NUL byte.
  late final int _end = switch (input.indexOf(0)) {
    -1 => input.length,
    final at => at,
  };

  int _at(int i) => i < _end ? input[i] : 0;

  /// Seconds since the epoch, or null when the text does not match.
  int? parse() {
    if (!_run(format) || _rp != input.length) return null;
    if (haveI && isPm) hour += 12;
    if (century != -1) {
      year = wantCentury
          ? _rem(year, 100) + (century - 19) * 100
          : (century - 19) * 100;
    }
    const monthDays = [
      [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365],
      [0, 31, 60, 91, 121, 152, 182, 213, 244, 274, 305, 335, 366],
    ];
    void fromYday() {
      final table = monthDays[_isLeap(1900 + year) ? 1 : 0];
      var t = 0;
      while (t < 13 && table[t] <= yday) {
        t++;
      }
      if (t == 0 || t == 13) return;
      if (!haveMon) mon = t - 1;
      if (!haveMday) mday = yday - table[t - 1] + 1;
    }

    if (wantXday && !haveWday && !(haveMon && haveMday) && haveYday) {
      fromYday();
      haveMon = haveMday = true;
    }
    if ((haveUweek || haveWweek) && haveWday) {
      final offset = haveUweek ? 0 : 1;
      final jan1 = _weekdayOf(_daysOfYmd((1900 + year).toSigned(16), 1, 1));
      if (!haveYday) {
        yday =
            _rem(7 - (jan1 - offset), 7) +
            (weekNo - 1) * 7 +
            _rem(wday - offset + 7, 7);
      }
      if (!haveMday || !haveMon) fromYday();
    }
    final days = _daysOfYmd(
      (year + 1900).toSigned(16),
      (mon + 1) & 255,
      (mday < 1 ? 1 : mday) & 255,
    );
    return days * 86400 + hour * 3600 + min * 60 + sec - gmtoff;
  }

  /// glibc's `get_number`: at most [digits] digits within [from]..[to].
  int? _number(int from, int to, int digits) {
    while (_isCSpace(_at(_rp))) {
      _rp++;
    }
    var c = _at(_rp);
    if (c < 0x30 || c > 0x39) return null;
    var val = 0;
    var left = digits;
    do {
      val = val * 10 + _at(_rp++) - 0x30;
      c = _at(_rp);
    } while (--left > 0 && val * 10 <= to && c >= 0x30 && c <= 0x39);
    return val < from || val > to ? null : val;
  }

  /// Case-insensitive match of [word] at the read position.
  bool _matches(int at, String word) {
    for (var i = 0; i < word.length; i++) {
      final c = _at(at + i);
      final lower = c >= 0x41 && c <= 0x5a ? c + 32 : c;
      if (lower != word.codeUnitAt(i)) {
        return false;
      }
    }
    return true;
  }

  /// The index of the longest full or abbreviated name at the read
  /// position, advancing past it, or null.
  int? _name(List<String> names) {
    var best = -1;
    var length = 0;
    for (var i = 0; i < names.length; i++) {
      for (final name in [names[i], names[i].substring(0, 3)]) {
        if (name.length > length && _matches(_rp, name.toLowerCase())) {
          best = i;
          length = name.length;
        }
      }
    }
    if (best < 0) return null;
    _rp += length;
    return best;
  }

  bool _run(List<int> fmt) {
    var i = 0;
    while (i < fmt.length) {
      final f = fmt[i];
      if (_isCSpace(f)) {
        while (_isCSpace(_at(_rp))) {
          _rp++;
        }
        i++;
        continue;
      }
      if (f != 0x25) {
        if (_rp >= _end || input[_rp] != f) return false;
        _rp++;
        i++;
        continue;
      }
      i++;
      while (i < fmt.length && '-_0^#'.codeUnits.contains(fmt[i])) {
        i++;
      }
      while (i < fmt.length && fmt[i] >= 0x30 && fmt[i] <= 0x39) {
        i++;
      }
      if (i >= fmt.length) return false;
      var spec = String.fromCharCode(fmt[i++]);
      if (spec == 'E' || spec == 'O') {
        if (i >= fmt.length) return false;
        final next = String.fromCharCode(fmt[i++]);
        final allowed = spec == 'E' ? 'cCYxX' : 'bBhdeHImMSUWVwy';
        if (!allowed.contains(next)) return false;
        spec = next;
      }
      if (!_conversion(spec)) return false;
    }
    return true;
  }

  bool _conversion(String spec) {
    int? v;
    switch (spec) {
      case '%':
        if (_at(_rp) != 0x25) return false;
        _rp++;
      case 'a' || 'A':
        if ((v = _name(_weekdayNames)) == null) return false;
        wday = v!;
        haveWday = true;
      case 'b' || 'B' || 'h':
        if ((v = _name(_monthNames)) == null) return false;
        mon = v!;
        haveMon = wantXday = true;
      case 'c':
        if (!_run(utf8.encode('%a %b %e %H:%M:%S %Y'))) return false;
        wantXday = true;
      case 'C':
        if ((v = _number(0, 99, 2)) == null) return false;
        century = v!;
        wantXday = true;
      case 'd' || 'e':
        if ((v = _number(1, 31, 2)) == null) return false;
        mday = v!;
        haveMday = wantXday = true;
      case 'F':
        if (!_run(utf8.encode('%Y-%m-%d'))) return false;
        wantXday = true;
      case 'x' || 'D':
        if (!_run(utf8.encode('%m/%d/%y'))) return false;
        wantXday = true;
      case 'k' || 'H':
        if ((v = _number(0, 23, 2)) == null) return false;
        hour = v!;
        haveI = false;
      case 'l' || 'I':
        if ((v = _number(1, 12, 2)) == null) return false;
        hour = v! % 12;
        haveI = true;
      case 'j':
        if ((v = _number(1, 366, 3)) == null) return false;
        yday = v! - 1;
        haveYday = true;
      case 'm':
        if ((v = _number(1, 12, 2)) == null) return false;
        mon = v! - 1;
        haveMon = wantXday = true;
      case 'M':
        if ((v = _number(0, 59, 2)) == null) return false;
        min = v!;
      case 'n' || 't':
        while (_isCSpace(_at(_rp))) {
          _rp++;
        }
      case 'p':
        if (_matches(_rp, 'am')) {
          isPm = false;
        } else if (_matches(_rp, 'pm')) {
          isPm = true;
        } else {
          return false;
        }
        _rp += 2;
      case 'r':
        if (!_run(utf8.encode('%I:%M:%S %p'))) return false;
      case 'R':
        if (!_run(utf8.encode('%H:%M'))) return false;
      case 's':
        var c = _at(_rp);
        if (c < 0x30 || c > 0x39) return false;
        var secs = 0;
        do {
          secs = secs * 10 + c - 0x30;
          c = _at(++_rp);
        } while (c >= 0x30 && c <= 0x39);
        final days = (secs - secs % 86400) ~/ 86400;
        if (days < -800000000000 || days > 800000000000) return false;
        final (y, m, d) = _civilFromDays(days);
        final rest = secs - days * 86400;
        year = y - 1900;
        mon = m - 1;
        mday = d;
        hour = rest ~/ 3600;
        min = rest ~/ 60 % 60;
        sec = rest % 60;
        gmtoff = 0;
      case 'S':
        if ((v = _number(0, 61, 2)) == null) return false;
        sec = v!;
      case 'X' || 'T':
        if (!_run(utf8.encode('%H:%M:%S'))) return false;
      case 'u':
        if ((v = _number(1, 7, 1)) == null) return false;
        wday = v! % 7;
        haveWday = true;
      case 'g':
        if (_number(0, 99, 2) == null) return false;
      case 'G':
        var c = _at(_rp);
        if (c < 0x30 || c > 0x39) return false;
        do {
          c = _at(++_rp);
        } while (c >= 0x30 && c <= 0x39);
      case 'U' || 'W':
        if ((v = _number(0, 53, 2)) == null) return false;
        weekNo = v!;
        if (spec == 'U') {
          haveUweek = true;
        } else {
          haveWweek = true;
        }
      case 'V':
        if (_number(0, 53, 2) == null) return false;
      case 'w':
        if ((v = _number(0, 6, 1)) == null) return false;
        wday = v!;
        haveWday = true;
      case 'y':
        if ((v = _number(0, 99, 2)) == null) return false;
        year = v! >= 69 ? v : v + 100;
        wantCentury = wantXday = true;
      case 'Y':
        if ((v = _number(0, 9999, 4)) == null) return false;
        year = v! - 1900;
        wantCentury = false;
        wantXday = true;
      case 'Z':
        while (_isCSpace(_at(_rp))) {
          _rp++;
        }
        while (_rp < _end && !_isCSpace(input[_rp])) {
          _rp++;
        }
      case 'z':
        while (_isCSpace(_at(_rp))) {
          _rp++;
        }
        if (_at(_rp) == 0x5a) {
          _rp++;
          gmtoff = 0;
          break;
        }
        final sign = _at(_rp);
        if (sign != 0x2b && sign != 0x2d) return false;
        _rp++;
        var val = 0;
        var digits = 0;
        while (digits < 4 && _at(_rp) >= 0x30 && _at(_rp) <= 0x39) {
          val = val * 10 + _at(_rp++) - 0x30;
          digits++;
          if (_at(_rp) == 0x3a &&
              digits == 2 &&
              _at(_rp + 1) >= 0x30 &&
              _at(_rp + 1) <= 0x39) {
            _rp++;
          }
        }
        if (digits == 2) {
          val *= 100;
        } else if (digits != 4 || val % 100 >= 60) {
          return false;
        }
        gmtoff = (val ~/ 100) * 3600 + (val % 100) * 60;
        if (sign == 0x2d) gmtoff = -gmtoff;
      default:
        return false;
    }
    return true;
  }
}
