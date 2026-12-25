part of 'core.dart';

// Arrow C++'s string-to-value parsers (arrow/util/value_parsing.h), on bytes:
// shared by the CSV and line-delimited JSON readers. Each parser returns its
// value and sets [_tvOk]; timestamp parsers also set [_tvZone].

bool _tvOk = true;
bool _tvZone = false;

const _c0 = 0x30, _cMinus = 0x2d, _cPlus = 0x2b, _cDot = 0x2e, _cColon = 0x3a;

bool _isDigit(int c) => c >= _c0 && c <= _c0 + 9;

/// [b] from [s] to [e] without leading and trailing spaces and tabs.
(int, int) _trimBlanks(Uint8List b, int s, int e) {
  while (e > s && (b[e - 1] == 0x20 || b[e - 1] == 0x09)) {
    e--;
  }
  while (s < e && (b[s] == 0x20 || b[s] == 0x09)) {
    s++;
  }
  return (s, e);
}

/// Whether bytes [s]..[e] of [b] equal [text] (ASCII).
bool _bytesEqual(Uint8List b, int s, int e, List<int> text) {
  if (e - s != text.length) return false;
  for (var i = 0; i < text.length; i++) {
    if (b[s + i] != text[i]) return false;
  }
  return true;
}

/// Compares the digits [s]..[e] of [b] with the same-length digit [limit].
int _compareDigits(Uint8List b, int s, String limit) {
  for (var i = 0; i < limit.length; i++) {
    final d = b[s + i] - limit.codeUnitAt(i);
    if (d != 0) return d;
  }
  return 0;
}

const _maxDigits = {8: 3, 16: 5, 32: 10, 64: 20};
const _unsignedMax = {
  8: '255',
  16: '65535',
  32: '4294967295',
  64: '18446744073709551615',
};

/// Arrow's string-to-integer conversion: optional `-` (signed only), decimal
/// digits after any leading zeros, or `0x` and at most bits/4 hex digits read
/// as two's complement. The result wraps to 64 bits for uint64.
int _parseInt(Uint8List b, int s, int e, int bits, bool signed) {
  _tvOk = false;
  if (s == e) return 0;
  if (e - s > 2 && b[s] == _c0 && (b[s + 1] | 0x20) == 0x78) {
    s += 2;
    if (e - s > bits ~/ 4) return 0;
    var v = 0;
    for (var i = s; i < e; i++) {
      final c = b[i];
      final d = _isDigit(c)
          ? c - _c0
          : (c | 0x20) >= 0x61 && (c | 0x20) <= 0x66
          ? (c | 0x20) - 0x61 + 10
          : -1;
      if (d < 0) return 0;
      v = (v << 4) | d;
    }
    if (signed && bits < 64) v = (v << (64 - bits)) >> (64 - bits);
    _tvOk = true;
    return v;
  }
  var negative = false;
  if (signed && b[s] == _cMinus) {
    negative = true;
    if (++s == e) return 0;
  }
  while (s < e && b[s] == _c0) {
    s++;
  }
  final n = e - s;
  if (n > _maxDigits[bits]!) return 0;
  var v = 0;
  for (var i = s; i < e; i++) {
    final d = b[i] - _c0;
    if (d < 0 || d > 9) return 0;
    v = v * 10 + d;
  }
  if (bits == 64) {
    if (n == 20 && _compareDigits(b, s, _unsignedMax[64]!) > 0) return 0;
    if (signed && n >= 19) {
      final cmp = n == 20 ? 1 : _compareDigits(b, s, '9223372036854775808');
      if (cmp > 0 || cmp == 0 && !negative) return 0;
    }
  } else {
    final unsignedMax = (1 << bits) - 1;
    if (v > unsignedMax) return 0;
    if (signed && (negative ? v > (1 << (bits - 1)) : v >= 1 << (bits - 1))) {
      return 0;
    }
  }
  _tvOk = true;
  return negative ? -v : v;
}

const _pow10 = [
  1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, //
  1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
];

