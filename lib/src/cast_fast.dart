part of 'core.dart';

// Casts between numbers, and between numbers and strings, straight on the
// buffers. A value that needs an error (or BigInt arithmetic) returns null,
// and the generic cast then runs and raises with its own message.

bool _fastNumber(DataType type) =>
    type is IntegerType && type.bitWidth <= 64 ||
    type is FloatingType && type.bitWidth >= 32;

/// [source] cast to [target] on buffers, or null when not covered.
Array? _fastCast(Array source, DataType target, bool safe) {
  final from = source.type;
  if (from.runtimeType != _storageClass(from) ||
      target.runtimeType != _storageClass(target)) {
    return null;
  }
  final validity = source.nullCount == 0 ? null : _visibleValidity(source);
  if (_fastNumber(from) && _fastNumber(target)) {
    return _castNumbers(source, target, safe, validity);
  }
  if (_fastNumber(from) && target is Utf8Type && !_isView(target)) {
    return _numbersToStrings(source, target, validity);
  }
  if (from is Utf8Type && _fastNumber(target)) {
    return _stringsToNumbers(source, target, validity);
  }
  return null;
}

Type _storageClass(DataType type) => switch (type) {
  IntegerType() => IntegerType,
  FloatingType() => FloatingType,
  Utf8Type() => Utf8Type,
  _ => Null,
};

bool _validAt(Uint8List? validity, int i) =>
    validity == null || _bitAt(validity, i);

/// Whether [v] fits [type]; uint64 values beyond int64 are not expected.
bool _fitsInteger(int v, IntegerType type) {
  final bits = type.bitWidth;
  if (!type.signed) return v >= 0 && (bits == 64 || v < 1 << bits);
  return bits == 64 || (v >= -(1 << (bits - 1)) && v < 1 << (bits - 1));
}

Array? _castNumbers(
  Array source,
  DataType target,
  bool safe,
  Uint8List? validity,
) {
  final from = source.type;
  final n = source.length;
  if (from is IntegerType) {
    final values = _int64s(source);
    for (var i = 0; i < n; i++) {
      if (!_validAt(validity, i)) {
        values[i] = 0;
      } else if (!from.signed && values[i] < 0) {
        return null;
      }
    }
    if (target is IntegerType) {
      if (safe) {
        for (var i = 0; i < n; i++) {
          if (!_fitsInteger(values[i], target)) return null;
        }
      }
      return _fromInt64s(target, values, validity);
    }
    final bound = (target as FloatingType).bitWidth == 32 ? 1 << 24 : 1 << 53;
    final out = Float64List(n);
    for (var i = 0; i < n; i++) {
      final v = values[i];
      if (safe && (v > bound || v < -bound)) return null;
      out[i] = v.toDouble();
    }
    return _fromFloat64s(target, out, validity);
  }
  final values = _float64s(source);
  if (target is FloatingType) {
    return _fromFloat64s(target, values, validity);
  }
  final type = target as IntegerType;
  final out = Int64List(n);
  for (var i = 0; i < n; i++) {
    if (!_validAt(validity, i)) continue;
    final d = values[i];
    if (!d.isFinite || d.abs() >= 9223372036854775808.0) return null;
    if (safe && d.truncateToDouble() != d) return null;
    final v = d.toInt();
    if (safe && !_fitsInteger(v, type)) return null;
    out[i] = v;
  }
  return _fromInt64s(type, out, validity);
}

