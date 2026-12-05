part of 'core.dart';

// Port of Arrow C++ `Array::Diff` (arrow/array/diff.cc and compare.cc):
// the quadratic-space Myers edit script and the unified diff formatter,
// reproducing its text exactly, including its formatting quirks.

String _diffArrays(Array base, Array target) {
  if (base.type != target.type) {
    return '# Array types differed: ${base.type} vs ${target.type}\n';
  }
  if (base.equals(target)) return '';
  final out = StringBuffer();
  _printDiff(base, target, out);
  return out.toString();
}

void _printDiff(Array base, Array target, StringBuffer out) {
  if (base.type != target.type) {
    out.writeln('# Array types differed: ${base.type} vs ${target.type}');
    return;
  }
  if (base.type is DictionaryType) {
    out.writeln('# Dictionary arrays differed');
    out.write('## dictionary diff');
    var position = out.length;
    _printDiff(base.dictionary!, target.dictionary!, out);
    if (out.length == position) out.writeln();
    out.write('## indices diff');
    position = out.length;
    _printDiff(_dictionaryIndices(base), _dictionaryIndices(target), out);
    if (out.length == position) out.writeln();
    return;
  }
  final type = base.type;
  if (type is NullType) {
    if (base.length != target.length) {
      out
        ..writeln('# Null arrays differed')
        ..writeln('-${base.length} nulls')
        ..writeln('+${target.length} nulls');
    }
    return;
  }
  if (!_diffComparable(type)) return;
  final edits = _myersDiff(base, target);
  final format = _diffFormatter(type);
  if (format == null || edits.length == 1) return;
  out.writeln();
  void visit(int deleteBegin, int deleteEnd, int insertBegin, int insertEnd) {
    out.writeln('@@ -$deleteBegin, +$insertBegin @@');
    for (var i = deleteBegin; i < deleteEnd; i++) {
      out.write('-');
      base._isValid(i) ? format(base, i, out) : out.write('null');
      out.writeln();
    }
    for (var i = insertBegin; i < insertEnd; i++) {
      out.write('+');
      target._isValid(i) ? format(target, i, out) : out.write('null');
      out.writeln();
    }
  }

  var length = edits[0].$2;
  var baseBegin = length, baseEnd = length;
  var targetBegin = length, targetEnd = length;
  for (var i = 1; i < edits.length; i++) {
    if (edits[i].$1) {
      targetEnd++;
    } else {
      baseEnd++;
    }
    length = edits[i].$2;
    if (length != 0) {
      visit(baseBegin, baseEnd, targetBegin, targetEnd);
      baseBegin = baseEnd = baseEnd + length;
      targetBegin = targetEnd = targetEnd + length;
    }
  }
  if (length == 0) visit(baseBegin, baseEnd, targetBegin, targetEnd);
}

/// Whether Arrow's `Diff` computes an edit script for [type] at top level.
bool _diffComparable(DataType type) {
  final physical = _physicalType(type);
  return physical is! DictionaryType &&
      !(physical is ListType && physical.view);
}