/// fast_float's general format as Arrow uses it: an optional sign, digits
/// with an optional [point], an optional exponent, or `inf`, `infinity` and
/// `nan` in any case. Out-of-range values become infinity or zero.
double _parseDouble(Uint8List b, int s, int e, [int point = _cDot]) {
  _tvOk = false;
  if (s == e) return 0;
  var i = s;
  var negative = false;
  if (b[i] == _cMinus || b[i] == _cPlus) {
    negative = b[i] == _cMinus;
    i++;
  }
  if (i < e && !_isDigit(b[i]) && b[i] != point) {
    final rest = e - i;
    bool word(String w) {
      if (rest != w.length) return false;
      for (var k = 0; k < w.length; k++) {
        if (b[i + k] | 0x20 != w.codeUnitAt(k)) return false;
      }
      return true;
    }

    if (word('inf') || word('infinity')) {
      _tvOk = true;
      return negative ? double.negativeInfinity : double.infinity;
    }
    if (word('nan')) {
      _tvOk = true;
      return double.nan;
    }
    return 0;
  }
  var mantissa = 0;
  var digits = 0;
  var exponent = 0;
  var any = false;
  var exact = true;
  while (i < e && _isDigit(b[i])) {
    any = true;
    if (digits < 19) {
      mantissa = mantissa * 10 + b[i] - _c0;
      if (mantissa != 0) digits++;
    } else {
      exponent++;
      if (b[i] != _c0) exact = false;
    }
    i++;
  }
  if (i < e && b[i] == point) {
    i++;
    while (i < e && _isDigit(b[i])) {
      any = true;
      if (digits < 19) {
        mantissa = mantissa * 10 + b[i] - _c0;
        if (mantissa != 0) digits++;
        exponent--;
      } else if (b[i] != _c0) {
        exact = false;
      }
      i++;
    }
  }
  if (!any) return 0;
  if (i < e && (b[i] | 0x20) == 0x65) {
    i++;
    var expNegative = false;
    if (i < e && (b[i] == _cMinus || b[i] == _cPlus)) {
      expNegative = b[i] == _cMinus;
      i++;
    }
    if (i == e) return 0;
    var x = 0;
    while (i < e && _isDigit(b[i])) {
      if (x < 100000) x = x * 10 + b[i] - _c0;
      i++;
    }
    exponent += expNegative ? -x : x;
  }
  if (i != e) return 0;
  _tvOk = true;
  double value;
  if (exact && digits <= 15 && exponent.abs() <= 22) {
    value = exponent < 0
        ? mantissa / _pow10[-exponent]
        : mantissa * _pow10[exponent];
  } else {
    final text = StringBuffer();
    for (var k = s; k < e; k++) {
      text.writeCharCode(b[k] == point ? _cDot : b[k]);
    }
    value = double.parse(text.toString());
    return value;
  }
  return negative ? -value : value;
}

/// Two digits at [s] as a number, or -1.
int _twoDigitsAt(Uint8List b, int s) {
  final x = b[s] - _c0, y = b[s + 1] - _c0;
  if (x < 0 || x > 9 || y < 0 || y > 9) return -1;
  return x * 10 + y;
}

/// Days since the epoch of `YYYY-MM-DD` at [s], or null.
int? _parseYmd(Uint8List b, int s) {
  if (b[s + 4] != _cMinus || b[s + 7] != _cMinus) return null;
  final hi = _twoDigitsAt(b, s), lo = _twoDigitsAt(b, s + 2);
  final month = _twoDigitsAt(b, s + 5), day = _twoDigitsAt(b, s + 8);
  if (hi < 0 || lo < 0 || month < 0 || day < 0) return null;
  final year = hi * 100 + lo;
  if (!_validDate(year, month, day)) return null;
  return _daysFromCivil(year, month, day);
}

const _unitFactor = {
  TimeUnit.second: 1,
  TimeUnit.millisecond: 1000,
  TimeUnit.microsecond: 1000000,
  TimeUnit.nanosecond: 1000000000,
};

/// [seconds] in [unit], clearing [_tvOk] on int64 overflow.
int _secondsTo(TimeUnit unit, int seconds) {
  final factor = _unitFactor[unit]!;
  if (seconds.abs() > 0x7fffffffffffffff ~/ factor) {
    _tvOk = false;
    return 0;
  }
  return seconds * factor;
}

/// `hh`, `hh:mm` or `hh:mm:ss` at [s] of [length] 2, 5 or 8, in seconds, or -1.
int _clock(Uint8List b, int s, int length) {
  final h = _twoDigitsAt(b, s);
  if (h < 0 || h >= 24) return -1;
  if (length == 2) return h * 3600;
  if (b[s + 2] != _cColon) return -1;
  final m = _twoDigitsAt(b, s + 3);
  if (m < 0 || m >= 60) return -1;
  if (length == 5) return h * 3600 + m * 60;
  if (b[s + 5] != _cColon) return -1;
  final sec = _twoDigitsAt(b, s + 6);
  if (sec < 0 || sec >= 60) return -1;
  return h * 3600 + m * 60 + sec;
}

