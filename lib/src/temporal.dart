part of 'core.dart';

// Temporal casts, ISO-8601 parsing/formatting and timestamp time zones,
// following Arrow 26's cast kernels.

/// A timestamp time zone: a fixed UTC offset or an IANA location.
final class _Zone {
  _Zone.fixed(int this._fixed) : _location = null;
  _Zone.named(tz.Location this._location) : _fixed = null;
  final int? _fixed;
  final tz.Location? _location;

  /// Seconds east of UTC at the instant [utcSeconds].
  int offsetAt(BigInt utcSeconds) {
    final fixed = _fixed;
    if (fixed != null) return fixed;
    // The database covers far less than ±8.64e12 seconds; clamping keeps the
    // millisecond lookup within an exact host integer on every platform.
    final seconds = utcSeconds < -_zoneClamp
        ? -_zoneClamp
        : utcSeconds > _zoneClamp
        ? _zoneClamp
        : utcSeconds;
    return _location!
        .lookupTimeZone(seconds.toInt() * 1000)
        .timeZone
        .offset
        .inSeconds;
  }
}

final _zoneClamp = BigInt.from(8640000000000);
final _zones = <String, _Zone>{};
var _zoneDatabaseLoaded = false;

/// Time-zone names Arrow resolves to UTC through its tz database.
const _utcZoneNames = {
  'UTC', 'Etc/UTC', 'UCT', 'Etc/UCT', 'Universal', 'Etc/Universal', //
  'Zulu', 'Etc/Zulu', 'GMT', 'Etc/GMT', 'GMT0', 'Etc/GMT0', 'GMT+0',
  'GMT-0', 'Etc/GMT+0', 'Etc/GMT-0', 'Greenwich', 'Etc/Greenwich',
};

final _zoneHoursColonMinutes = RegExp(r'[+-](\d\d):(\d\d)$');
final _zoneHoursMinutes = RegExp(r'[+-](\d\d)(\d\d)');

/// Characters IANA time zone names are made of.
final _zoneNameText = RegExp(r'^[A-Za-z0-9/_+-]+$');

/// The zone of a timestamp type, or null when it is naive. Resolved as
/// Arrow's `LocateZone` does: UTC-equivalent names, `±HH:MM`/`±HHMM` fixed
/// offsets (hours below 24, minutes below 60) and IANA names from the full
/// tz database (`package:timezone`, loaded on first use). Anything else is
/// [ArrowInvalid] ("Cannot locate or parse timezone").
_Zone? _zoneOf(String? zone) {
  if (zone == null || zone.isEmpty) return null;
  return _zones[zone] ??= _locateZone(zone);
}

_Zone _locateZone(String zone) {
  ArrowInvalid invalid() =>
      ArrowInvalid("Cannot locate or parse timezone '$zone'");
  if (_utcZoneNames.contains(zone)) return _Zone.fixed(0);
  if (zone.startsWith('+') || zone.startsWith('-')) {
    final match =
        (zone.length == 6
            ? _zoneHoursColonMinutes.matchAsPrefix(zone)
            : null) ??
        (zone.length == 5 || zone.length == 6
            ? _zoneHoursMinutes.matchAsPrefix(zone)
            : null);
    if (match == null) throw invalid();
    final hours = int.parse(match[1]!);
    final minutes = int.parse(match[2]!);
    if (hours > 23 || minutes > 59) throw invalid();
    final seconds = hours * 3600 + minutes * 60;
    return _Zone.fixed(zone.startsWith('-') ? -seconds : seconds);
  }
  if (!_zoneNameText.hasMatch(zone)) throw invalid();
  if (!_zoneDatabaseLoaded) {
    // Keep a database the application already loaded.
    if (tz.timeZoneDatabase.locations.isEmpty) tz_data.initializeTimeZones();
    _zoneDatabaseLoaded = true;
  }
  try {
    return _Zone.named(tz.getLocation(zone));
  } on tz.LocationNotFoundException {
    throw invalid();
  }
}

BigInt _perSecond(TimeUnit unit) => BigInt.from(10).pow(_unitScale(unit));

final _secondsPerDay = BigInt.from(86400);
final _millisPerDay = BigInt.from(86400000);