/// Edit script of (insert, runLength) pairs, as Arrow's
/// `QuadraticSpaceMyersDiff::GetEdits`.
List<(bool, int)> _myersDiff(Array base, Array target) {
  final baseEnd = base.length;
  final targetEnd = target.length;
  final dictionaries = <Array, Map<Array, bool>>{};
  bool equals(int b, int t) => _elementEquals(base, b, target, t, dictionaries);

  int extend(int b, int t) {
    var run = 0;
    while (b < baseEnd && t < targetEnd && equals(b, t)) {
      b++;
      t++;
      run++;
    }
    return run;
  }

  int storageOffset(int editCount) => editCount * (editCount + 1) ~/ 2;
  final endpointBase = <int>[];
  final insert = <bool>[];
  (int, int) editPoint(int editCount, int index) {
    final insertionsMinusDeletions =
        2 * (index - storageOffset(editCount)) - editCount;
    final maximalBase = endpointBase[index];
    final maximalTarget = math.min(
      maximalBase + insertionsMinusDeletions,
      targetEnd,
    );
    return (maximalBase, maximalTarget);
  }

  (int, int) extendFrom((int, int) p) {
    final run = extend(p.$1, p.$2);
    return (p.$1 + run, p.$2 + run);
  }

  var finishIndex = -1;
  var editCount = 0;
  endpointBase.add(extendFrom((0, 0)).$1);
  insert.add(true);
  if (baseEnd == targetEnd && endpointBase[0] == baseEnd) finishIndex = 0;
  while (finishIndex == -1) {
    editCount++;
    final size = storageOffset(editCount + 1);
    while (endpointBase.length < size) {
      endpointBase.add(0);
      insert.add(false);
    }
    final previousOffset = storageOffset(editCount - 1);
    final currentOffset = storageOffset(editCount);
    for (var i = 0; i < editCount; i++) {
      final previous = editPoint(editCount - 1, i + previousOffset);
      final deleted = (
        previous.$1 != baseEnd ? previous.$1 + 1 : previous.$1,
        previous.$2,
      );
      endpointBase[i + currentOffset] = extendFrom(deleted).$1;
    }
    for (var i = 0, iOut = 1; i < editCount; i++, iOut++) {
      final afterDeletion = editPoint(editCount, iOut + currentOffset);
      final previous = editPoint(editCount - 1, i + previousOffset);
      final inserted = extendFrom((
        previous.$1,
        previous.$2 != targetEnd ? previous.$2 + 1 : previous.$2,
      ));
      if (inserted.$1 - afterDeletion.$1 >= 0) {
        insert[iOut + currentOffset] = true;
        endpointBase[iOut + currentOffset] = inserted.$1;
      }
    }
    for (var iOut = 0; iOut < editCount + 1; iOut++) {
      final p = editPoint(editCount, iOut + currentOffset);
      if (p.$1 == baseEnd && p.$2 == targetEnd) {
        finishIndex = iOut + currentOffset;
        break;
      }
    }
  }
  final length = editCount + 1;
  final inserts = List<bool>.filled(length, false);
  final runs = List<int>.filled(length, 0);
  var index = finishIndex;
  var endpoint = editPoint(editCount, finishIndex);
  for (var i = editCount; i > 0; i--) {
    final isInsert = insert[index];
    inserts[i] = isInsert;
    var insertionsMinusDeletions = endpoint.$1 - endpoint.$2;
    insertionsMinusDeletions += isInsert ? 1 : -1;
    index = (i - 1 - insertionsMinusDeletions) ~/ 2 + storageOffset(i - 1);
    final previous = editPoint(i - 1, index);
    runs[i] = endpoint.$1 - previous.$1 - (isInsert ? 0 : 1);
    endpoint = previous;
  }
  runs[0] = endpoint.$1;
  return [for (var i = 0; i < length; i++) (inserts[i], runs[i])];
}

typedef _DiffFormat = void Function(Array array, int index, StringBuffer out);

/// The value of slot [index] ignoring validity, as Arrow formatters read
/// child values regardless of their null bits.
_Value _physicalValue(Array array, int index) {
  if (array._physicalBuffers.isEmpty || array._physicalBuffers[0] == null) {
    return array._rawValue(index)!;
  }
  final unmasked = Array._(
    array.type,
    array.length,
    array.offset,
    [null, ...array._physicalBuffers.skip(1)],
    array.children,
    array.dictionary,
    array._owner ?? array,
  );
  return unmasked._rawValue(index)!;
}