Array? _numbersToStrings(Array source, Utf8Type target, Uint8List? validity) {
  final from = source.type;
  final n = source.length;
  final texts = List<String>.filled(n, '');
  if (from is IntegerType) {
    final values = _int64s(source);
    for (var i = 0; i < n; i++) {
      if (!_validAt(validity, i)) continue;
      if (!from.signed && values[i] < 0) return null;
      texts[i] = values[i].toString();
    }
  } else {
    final values = _float64s(source);
    final float32 = (from as FloatingType).bitWidth == 32;
    final bits = float32 ? Uint32List.view(Float32List(1).buffer) : null;
    final scratch = bits == null ? null : Float32List.view(bits.buffer);
    for (var i = 0; i < n; i++) {
      if (!_validAt(validity, i)) continue;
      final d = values[i];
      if (scratch != null) scratch[0] = d;
      texts[i] = _formatDouble(d, float32Bits: bits?[0]);
    }
  }
  var total = 0;
  for (final text in texts) {
    total += text.length;
  }
  final width = _offsetSize(target);
  if (width == 4 && total > 0x7fffffff) return null;
  final offsets = Uint8List((n + 1) * width);
  final offsetData = ByteData.sublistView(offsets);
  final bytes = Uint8List(total);
  var position = 0;
  for (var i = 0; i < n; i++) {
    // Number text is ASCII.
    final text = texts[i];
    for (var j = 0; j < text.length; j++) {
      bytes[position++] = text.codeUnitAt(j);
    }
    _setOffset(offsetData, i + 1, width, position);
  }
  return _owned(target, n, [validity, offsets, bytes]);
}

Array _stringsToNumbers(Array source, DataType target, Uint8List? validity) {
  final n = source.length;
  final view = _isView(source.type);
  final data = view ? null : source._physicalBuffers[2]!;
  if (target is IntegerType) {
    final out = Int64List(n);
    for (var i = 0; i < n; i++) {
      if (!_validAt(validity, i)) continue;
      final slot = source.offset + i;
      final bytes = data ?? _viewBytes(source, slot);
      final start = data == null ? 0 : source._offsetAt(slot);
      final end = data == null ? bytes.length : source._offsetAt(slot + 1);
      out[i] =
          _parseDecimalBytes(bytes, start, end, target) ??
          _parseIntegerText(
            const Utf8Decoder().convert(bytes, start, end),
            target,
          ).toSigned(64).toInt();
    }
    return _fromInt64s(target, out, validity);
  }
  final type = target as FloatingType;
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    if (!_validAt(validity, i)) continue;
    final slot = source.offset + i;
    final bytes = data ?? _viewBytes(source, slot);
    final start = data == null ? 0 : source._offsetAt(slot);
    final end = data == null ? bytes.length : source._offsetAt(slot + 1);
    final text = const Utf8Decoder().convert(bytes, start, end);
    out[i] = _isPlainFloat(bytes, start, end)
        ? double.parse(text)
        : _parseFloatText(text, type);
  }
  return _fromFloat64s(type, out, validity);
}

/// `-?[0-9]{1,18}` in `bytes[start, end)` within [type], else null.
int? _parseDecimalBytes(Uint8List bytes, int start, int end, IntegerType type) {
  final negative = start < end && bytes[start] == 0x2d;
  var i = negative ? start + 1 : start;
  if (i == end || end - i > 18 || negative && !type.signed) return null;
  var v = 0;
  for (; i < end; i++) {
    final d = bytes[i] - 0x30;
    if (d < 0 || d > 9) return null;
    v = v * 10 + d;
  }
  if (negative) v = -v;
  return _fitsInteger(v, type) ? v : null;
}

/// Whether `bytes[start, end)` is `[+-]?(d+.?d*|.d+)([eE][+-]?d+)?`, which
/// `double.parse` reads as Arrow does.
bool _isPlainFloat(Uint8List bytes, int start, int end) {
  var i = start;
  bool digit(int k) => k < end && bytes[k] >= 0x30 && bytes[k] <= 0x39;
  if (i < end && (bytes[i] == 0x2b || bytes[i] == 0x2d)) i++;
  var digits = 0;
  while (digit(i)) {
    i++;
    digits++;
  }
  if (i < end && bytes[i] == 0x2e) {
    i++;
    while (digit(i)) {
      i++;
      digits++;
    }
  }
  if (digits == 0) return false;
  if (i < end && (bytes[i] | 0x20) == 0x65) {
    i++;
    if (i < end && (bytes[i] == 0x2b || bytes[i] == 0x2d)) i++;
    if (!digit(i)) return false;
    while (digit(i)) {
      i++;
    }
  }
  return i == end;
}