/// [value] as a signed [bits]-bit integer: out of range is [ArrowInvalid]
/// with [safe], else wraps like Arrow's unchecked arithmetic.
BigInt _fitSigned(BigInt value, int bits, bool safe) {
  final half = BigInt.one << (bits - 1);
  if (value >= -half && value < half) return value;
  if (safe) throw ArrowInvalid('Casting $value would overflow int$bits');
  return value.toSigned(bits);
}

/// Rescales a counter between powers of ten as Arrow's temporal casts do:
/// multiplying checks int64 overflow (wrapping without [safe]); dividing
/// truncates toward zero and, with [safe], rejects a remainder.
BigInt _rescaleCounter(BigInt value, int fromScale, int toScale, bool safe) {
  if (toScale >= fromScale) {
    return _fitSigned(
      value * BigInt.from(10).pow(toScale - fromScale),
      64,
      safe,
    );
  }
  final factor = BigInt.from(10).pow(fromScale - toScale);
  if (safe && value.remainder(factor) != BigInt.zero) {
    throw ArrowInvalid('Casting $value would lose data');
  }
  return value ~/ factor;
}

/// Local wall-clock counter (same unit) of a timestamp.
BigInt _localCounter(BigInt counter, TimestampType type) {
  final zone = _zoneOf(type.timeZone);
  if (zone == null) return counter;
  final perSecond = _perSecond(type.unit);
  final offset = zone.offsetAt(_floorDivide(counter, perSecond));
  return counter + BigInt.from(offset) * perSecond;
}

/// Casts a temporal [counter] of [from] to a temporal or string [to]; null
/// when this function does not handle the pair.
_Value? _castTemporal(BigInt counter, DataType from, DataType to, bool safe) {
  switch ((from, to)) {
    case (_, Utf8Type()):
      return _StringValue(_formatTemporal(counter, from));
    case (DateType(unit: final fromUnit), DateType(unit: final toUnit)):
      if (fromUnit == toUnit) return _TemporalValue(counter);
      return toUnit == DateUnit.millisecond
          ? _TemporalValue(_fitSigned(counter * _millisPerDay, 64, safe))
          : _TemporalValue(_fitSigned(_dateDays(counter, safe), 32, safe));
    case (TimestampType(), DateType(:final unit)):
      final perDay = _secondsPerDay * _perSecond((from as TimestampType).unit);
      final days = _floorDivide(_localCounter(counter, from), perDay);
      return _TemporalValue(
        unit == DateUnit.day
            ? _fitSigned(days, 32, safe)
            : _fitSigned(days * _millisPerDay, 64, safe),
      );
    case (TimeType(unit: final fromUnit), TimeType(unit: final toUnit)):
      return _TemporalValue(
        _timeCounter(
          _rescaleCounter(
            counter,
            _unitScale(fromUnit),
            _unitScale(toUnit),
            safe,
          ),
          toUnit,
          safe,
        ),
      );
    case (TimestampType(unit: final fromUnit), TimeType(unit: final toUnit)):
      final local = _localCounter(counter, from as TimestampType);
      final perDay = _secondsPerDay * _perSecond(fromUnit);
      final timeOfDay = local - _floorDivide(local, perDay) * perDay;
      return _TemporalValue(
        _timeCounter(
          _rescaleCounter(
            timeOfDay,
            _unitScale(fromUnit),
            _unitScale(toUnit),
            safe,
          ),
          toUnit,
          safe,
        ),
      );
    case (
          TimestampType(unit: final fromUnit),
          TimestampType(unit: final toUnit),
        ) ||
        (DurationType(unit: final fromUnit), DurationType(unit: final toUnit)):
      return _TemporalValue(
        _rescaleCounter(
          counter,
          _unitScale(fromUnit),
          _unitScale(toUnit),
          safe,
        ),
      );
    case (DateType(:final unit), TimestampType(unit: final toUnit)):
      return _TemporalValue(
        unit == DateUnit.day
            ? _fitSigned(
                counter * _secondsPerDay * _perSecond(toUnit),
                64,
                safe,
              )
            : _rescaleCounter(counter, 3, _unitScale(toUnit), safe),
      );
    default:
      return null;
  }
}

/// Whole days of a date64 counter: truncated toward zero, and with [safe]
/// a partial day is [ArrowInvalid].
BigInt _dateDays(BigInt millis, bool safe) {
  if (safe && millis.remainder(_millisPerDay) != BigInt.zero) {
    throw ArrowInvalid('Casting $millis would lose data');
  }
  return millis ~/ _millisPerDay;
}