_DiffFormat? _diffFormatter(DataType type) {
  switch (type) {
    case BooleanType():
      return (a, i, out) =>
          out.write((_physicalValue(a, i) as _BooleanValue).value);
    case IntegerType():
      return (a, i, out) =>
          out.write((_physicalValue(a, i) as _IntegerValue).value);
    case FloatingType():
      return (a, i, out) =>
          out.write(_formatG(_physicalValue(a, i) as _FloatingValue));
    case DecimalType(:final scale):
      return (a, i, out) => out.write(
        _formatDecimal((_physicalValue(a, i) as _DecimalValue).unscaled, scale),
      );
    case DateType(:final unit):
      return (a, i, out) {
        final v = (_physicalValue(a, i) as _TemporalValue).value;
        final days = unit == DateUnit.day
            ? v.toInt()
            : _diffFloorDiv(v, BigInt.from(86400000)).toInt();
        out.write(_diffCivilDate(days));
      };
    case TimeType(:final unit):
      return (a, i, out) => out.write(
        _clockTime((_physicalValue(a, i) as _TemporalValue).value, unit),
      );
    case TimestampType(:final unit):
      return (a, i, out) {
        final v = (_physicalValue(a, i) as _TemporalValue).value;
        final perDay = _diffUnitsPerSecond(unit) * BigInt.from(86400);
        final days = _diffFloorDiv(v, perDay);
        out
          ..write(_diffCivilDate(days.toInt()))
          ..write(' ')
          ..write(_clockTime(v - days * perDay, unit));
      };
    case IntervalType(:final unit):
      if (unit == IntervalUnit.yearMonth) return null;
      return (a, i, out) {
        final v = (_physicalValue(a, i) as _IntervalValue).value;
        out.write(
          unit == IntervalUnit.dayTime
              ? '${v.days}d${v.milliseconds}ms'
              : '${v.months}M${v.days}d${v.nanoseconds}ns',
        );
      };
    case Utf8Type():
      return (a, i, out) {
        final v = _physicalValue(a, i) as _StringValue;
        out
          ..write('"')
          ..write(_escapeDiff(v.value))
          ..write('"');
      };
    case BinaryType() || FixedSizeBinaryType():
      return (a, i, out) {
        for (final b in (_physicalValue(a, i) as _BinaryValue).bytes) {
          out.write(b.toRadixString(16).padLeft(2, '0').toUpperCase());
        }
      };
    case ListType(:final view) when !view:
    case FixedSizeListType() || MapType():
      final child = _diffFormatter(_childFields(type).single.type);
      if (child == null) return null;
      return (a, i, out) {
        final (start, size) = _childRange(a, i);
        out.write('[');
        for (var k = 0; k < size; k++) {
          if (k != 0) out.write(', ');
          child(a.children[0], start + k, out);
        }
        out.write(']');
      };
    case StructType(:final fields):
      final children = [for (final f in fields) _diffFormatter(f.type)];
      if (children.contains(null)) return null;
      return (a, i, out) {
        out.write('{');
        var printed = 0;
        for (var c = 0; c < fields.length; c++) {
          if (printed != 0) out.write(', ');
          final child = a.children[c];
          if (!child._isValid(a.offset + i)) continue;
          printed++;
          out.write('${fields[c].name}: ');
          children[c]!(child, a.offset + i, out);
        }
        out.write('}');
      };
    case UnionType(:final fields, :final typeIds):
      final children = [for (final f in fields) _diffFormatter(f.type)];
      if (children.contains(null)) return null;
      return (a, i, out) {
        final (c, position) = _unionSlot(a, type, a.offset + i);
        out.write('{${typeIds[c]}: ');
        final child = a.children[c];
        child._isValid(position)
            ? children[c]!(child, position, out)
            : out.write('null');
        out.write('}');
      };
    default:
      return null;
  }
}

BigInt _diffFloorDiv(BigInt a, BigInt b) {
  final q = a ~/ b;
  return (a.isNegative != b.isNegative && q * b != a) ? q - BigInt.one : q;
}

BigInt _diffUnitsPerSecond(TimeUnit unit) => BigInt.from(switch (unit) {
  TimeUnit.second => 1,
  TimeUnit.millisecond => 1000,
  TimeUnit.microsecond => 1000000,
  TimeUnit.nanosecond => 1000000000,
});