/// Fractional digits [s]..[e] in [unit], or -1 when there are too many.
int _subseconds(Uint8List b, int s, int e, TimeUnit unit) {
  final width = switch (unit) {
    TimeUnit.second => 0,
    TimeUnit.millisecond => 3,
    TimeUnit.microsecond => 6,
    TimeUnit.nanosecond => 9,
  };
  final n = e - s;
  if (n > width || n == 0 && width == 0) return -1;
  var v = 0;
  for (var i = s; i < e; i++) {
    final d = b[i] - _c0;
    if (d < 0 || d > 9) return -1;
    v = v * 10 + d;
  }
  for (var i = n; i < width; i++) {
    v *= 10;
  }
  return v;
}

/// Arrow's ISO-8601 timestamp parser; sets [_tvZone] when a zone offset is
/// present. Times are converted to UTC.
int _parseIso8601(Uint8List b, int s, int e, TimeUnit unit) {
  _tvOk = false;
  _tvZone = false;
  var length = e - s;
  if (length < 10) return 0;
  final days = _parseYmd(b, s);
  if (days == null) return 0;
  if (length == 10) {
    _tvOk = true;
    return _secondsTo(unit, days * 86400);
  }
  if (b[s + 10] != 0x20 && b[s + 10] != 0x54) return 0;
  var offset = 0;
  int at(int i) => b[s + i];
  if (at(length - 1) == 0x5a) {
    length--;
    _tvZone = true;
  } else if (at(length - 3) == _cPlus || at(length - 3) == _cMinus) {
    length -= 3;
    offset = _clock(b, s + length + 1, 2);
    if (offset < 0) return 0;
    if (at(length) == _cPlus) offset = -offset;
    _tvZone = true;
  } else if (at(length - 5) == _cPlus || at(length - 5) == _cMinus) {
    length -= 5;
    final h = _twoDigitsAt(b, s + length + 1),
        m = _twoDigitsAt(b, s + length + 3);
    if (h < 0 || m < 0 || h >= 24 || m >= 60) return 0;
    offset = h * 3600 + m * 60;
    if (at(length) == _cPlus) offset = -offset;
    _tvZone = true;
  } else if ((at(length - 6) == _cPlus || at(length - 6) == _cMinus) &&
      at(length - 3) == _cColon) {
    length -= 6;
    offset = _clock(b, s + length + 1, 5);
    if (offset < 0) return 0;
    if (at(length) == _cPlus) offset = -offset;
    _tvZone = true;
  }
  final int clock;
  switch (length) {
    case 13:
      clock = _clock(b, s + 11, 2);
    case 16:
      clock = _clock(b, s + 11, 5);
    case 19 || 21 || 22 || 23 || 24 || 25 || 26 || 27 || 28 || 29:
      clock = _clock(b, s + 11, 8);
    default:
      return 0;
  }
  if (clock < 0) return 0;
  final seconds = days * 86400 + clock + offset;
  if (length <= 19) {
    _tvOk = true;
    return _secondsTo(unit, seconds);
  }
  if (at(19) != _cDot) return 0;
  final fraction = _subseconds(b, s + 20, s + length, unit);
  if (fraction < 0) return 0;
  _tvOk = true;
  final value = _secondsTo(unit, seconds);
  if (!_tvOk) return 0;
  final sum = value + fraction;
  if (value > 0 && sum < 0) {
    _tvOk = false;
    return 0;
  }
  return sum;
}

/// Arrow's `YYYY-MM-DD` date parser: days, or milliseconds for date64.
int _parseDateValue(Uint8List b, int s, int e, bool millis) {
  _tvOk = false;
  if (e - s != 10) return 0;
  final days = _parseYmd(b, s);
  if (days == null) return 0;
  _tvOk = true;
  return millis ? days * 86400000 : days;
}