BigInt _timeCounter(BigInt value, TimeUnit unit, bool safe) =>
    _fitSigned(value, _unitScale(unit) <= 3 ? 32 : 64, safe);

/// Arrow's string form of a temporal value: ISO dates and times, timestamps
/// as `YYYY-MM-DD HH:MM:SS[.fraction]` in the zone's wall time followed by
/// `Z` (zone `UTC`) or the `±HHMM` offset, durations as their counter. Years
/// outside ±32767 print as out of range; zoned timestamps fail instead.
String _formatTemporal(BigInt counter, DataType type) {
  switch (type) {
    case DateType(:final unit):
      // Arrow truncates date64 toward the epoch.
      return _formatDate(
            unit == DateUnit.day ? counter : counter ~/ _millisPerDay,
          ) ??
          '<value out of range: $counter>';
    case TimeType(:final unit):
      return _formatTimeOfDay(counter, unit);
    case DurationType():
      return counter.toString();
    case TimestampType(:final unit, :final timeZone):
      final perSecond = _perSecond(unit);
      final zone = _zoneOf(timeZone);
      final offset = zone?.offsetAt(_floorDivide(counter, perSecond)) ?? 0;
      final local = counter + BigInt.from(offset) * perSecond;
      final perDay = _secondsPerDay * perSecond;
      final days = _floorDivide(local, perDay);
      final date = _formatDate(days);
      if (date == null) {
        if (zone == null) return '<value out of range: $counter>';
        throw ArrowInvalid('Failed formatting timestamp: $counter');
      }
      final text = StringBuffer(date)
        ..write(' ')
        ..write(_formatTimeOfDay(local - days * perDay, unit));
      if (zone != null) {
        if (timeZone == 'UTC') {
          text.write('Z');
        } else {
          final minutes = offset.abs() ~/ 60;
          text
            ..write(offset < 0 ? '-' : '+')
            ..write(_pad(minutes ~/ 60, 2))
            ..write(_pad(minutes % 60, 2));
        }
      }
      return text.toString();
    default:
      throw ArrowNotImplementedError('Unsupported cast from $type to string');
  }
}

String _pad(Object value, int width) => value.toString().padLeft(width, '0');

final _firstPrintableDay = BigInt.from(_daysFromCivil(-32767, 1, 1));
final _lastPrintableDay = BigInt.from(_daysFromCivil(32767, 12, 31));

/// `YYYY-MM-DD`, or null for a year Arrow cannot format.
String? _formatDate(BigInt days) {
  if (days < _firstPrintableDay || days > _lastPrintableDay) return null;
  final (year, month, day) = _civilFromDays(days.toInt());
  final yearText = year < 0 ? '-${_pad(-year, 4)}' : _pad(year, 4);
  return '$yearText-${_pad(month, 2)}-${_pad(day, 2)}';
}

/// `HH:MM:SS` plus as many fractional digits as [unit] has.
String _formatTimeOfDay(BigInt counter, TimeUnit unit) {
  final perSecond = _perSecond(unit);
  final seconds = (counter ~/ perSecond).toInt();
  final text =
      '${_pad(seconds ~/ 3600, 2)}:${_pad(seconds ~/ 60 % 60, 2)}:'
      '${_pad(seconds % 60, 2)}';
  final digits = _unitScale(unit);
  if (digits == 0) return text;
  return '$text.${_pad(counter.remainder(perSecond), digits)}';
}

/// Proleptic Gregorian (year, month, day) of a day count since 1970-01-01.
(int, int, int) _civilFromDays(int days) {
  final z = days + 719468;
  final era = (z >= 0 ? z : z - 146096) ~/ 146097;
  final dayOfEra = z - era * 146097;
  final yearOfEra =
      (dayOfEra - dayOfEra ~/ 1460 + dayOfEra ~/ 36524 - dayOfEra ~/ 146096) ~/
      365;
  final dayOfYear =
      dayOfEra - (365 * yearOfEra + yearOfEra ~/ 4 - yearOfEra ~/ 100);
  final shifted = (5 * dayOfYear + 2) ~/ 153;
  final day = dayOfYear - (153 * shifted + 2) ~/ 5 + 1;
  final month = shifted < 10 ? shifted + 3 : shifted - 9;
  return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day);
}