String _diffTwo(int v) => v.toString().padLeft(2, '0');

/// `%T` of a non-negative duration in [unit], with sub-second digits.
String _clockTime(BigInt value, TimeUnit unit) {
  final perSecond = _diffUnitsPerSecond(unit);
  final seconds = _diffFloorDiv(value, perSecond);
  final fraction = (value - seconds * perSecond).toInt();
  final s = seconds.toInt();
  final text =
      '${_diffTwo(s ~/ 3600)}:${_diffTwo(s % 3600 ~/ 60)}:${_diffTwo(s % 60)}';
  if (unit == TimeUnit.second) return text;
  final digits = perSecond.toString().length - 1;
  return '$text.${fraction.toString().padLeft(digits, '0')}';
}

/// `%F` of [days] since the Unix epoch (proleptic Gregorian).
String _diffCivilDate(int days) {
  final z = days + 719468;
  final era = (z >= 0 ? z : z - 146096) ~/ 146097;
  final doe = z - era * 146097;
  final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
  final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
  final mp = (5 * doy + 2) ~/ 153;
  final d = doy - (153 * mp + 2) ~/ 5 + 1;
  final m = mp < 10 ? mp + 3 : mp - 9;
  final y = yoe + era * 400 + (m <= 2 ? 1 : 0);
  final year = y < 0
      ? '-${(-y).toString().padLeft(4, '0')}'
      : y.toString().padLeft(4, '0');
  return '$year-${_diffTwo(m)}-${_diffTwo(d)}';
}

String _escapeDiff(String value) {
  final out = StringBuffer();
  for (final unit in value.codeUnits) {
    switch (unit) {
      case 0x22:
        out.write(r'\"');
      case 0x5c:
        out.write(r'\\');
      case 0x0a:
        out.write(r'\n');
      case 0x0d:
        out.write(r'\r');
      case 0x09:
        out.write(r'\t');
      default:
        out.writeCharCode(unit);
    }
  }
  return out.toString();
}

/// C++ `std::ostream` default (`%g`, precision 6) formatting.
String _formatG(_FloatingValue raw) {
  final v = _floating(raw);
  final negative = raw.bits >> (raw.bitWidth - 1) == BigInt.one;
  if (v.isNaN) return negative ? '-nan' : 'nan';
  if (v.isInfinite) return v < 0 ? '-inf' : 'inf';
  if (v == 0) return negative ? '-0' : '0';
  final exponential = v.toStringAsExponential(5);
  final e = exponential.indexOf('e');
  final exponent = int.parse(exponential.substring(e + 1));
  String strip(String s) {
    if (!s.contains('.')) return s;
    s = s.replaceFirst(RegExp(r'0+$'), '');
    return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
  }

  if (exponent >= -4 && exponent < 6) {
    return strip(v.toStringAsFixed(5 - exponent));
  }
  final mantissa = strip(exponential.substring(0, e));
  final sign = exponent < 0 ? '-' : '+';
  return '${mantissa}e$sign${exponent.abs().toString().padLeft(2, '0')}';
}

/// Arrow `DecimalXXX::ToString(scale)`.
String _formatDecimal(BigInt unscaled, int scale) {
  final negative = unscaled.isNegative;
  final digits = unscaled.abs().toString();
  final adjustedExponent = -scale + digits.length - 1;
  String body;
  if (scale >= 0 && adjustedExponent >= -6) {
    if (scale == 0) {
      body = digits;
    } else if (digits.length > scale) {
      final point = digits.length - scale;
      body = '${digits.substring(0, point)}.${digits.substring(point)}';
    } else {
      body = '0.${digits.padLeft(scale, '0')}';
    }
  } else {
    body = digits.length > 1 ? '${digits[0]}.${digits.substring(1)}' : digits;
    body += 'E${adjustedExponent < 0 ? '-' : '+'}${adjustedExponent.abs()}';
  }
  return negative ? '-$body' : body;
}