/// Arrow's time-of-day parser: `hh:mm`, `hh:mm:ss` or `hh:mm:ss.f` with no
/// more fractional digits than [unit] holds.
int _parseTimeValue(Uint8List b, int s, int e, TimeUnit unit) {
  _tvOk = false;
  final length = e - s;
  if (length == 5) {
    final clock = _clock(b, s, 5);
    if (clock < 0) return 0;
    _tvOk = true;
    return clock * _unitFactor[unit]!;
  }
  if (length < 8) return 0;
  final clock = _clock(b, s, 8);
  if (clock < 0) return 0;
  final value = clock * _unitFactor[unit]!;
  if (length == 8) {
    _tvOk = true;
    return value;
  }
  if (b[s + 8] != _cDot) return 0;
  final fraction = _subseconds(b, s + 9, e, unit);
  if (fraction < 0) return 0;
  _tvOk = true;
  return value + fraction;
}

/// Arrow's `Decimal::FromString` followed by a rescale to the type's scale:
/// the unscaled value, or throws [ArrowInvalid] (whose message is used).
BigInt _parseDecimalValue(Uint8List b, int s, int e, DecimalType type) {
  final text = latin1.decode(Uint8List.sublistView(b, s, e));
  ArrowInvalid invalid() =>
      ArrowInvalid("The string '$text' is not a valid decimal128 number");
  if (s == e) {
    throw ArrowInvalid('Empty string cannot be converted to $type');
  }
  var i = s;
  var negative = false;
  if (b[i] == _cMinus || b[i] == _cPlus) negative = b[i++] == _cMinus;
  final wholeStart = i;
  while (i < e && _isDigit(b[i])) {
    i++;
  }
  final wholeEnd = i;
  var fracStart = i, fracEnd = i;
  var exponent = 0;
  if (i < e) {
    if (b[i] == _cDot) {
      fracStart = ++i;
      while (i < e && _isDigit(b[i])) {
        i++;
      }
      fracEnd = i;
    }
    if (wholeStart == wholeEnd && fracStart == fracEnd) throw invalid();
    if (i < e) {
      if ((b[i] | 0x20) != 0x65) throw invalid();
      i++;
      if (i < e && b[i] == _cPlus) i++;
      exponent = _parseInt(b, i, e, 32, true);
      if (!_tvOk) throw invalid();
    }
  } else if (wholeStart == wholeEnd) {
    throw invalid();
  }
  var firstNonZero = wholeStart;
  while (firstNonZero < wholeEnd && b[firstNonZero] == _c0) {
    firstNonZero++;
  }
  var precision = fracEnd - fracStart + wholeEnd - firstNonZero;
  var parsedScale = fracEnd - fracStart - exponent;
  final digits = StringBuffer();
  for (var k = wholeStart; k < wholeEnd; k++) {
    digits.writeCharCode(b[k]);
  }
  for (var k = fracStart; k < fracEnd; k++) {
    digits.writeCharCode(b[k]);
  }
  var value = digits.isEmpty ? BigInt.zero : BigInt.parse(digits.toString());
  if (negative) value = -value;
  if (parsedScale < 0) {
    if (-parsedScale > _decimalMaxPrecision(type.bitWidth)) {
      throw ArrowInvalid("The string '$text' cannot be represented as $type");
    }
    value *= BigInt.from(10).pow(-parsedScale);
    precision -= parsedScale;
    parsedScale = 0;
  }
  if (precision > type.precision) {
    throw ArrowInvalid(
      "Error converting '$text' to $type: precision not supported by type.",
    );
  }
  if (parsedScale == type.scale) return value;
  if (parsedScale < type.scale) {
    value *= BigInt.from(10).pow(type.scale - parsedScale);
    if (value.bitLength >= type.bitWidth) {
      throw ArrowInvalid('Rescaling Decimal value would cause data loss');
    }
    return value;
  }
  final divisor = BigInt.from(10).pow(parsedScale - type.scale);
  if (value.remainder(divisor) != BigInt.zero) {
    throw ArrowInvalid('Rescaling Decimal value would cause data loss');
  }
  return value ~/ divisor;
}

/// The time that [format] reads from [b] between [s] and [e], in [unit].
int _parseStrptime(Uint8List b, int s, int e, List<int> format, TimeUnit unit) {
  final seconds = _GlibcStrptime(
    Uint8List.sublistView(b, s, e),
    format,
  ).parse();
  _tvOk = seconds != null;
  return seconds == null ? 0 : _secondsTo(unit, seconds);
}

int _decimalMaxPrecision(int bitWidth) => switch (bitWidth) {
  32 => 9,
  64 => 18,
  128 => 38,
  _ => 76,
};