/// Days since 1970-01-01 of a proleptic Gregorian date.
int _daysFromCivil(int year, int month, int day) {
  final y = month <= 2 ? year - 1 : year;
  final era = (y >= 0 ? y : y - 399) ~/ 400;
  final yearOfEra = y - era * 400;
  final dayOfYear =
      (153 * (month > 2 ? month - 3 : month + 9) + 2) ~/ 5 + day - 1;
  final dayOfEra =
      yearOfEra * 365 + yearOfEra ~/ 4 - yearOfEra ~/ 100 + dayOfYear;
  return era * 146097 + dayOfEra - 719468;
}

bool _validDate(int year, int month, int day) {
  if (month < 1 || month > 12 || day < 1) return false;
  final leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
  const lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  return day <= lengths[month - 1] + (month == 2 && leap ? 1 : 0);
}

final _isoDate = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final _isoTimestamp = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})'
  r'(?:[ T](\d{2})(?::(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?)?'
  r'(Z|[+-]\d{2}(?::?\d{2})?)?)?$',
);

/// Days since the epoch of an ISO `YYYY-MM-DD` date, or null.
int? _parseIsoDate(String text, Match match) {
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  return _validDate(year, month, day) ? _daysFromCivil(year, month, day) : null;
}

/// Arrow's string-to-date cast: exactly `YYYY-MM-DD`.
_TemporalValue _parseDate(String text, DateType type) {
  final match = _isoDate.firstMatch(text);
  final days = match == null ? null : _parseIsoDate(text, match);
  if (days == null) {
    throw ArrowInvalid("Failed to parse string: '$text' as a scalar of $type");
  }
  return _TemporalValue(
    type.unit == DateUnit.day
        ? BigInt.from(days)
        : BigInt.from(days) * _millisPerDay,
  );
}

/// Arrow's ISO-8601 string-to-timestamp cast: a date, optionally a space or
/// `T` and `HH`, `HH:MM`, `HH:MM:SS` or `HH:MM:SS.f` (no more fractional
/// digits than the unit holds), a time optionally followed by `Z`, `±HH`,
/// `±HHMM` or `±HH:MM`. A zone offset is required for a zoned type and
/// rejected for a naive one; the result must fit int64.
_TemporalValue _parseTimestamp(String text, TimestampType type) {
  ArrowInvalid invalid() =>
      ArrowInvalid("Failed to parse string: '$text' as a scalar of $type");
  final match = _isoTimestamp.firstMatch(text);
  if (match == null) throw invalid();
  final days = _parseIsoDate(text, match);
  final hour = int.parse(match[4] ?? '0');
  final minute = int.parse(match[5] ?? '0');
  final second = int.parse(match[6] ?? '0');
  final fraction = match[7] ?? '';
  final digits = _unitScale(type.unit);
  if (days == null ||
      hour > 23 ||
      minute > 59 ||
      second > 59 ||
      fraction.length > digits) {
    throw invalid();
  }
  final zone = match[8];
  final zoned = type.timeZone != null && type.timeZone!.isNotEmpty;
  if ((zone != null) != zoned) throw invalid();
  var offset = 0;
  if (zone != null && zone != 'Z') {
    final body = zone.substring(1).replaceAll(':', '');
    final hours = int.parse(body.substring(0, 2));
    final minutes = body.length > 2 ? int.parse(body.substring(2)) : 0;
    if (hours > 23 || minutes > 59) throw invalid();
    offset = (hours * 3600 + minutes * 60) * (zone.startsWith('-') ? -1 : 1);
  }
  final seconds =
      BigInt.from(days) * _secondsPerDay +
      BigInt.from(hour * 3600 + minute * 60 + second - offset);
  final counter =
      seconds * _perSecond(type.unit) +
      (fraction.isEmpty
          ? BigInt.zero
          : BigInt.parse(fraction) *
                BigInt.from(10).pow(digits - fraction.length));
  if (counter < _minInt || counter > _maxInt) throw invalid();
  return _TemporalValue(counter);
}

/// Arrow's string-to-boolean cast: `true`/`false` in any case, `1`, `0`.
_BooleanValue _parseBoolean(String text) => switch (text.toLowerCase()) {
  'true' || '1' => const _BooleanValue(true),
  'false' || '0' => const _BooleanValue(false),
  _ => throw ArrowInvalid(
    "Failed to parse string: '$text' as a scalar of bool",
  ),
};
