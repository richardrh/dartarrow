part of 'core.dart';

// Numeric compute functions beyond arithmetic: libm functions, rounding,
// powers, modulo, bit operations, shifts, float predicates and the
// element-wise minimum and maximum.

/// PyArrow's `RoundOptions`: round to [ndigits] decimal digits (negative
/// rounds to tens, hundreds, ...) by [roundMode].
final class RoundOptions extends FunctionOptions {
  RoundOptions({this.ndigits = 0, this.roundMode = 'half_to_even'}) {
    _roundMode(roundMode);
  }
  final int ndigits;
  final String roundMode;
}

/// PyArrow's `RoundToMultipleOptions`: round to a positive [multiple] (a
/// number or Scalar) by [roundMode].
final class RoundToMultipleOptions extends FunctionOptions {
  RoundToMultipleOptions({
    this.multiple = 1.0,
    this.roundMode = 'half_to_even',
  }) {
    _roundMode(roundMode);
  }
  final Object multiple;
  final String roundMode;
}

/// PyArrow's `RoundBinaryOptions` of `round_binary`.
final class RoundBinaryOptions extends FunctionOptions {
  RoundBinaryOptions({this.roundMode = 'half_to_even'}) {
    _roundMode(roundMode);
  }
  final String roundMode;
}

/// PyArrow's `ElementWiseAggregateOptions` of `min_element_wise` and
/// `max_element_wise`: without [skipNulls] a null makes the row null.
final class ElementWiseAggregateOptions extends FunctionOptions {
  const ElementWiseAggregateOptions({this.skipNulls = true});
  final bool skipNulls;
}

enum _RoundMode {
  down,
  up,
  towardsZero,
  towardsInfinity,
  halfDown,
  halfUp,
  halfTowardsZero,
  halfTowardsInfinity,
  halfToEven,
  halfToOdd;

  bool get half => index >= halfDown.index;
}

_RoundMode _roundMode(String name) => switch (name) {
  'down' => _RoundMode.down,
  'up' => _RoundMode.up,
  'towards_zero' => _RoundMode.towardsZero,
  'towards_infinity' => _RoundMode.towardsInfinity,
  'half_down' => _RoundMode.halfDown,
  'half_up' => _RoundMode.halfUp,
  'half_towards_zero' => _RoundMode.halfTowardsZero,
  'half_towards_infinity' => _RoundMode.halfTowardsInfinity,
  'half_to_even' => _RoundMode.halfToEven,
  'half_to_odd' => _RoundMode.halfToOdd,
  _ => throw ArgumentError('"$name" is not a valid round mode'),
};

_RoundMode _modeOf(FunctionOptions? options) => _roundMode(switch (options) {
  RoundOptions(:final roundMode) ||
  RoundToMultipleOptions(:final roundMode) ||
  RoundBinaryOptions(:final roundMode) => roundMode,
  _ => 'half_to_even',
});

// ------------------------------------------------------------ libm --

const _ln2 = 0.6931471805599453;
const _ln10 = 2.302585092994046;

double _expm1(double x) {
  if (x == 0) return x;
  if (x.abs() < 1e-5) return x + x * x / 2 + x * x * x / 6;
  final u = math.exp(x);
  if (u == 1) return x;
  final um1 = u - 1;
  if (um1 == -1) return -1;
  if (u.isInfinite) return u;
  return um1 * x / math.log(u);
}

double _log1p(double x) {
  if (x < -1) return double.nan;
  final u = 1 + x;
  if (u == 1) return x;
  if (u.isInfinite) return u;
  return math.log(u) * x / (u - 1);
}

double _log2(double x) {
  if (!(x > 0) || x.isInfinite) return math.log(x) / _ln2;
  final r = math.log(x) / _ln2;
  final n = r.roundToDouble();
  return (r - n).abs() < 1e-9 && math.pow(2.0, n) == x ? n : r;
}

double _log10(double x) {
  if (!(x > 0) || x.isInfinite) return math.log(x) / _ln10;
  final r = math.log(x) / _ln10;
  final n = r.roundToDouble();
  return (r - n).abs() < 1e-9 && n.abs() <= 22 && math.pow(10.0, n) == x
      ? n
      : r;
}

double _sinh(double x) {
  if (x == 0) return x;
  final a = x.abs();
  if (a > 709) {
    final h = math.exp(a / 2);
    return (h / 2 * h) * x.sign;
  }
  final e = _expm1(a);
  return (a < 1 ? (e + e / (e + 1)) / 2 : (math.exp(a) - math.exp(-a)) / 2) *
      (x < 0 ? -1 : 1);
}

double _cosh(double x) {
  final a = x.abs();
  if (a > 709) {
    final h = math.exp(a / 2);
    return h / 2 * h;
  }
  if (a < 1e-8) return 1;
  final e = math.exp(a);
  return (e + 1 / e) / 2;
}

double _tanh(double x) {
  final a = x.abs();
  if (a > 22) return x.isNaN ? x : x.sign;
  if (a == 0) return x;
  final e = _expm1(2 * a);
  final r = e / (e + 2);
  return x < 0 ? -r : r;
}

double _asinh(double x) {
  final a = x.abs();
  if (a == 0 || x.isNaN || a.isInfinite) return x;
  final r = a > 1e8
      ? math.log(a) + _ln2
      : _log1p(a + a * a / (1 + math.sqrt(1 + a * a)));
  return x < 0 ? -r : r;
}

double _acosh(double x) {
  if (x < 1) return double.nan;
  if (x > 1e8) return math.log(x) + _ln2;
  final t = x - 1;
  return _log1p(t + math.sqrt(2 * t + t * t));
}

double _atanh(double x) {
  final a = x.abs();
  if (a > 1) return double.nan;
  if (a == 0) return x;
  final r = a < 0.5
      ? 0.5 * _log1p(2 * a + 2 * a * a / (1 - a))
      : 0.5 * _log1p(2 * a / (1 - a));
  return x < 0 ? -r : r;
}

double _hypot(double x, double y) {
  if (x.isInfinite || y.isInfinite) return double.infinity;
  final a = x.abs();
  final b = y.abs();
  final big = math.max(a, b);
  final small = math.min(a, b);
  if (big == 0 || big.isNaN || small.isNaN) return big + small;
  final r = small / big;
  return big * math.sqrt(1 + r * r);
}

ArrowInvalid _domainError() => ArrowInvalid('domain error');

/// The libm function [name]; [checked] raises on a domain error.
double Function(double) _libm(String name, bool checked) {
  Never zero() => throw ArrowInvalid('logarithm of zero');
  Never negative() => throw ArrowInvalid('logarithm of negative number');
  double log(double x, double Function(double) f) {
    if (checked) {
      if (x == 0) zero();
      if (x < 0) negative();
    }
    return f(x);
  }

  double ranged(double x, bool ok, double Function(double) f) {
    if (checked && !ok && !x.isNaN) throw _domainError();
    return f(x);
  }

  return switch (name) {
    'sqrt' =>
      (x) => checked && x < 0
          ? throw ArrowInvalid('square root of negative number')
          : math.sqrt(x),
    'exp' => math.exp,
    'expm1' => _expm1,
    'ln' => (x) => log(x, math.log),
    'log10' => (x) => log(x, _log10),
    'log2' => (x) => log(x, _log2),
    'log1p' => (x) {
      if (checked) {
        if (x == -1) zero();
        if (x < -1) negative();
      }
      return _log1p(x);
    },
    'sin' => (x) => ranged(x, !x.isInfinite, math.sin),
    'cos' => (x) => ranged(x, !x.isInfinite, math.cos),
    'tan' => (x) => ranged(x, !x.isInfinite, math.tan),
    'asin' => (x) => ranged(x, x.abs() <= 1, math.asin),
    'acos' => (x) => ranged(x, x.abs() <= 1, math.acos),
    'atan' => math.atan,
    'sinh' => _sinh,
    'cosh' => _cosh,
    'tanh' => _tanh,
    'asinh' => _asinh,
    'acosh' => (x) => ranged(x, x >= 1, _acosh),
    'atanh' => (x) => ranged(x, x.abs() < 1, _atanh),
    _ => throw StateError(name),
  };
}

/// Integers, decimals and dictionaries of them as float64; float32 and
/// float64 as they are; null for other types.
Array? _floatOperand(Array array) {
  final decoded = array._storage is DictionaryType
      ? _dictionaryDecode(array)
      : array;
  final type = decoded._storage;
  if (_isWideFloat(type)) return decoded;
  if (_isInteger(type) || type is DecimalType) {
    return _castArray(decoded, float64());
  }
  return null;
}

/// Applies [f] to the valid doubles of [array], keeping its float type.
Array _mapDoubles(Array array, double Function(double) f) {
  final validity = _jointValidity([_Operand(array, 1)], array.length);
  final values = _float64s(array);
  for (var i = 0; i < values.length; i++) {
    if (validity == null || _bitAt(validity, i)) values[i] = f(values[i]);
  }
  return _fromFloat64s(array.type, values, validity);
}

Array _unaryMath(String name, Array input) {
  if (input.type is NullType) return input;
  final checked = name.endsWith('_checked');
  final array = _floatOperand(input);
  if (array == null) throw _noKernel(name, [input.type]);
  return _mapDoubles(array, _libm(name.replaceFirst('_checked', ''), checked));
}

/// Two float operands of a binary libm function, in their common type.
(_Operand, _Operand, DataType)? _floatPair(_Operand left, _Operand right) {
  var l = left.decoded();
  var r = right.decoded();
  if (l.type is NullType && r.type is NullType) return null;
  if (l.type is NullType) l = l.cast(r.type);
  if (r.type is NullType) r = r.cast(l.type);
  DataType widen(DataType t) =>
      _isInteger(t) || t is DecimalType ? float64() : t;
  final a = widen(l.type);
  final b = widen(r.type);
  if (!_isWideFloat(a) || !_isWideFloat(b)) return (l, r, const NullType());
  final out = a == float64() || b == float64() ? float64() : float32();
  return (l.cast(out), r.cast(out), out);
}

Array _binaryMath(String name, _Operand left, _Operand right, int length) {
  final pair = _floatPair(left, right);
  if (pair == null) return _nullArray(const NullType(), length);
  final (l, r, out) = pair;
  if (out is NullType) throw _noKernel(name, [left.type, right.type]);
  final validity = _jointValidity([l, r], length);
  final a = _float64s(l.array);
  final b = _float64s(r.array);
  final checked = name.endsWith('_checked');
  final double Function(double, double) f = switch (name) {
    'atan2' => math.atan2,
    'hypot' => _hypot,
    'power' || 'power_checked' => (x, y) => math.pow(x, y).toDouble(),
    _ => (x, base) {
      if (checked) {
        if (x == 0 || base == 0) throw ArrowInvalid('logarithm of zero');
        if (x < 0 || base < 0) {
          throw ArrowInvalid('logarithm of negative number');
        }
      }
      if (x == 0) return base <= 0 ? double.nan : double.negativeInfinity;
      if (x < 0) return double.nan;
      return math.log(x) / math.log(base);
    },
  };
  final values = Float64List(length);
  for (var i = 0; i < length; i++) {
    if (validity == null || _bitAt(validity, i)) {
      values[i] = f(a[i * l.stride], b[i * r.stride]);
    }
  }
  return _fromFloat64s(out, values, validity);
}

// ------------------------------------------------------- predicates --

Array _floatPredicate(String name, Array input) {
  final array = input._storage is DictionaryType ? null : input;
  final type = array?._storage;
  if (type == null ||
      !(type is NullType ||
          type is FloatingType ||
          _isInteger(type) ||
          _isWideDecimal(type) ||
          type is DurationType)) {
    throw _noKernel(name, [input.type]);
  }
  final n = input.length;
  if (type is NullType) {
    return _booleans(n, Uint8List((n + 7) ~/ 8), (_) => false);
  }
  final validity = _jointValidity([_Operand(input, 1)], n);
  if (type is! FloatingType) {
    return _booleans(n, validity, (_) => name == 'is_finite');
  }
  final values = type.bitWidth == 16
      ? Float64List.fromList([
          for (var i = 0; i < n; i++)
            switch (input._rawValue(i)) {
              final _FloatingValue f => _floating(f),
              _ => 0.0,
            },
        ])
      : _float64s(input);
  return _booleans(
    n,
    validity,
    name == 'is_finite'
        ? (i) => values[i].isFinite
        : (i) => values[i].isInfinite,
  );
}

Array _trueUnlessNull(Array input) {
  final n = input.length;
  final valid = input.isValid();
  return _booleans(
    n,
    input.nullCount == 0 ? null : valid._physicalBuffers[1],
    (_) => true,
  );
}

// --------------------------------------------------------- rounding --

/// [value] rounded to an integer by [mode], with the halfway rule only
/// when [value] lies exactly halfway.
double _roundDouble(double value, _RoundMode mode) {
  final rounded = _roundDoubleMagnitude(value, mode);
  return rounded == 0 && value.isNegative ? -0.0 : rounded;
}

double _roundDoubleMagnitude(double value, _RoundMode mode) {
  final floor = value.floorToDouble();
  final frac = value - floor;
  if (mode.half && frac != 0.5) return value.roundToDouble();
  return switch (mode) {
    _RoundMode.down => floor,
    _RoundMode.up => value.ceilToDouble(),
    _RoundMode.towardsZero => value.truncateToDouble(),
    _RoundMode.towardsInfinity => value < 0 ? floor : value.ceilToDouble(),
    _RoundMode.halfDown => floor,
    _RoundMode.halfUp => floor + 1,
    _RoundMode.halfTowardsZero => value < 0 ? floor + 1 : floor,
    _RoundMode.halfTowardsInfinity => value < 0 ? floor : floor + 1,
    _RoundMode.halfToEven => floor % 2 == 0 ? floor : floor + 1,
    _RoundMode.halfToOdd => floor % 2 == 0 ? floor + 1 : floor,
  };
}

/// The integer [value] (a BigInt) rounded to a multiple of [m] by [mode].
BigInt _roundBig(BigInt value, BigInt m, _RoundMode mode) {
  var remainder = value % m; // non-negative
  if (remainder == BigInt.zero) return value;
  final lower = value - remainder;
  final upper = lower + m;
  final twice = remainder * BigInt.two;
  final negative = value.isNegative;
  if (mode.half && twice != m) return twice < m ? lower : upper;
  final lowerEven = (lower ~/ m).isEven;
  return switch (mode) {
    _RoundMode.down || _RoundMode.halfDown => lower,
    _RoundMode.up || _RoundMode.halfUp => upper,
    _RoundMode.towardsZero ||
    _RoundMode.halfTowardsZero => negative ? upper : lower,
    _RoundMode.towardsInfinity ||
    _RoundMode.halfTowardsInfinity => negative ? lower : upper,
    _RoundMode.halfToEven => lowerEven ? lower : upper,
    _RoundMode.halfToOdd => lowerEven ? upper : lower,
  };
}

final Float32List _f32 = Float32List(1);
double _toFloat32(double x) => (_f32..[0] = x)[0];

/// Arrow's float `Round`: scale by 10^[ndigits], round, scale back.
double _roundDigits(double x, int ndigits, _RoundMode mode, bool single) {
  if (!x.isFinite) return x;
  double f(double v) => single ? _toFloat32(v) : v;
  final pow10 = f(math.pow(10.0, ndigits.abs()).toDouble());
  var value = f(ndigits >= 0 ? x * pow10 : x / pow10);
  if (value - value.floorToDouble() == 0) return x;
  value = _roundDouble(value, mode);
  value = f(ndigits > 0 ? value / pow10 : value * pow10);
  if (!value.isFinite) throw ArrowInvalid('overflow occurred during rounding');
  return value;
}

/// Floats, integers, wide decimals and dictionaries of them for the
/// rounding functions; integers become float64 unless [keepIntegers].
Array? _roundOperand(Array input, {required bool keepIntegers}) {
  final array = input._storage is DictionaryType
      ? _dictionaryDecode(input)
      : input;
  final type = array._storage;
  if (_isWideFloat(type) || _isWideDecimal(type)) return array;
  if (_isInteger(type)) {
    return keepIntegers ? array : _castArray(array, float64());
  }
  return null;
}

Array _floorCeilTrunc(String name, Array input) {
  if (input.type is NullType) return input;
  final array = _roundOperand(input, keepIntegers: false);
  if (array == null) throw _noKernel(name, [input.type]);
  final mode = switch (name) {
    'floor' => _RoundMode.down,
    'ceil' => _RoundMode.up,
    _ => _RoundMode.towardsZero,
  };
  final type = array.type;
  if (type is DecimalType) {
    return _roundDecimals(array, List.filled(array.length, 0), mode, true);
  }
  return _mapDoubles(array, (x) => x.isFinite ? _roundDouble(x, mode) : x);
}

/// Decimals rounded to [digits] (per row) fractional digits.
Array _roundDecimals(
  Array array,
  List<int?> digits,
  _RoundMode mode,
  bool fixedScale,
) {
  final type = array.type as DecimalType;
  final validity = _jointValidity([_Operand(array, 1)], array.length);
  final values = _bigInts(array);
  final limit = BigInt.from(10).pow(type.precision);
  for (var i = 0; i < values.length; i++) {
    if (validity != null && !_bitAt(validity, i)) continue;
    final nd = digits[i]!;
    final pow = type.scale - nd;
    if (pow >= type.precision) {
      throw ArrowInvalid(
        'Rounding to $nd digits will not fit in precision of $type',
      );
    }
    if (pow <= 0) continue;
    final rounded = _roundBig(values[i], BigInt.from(10).pow(pow), mode);
    // Arrow drops the overflow status and keeps a zero.
    values[i] = rounded.abs() >= limit ? BigInt.zero : rounded;
  }
  return _fromBigInts(type, values, validity);
}

/// Integers of [array] rounded to multiples of [multiples] (per row).
Array _roundIntegers(
  Array array,
  BigInt? Function(int) multiples,
  _RoundMode mode,
  Uint8List? validity,
) {
  final type = array._storage as IntegerType;
  final values = _bigInts(array);
  final bits = type.bitWidth;
  final lo = type.signed ? -(BigInt.one << (bits - 1)) : BigInt.zero;
  final hi = type.signed
      ? (BigInt.one << (bits - 1)) - BigInt.one
      : (BigInt.one << bits) - BigInt.one;
  for (var i = 0; i < values.length; i++) {
    if (validity != null && !_bitAt(validity, i)) continue;
    final m = multiples(i);
    if (m == null || m == BigInt.one) continue;
    final rounded = _roundBig(values[i], m, mode);
    if (rounded < lo || rounded > hi) {
      throw ArrowInvalid(
        'Rounding ${values[i]} ${rounded > values[i] ? 'up' : 'down'} to '
        'multiples of $m would overflow',
      );
    }
    values[i] = rounded;
  }
  return _fromBigInts(array.type, values, validity);
}

/// 10^-[ndigits] for an integer type, or null when nothing rounds.
BigInt? _integerMultiple(IntegerType type, int ndigits) {
  if (ndigits >= 0) return null;
  final m = BigInt.from(10).pow(-ndigits);
  final max = type.signed
      ? (BigInt.one << (type.bitWidth - 1)) - BigInt.one
      : (BigInt.one << type.bitWidth) - BigInt.one;
  if (m > max) {
    throw ArrowInvalid(
      'Rounding to $ndigits digits is out of range for type $type',
    );
  }
  return m;
}

Array _round(Array input, FunctionOptions? options) {
  if (options != null && options is! RoundOptions) {
    throw _wrongOptions('round', options);
  }
  final mode = _modeOf(options);
  final ndigits = options is RoundOptions ? options.ndigits : 0;
  if (input.type is NullType) return input;
  final array = _roundOperand(input, keepIntegers: true);
  if (array == null) throw _noKernel('round', [input.type]);
  final type = array.type;
  if (type is DecimalType) {
    return _roundDecimals(
      array,
      List.filled(array.length, ndigits),
      mode,
      true,
    );
  }
  if (type is IntegerType) {
    final m = _integerMultiple(type, ndigits);
    return _roundIntegers(
      array,
      (_) => m,
      mode,
      _jointValidity([_Operand(array, 1)], array.length),
    );
  }
  final single = (type as FloatingType).bitWidth == 32;
  return _mapDoubles(array, (x) => _roundDigits(x, ndigits, mode, single));
}

Array _roundToMultiple(Array input, FunctionOptions? options) {
  if (options != null && options is! RoundToMultipleOptions) {
    throw _wrongOptions('round_to_multiple', options);
  }
  final mode = _modeOf(options);
  final Object multiple = options is RoundToMultipleOptions
      ? options.multiple
      : 1.0;
  if (input.type is NullType) return input;
  final array = _roundOperand(input, keepIntegers: true);
  if (array == null) throw _noKernel('round_to_multiple', [input.type]);
  final type = array.type;
  if (type is DecimalType && type.scale < 0) {
    // Arrow fails to cast an integer multiple to a negative scale, and a
    // float one fails on the first value.
    if (multiple is double && array.nullCount == array.length) return array;
    throw ArrowInvalid('Scale must be non-negative');
  }
  final m = _castScalar(multiple is Scalar ? multiple : scalar(multiple), type);
  if (!m.isValid) {
    throw ArrowInvalid('Rounding multiple must be non-null and valid');
  }
  final raw = m._rawValue;
  final validity = _jointValidity([_Operand(array, 1)], array.length);
  if (type is DecimalType) {
    final unscaled = (raw! as _DecimalValue).unscaled;
    if (unscaled <= BigInt.zero) {
      throw ArrowInvalid('Rounding multiple must be positive');
    }
    final values = _bigInts(array);
    final limit = BigInt.from(10).pow(type.precision);
    for (var i = 0; i < values.length; i++) {
      if (validity != null && !_bitAt(validity, i)) continue;
      final rounded = _roundBig(values[i], unscaled, mode);
      // Arrow drops the overflow status and keeps a zero.
      values[i] = rounded.abs() >= limit ? BigInt.zero : rounded;
    }
    return _fromBigInts(type, values, validity);
  }
  if (type is IntegerType) {
    final value = (raw! as _IntegerValue).value;
    if (value <= BigInt.zero) {
      throw ArrowInvalid('Rounding multiple must be positive');
    }
    return _roundIntegers(array, (_) => value, mode, validity);
  }
  final step = _floating(raw! as _FloatingValue);
  if (!(step > 0)) throw ArrowInvalid('Rounding multiple must be positive');
  final single = (type as FloatingType).bitWidth == 32;
  double f(double v) => single ? _toFloat32(v) : v;
  return _mapDoubles(array, (x) {
    if (!x.isFinite) return x;
    var value = f(x / step);
    if (value - value.floorToDouble() == 0) return x;
    value = f(_roundDouble(value, mode) * step);
    if (!value.isFinite) {
      throw ArrowInvalid('overflow occurred during rounding');
    }
    return value;
  });
}

/// [scalar] as [type], with PyArrow's safe cast rules.
Scalar _castScalar(Scalar value, DataType type) =>
    value.type == type ? value : _arrayOf([value], value.type).cast(type)[0];

Array _roundBinary(
  _Operand left,
  _Operand right,
  int length,
  FunctionOptions? options,
) {
  if (options != null && options is! RoundBinaryOptions) {
    throw _wrongOptions('round_binary', options);
  }
  final mode = _modeOf(options);
  final noKernel = _noKernel('round_binary', [left.type, right.type]);
  var l = left.decoded();
  var r = right.decoded();
  if (l.type is NullType) {
    if (r.type is NullType) return _nullArray(const NullType(), length);
    throw noKernel;
  }
  final digitsType = r.type;
  final input = _roundOperand(l.array, keepIntegers: true);
  if (input == null ||
      !(digitsType is NullType ||
          digitsType is BooleanType ||
          _isInteger(digitsType) ||
          digitsType is FloatingType ||
          digitsType is DecimalType ||
          digitsType is DateType && digitsType.unit == DateUnit.day ||
          digitsType is TimeType && _byteWidth(digitsType) == 4 ||
          (digitsType is Utf8Type || digitsType is BinaryType))) {
    throw noKernel;
  }
  l = _Operand(input, l.stride);
  r = r.cast(int32());
  final validity = _jointValidity([l, r], length);
  final digits = _int64s(r.array);
  final type = input.type;
  final full = l.stride == 1
      ? input
      : _takeArray(input, List.filled(length, 0));
  List<int?> perRow() => [
    for (var i = 0; i < length; i++) digits[i * r.stride],
  ];
  if (type is DecimalType) {
    final rounded = _roundDecimals(
      validity == null ? full : _withValidity(full, validity),
      perRow(),
      mode,
      true,
    );
    return rounded;
  }
  if (type is IntegerType) {
    return _roundIntegers(
      full,
      (i) => _integerMultiple(type, digits[i * r.stride]),
      mode,
      validity,
    );
  }
  final single = (type as FloatingType).bitWidth == 32;
  final values = _float64s(full);
  for (var i = 0; i < length; i++) {
    if (validity == null || _bitAt(validity, i)) {
      values[i] = _roundDigits(values[i], digits[i * r.stride], mode, single);
    }
  }
  return _fromFloat64s(type, values, validity);
}

/// [array] with its validity replaced by [validity].
Array _withValidity(Array array, Uint8List? validity) {
  final values = _bigInts(array);
  return _fromBigInts(array.type, values, validity);
}

// -------------------------------------------- integer bit operations --

/// Both operands cast to their common integer type, or null for nulls.
(_Operand, _Operand, IntegerType)? _integerPair(
  String name,
  _Operand left,
  _Operand right,
) {
  if (left.type is DecimalType || right.type is DecimalType) {
    throw ArrowInvalid('Invalid decimal function: $name');
  }
  var l = left.decoded();
  var r = right.decoded();
  if (l.type is NullType && r.type is NullType) return null;
  if (l.type is NullType) l = l.cast(r.type);
  if (r.type is NullType) r = r.cast(l.type);
  final common = _isInteger(l.type) && _isInteger(r.type)
      ? _commonNumeric(l.type, r.type)
      : null;
  if (common is! IntegerType) throw _noKernel(name, [left.type, right.type]);
  return (l.cast(common), r.cast(common), common);
}

Array _bitwise(String name, _Operand left, _Operand right, int length) {
  final pair = _integerPair(name, left, right);
  if (pair == null) return _nullArray(const NullType(), length);
  final (l, r, type) = pair;
  final validity = _jointValidity([l, r], length);
  final a = _int64s(l.array);
  final b = _int64s(r.array);
  final checked = name.endsWith('_checked');
  final bits = type.bitWidth;
  final mask = bits == 64 ? -1 : (1 << bits) - 1;
  // C++ `numeric_limits<T>::digits`: the sign bit does not count.
  final digits = type.signed ? bits - 1 : bits;
  final values = Int64List(length);
  for (var i = 0; i < length; i++) {
    if (validity != null && !_bitAt(validity, i)) continue;
    final x = a[i * l.stride];
    final y = b[i * r.stride];
    values[i] = switch (name) {
      'bit_wise_and' => x & y,
      'bit_wise_or' => x | y,
      'bit_wise_xor' => x ^ y,
      _ when y < 0 || y >= digits =>
        checked
            ? throw ArrowInvalid(
                'shift amount must be >= 0 and less than precision of type',
              )
            : x,
      'shift_left' || 'shift_left_checked' => _wrap(x << y, type),
      _ => type.signed ? x >> y : (x & mask) >>> y,
    };
  }
  return _fromInt64s(type, values, validity);
}

/// [value] wrapped into the range of [type].
int _wrap(int value, IntegerType type) {
  final bits = type.bitWidth;
  if (bits == 64) return value;
  final masked = value & ((1 << bits) - 1);
  return type.signed && masked >= 1 << (bits - 1)
      ? masked - (1 << bits)
      : masked;
}

Array _bitWiseNot(Array input) {
  if (input.type is NullType) return input;
  final array = input._storage is DictionaryType
      ? _dictionaryDecode(input)
      : input;
  final type = array._storage;
  if (!_isInteger(type)) throw _noKernel('bit_wise_not', [input.type]);
  final validity = _jointValidity([_Operand(array, 1)], array.length);
  final values = _int64s(array);
  for (var i = 0; i < values.length; i++) {
    values[i] = _wrap(~values[i], type as IntegerType);
  }
  return _fromInt64s(array.type, values, validity);
}

// ------------------------------------------------- power and modulo --

Array _power(_Operand left, _Operand right, int length, bool checked) {
  final name = checked ? 'power_checked' : 'power';
  var l = left.decoded();
  var r = right.decoded();
  if (l.type is NullType && r.type is NullType) {
    return _nullArray(const NullType(), length);
  }
  if (l.type is NullType) l = l.cast(r.type);
  if (r.type is NullType) r = r.cast(l.type);
  final common = _commonNumeric(l.type, r.type);
  if (common is FloatingType) {
    return _binaryMath('power', l.cast(common), r.cast(common), length);
  }
  if (common is IntegerType) {
    l = l.cast(common);
    r = r.cast(common);
    final validity = _jointValidity([l, r], length);
    final a = _int64s(l.array);
    final b = _int64s(r.array);
    final values = Int64List(length);
    final unsigned64 = !common.signed && common.bitWidth == 64;
    for (var i = 0; i < length; i++) {
      if (validity != null && !_bitAt(validity, i)) continue;
      final base = a[i * l.stride];
      final exponent = b[i * r.stride];
      if (exponent < 0 && common.signed) {
        throw ArrowInvalid(
          'integers to negative integer powers are not allowed',
        );
      }
      values[i] = checked
          ? _checkedPower(base, exponent, common)
          : _wrap(_wrappingPower(base, exponent, unsigned64), common);
    }
    return _fromInt64s(common, values, validity);
  }
  final pair = _floatPair(left, right);
  if (pair == null || pair.$3 is NullType) {
    throw _noKernel(name, [left.type, right.type]);
  }
  return _binaryMath('power', left, right, length);
}

/// [base]^[exponent] modulo 2^64; a uint64 exponent is unsigned.
int _wrappingPower(int base, int exponent, bool unsigned) {
  var result = 1;
  var b = base;
  var e = exponent;
  while (e != 0) {
    if (e & 1 != 0) result *= b;
    b *= b;
    e = unsigned ? e >>> 1 : e >> 1;
  }
  return result;
}

int _checkedPower(int base, int exponent, IntegerType type) {
  final bits = type.bitWidth;
  final lo = type.signed ? -(BigInt.one << (bits - 1)) : BigInt.zero;
  final hi = type.signed
      ? (BigInt.one << (bits - 1)) - BigInt.one
      : (BigInt.one << bits) - BigInt.one;
  BigInt big(int x) =>
      type.signed ? BigInt.from(x) : BigInt.from(x).toUnsigned(64);
  final b = big(base);
  final e = big(exponent);
  var result = BigInt.one;
  if (b == BigInt.zero || b == BigInt.one) {
    result = e == BigInt.zero ? BigInt.one : b;
  } else if (b == -BigInt.one) {
    result = e.isEven ? BigInt.one : -BigInt.one;
  } else if (e > BigInt.from(bits)) {
    throw _overflow();
  } else {
    result = b.pow(e.toInt());
  }
  if (result < lo || result > hi) throw _overflow();
  return result.toSigned(64).toInt();
}

/// `modulo` (sign of the divisor) or `remainder` (sign of the dividend).
Array _modulo(String name, _Operand left, _Operand right, int length) {
  final checked = name.endsWith('_checked');
  final floored = name.startsWith('modulo');
  final noKernel = _noKernel(name, [left.type, right.type]);
  var l = left.decoded();
  var r = right.decoded();
  if (l.type is NullType && r.type is NullType) {
    return _nullArray(const NullType(), length);
  }
  if (l.type is NullType) l = l.cast(r.type);
  if (r.type is NullType) r = r.cast(l.type);
  final common = _commonNumeric(l.type, r.type);
  if (common is IntegerType) {
    l = l.cast(common);
    r = r.cast(common);
    final validity = _jointValidity([l, r], length);
    final a = _int64s(l.array);
    final b = _int64s(r.array);
    final values = Int64List(length);
    final unsigned64 = !common.signed && common.bitWidth == 64;
    for (var i = 0; i < length; i++) {
      if (validity != null && !_bitAt(validity, i)) continue;
      final x = a[i * l.stride];
      final y = b[i * r.stride];
      if (y == 0) throw _divideByZero();
      if (unsigned64) {
        values[i] =
            (BigInt.from(x).toUnsigned(64) % BigInt.from(y).toUnsigned(64))
                .toSigned(64)
                .toInt();
        continue;
      }
      if (y == -1) {
        if (checked &&
            common.signed &&
            x == _int64Min >> (64 - common.bitWidth)) {
          throw _overflow();
        }
        continue;
      }
      var m = x.remainder(y);
      if (floored && m != 0 && (m < 0) != (y < 0)) m += y;
      values[i] = m;
    }
    return _fromInt64s(common, values, validity);
  }
  if (common != null) {
    l = l.cast(common);
    r = r.cast(common);
    final validity = _jointValidity([l, r], length);
    final a = _float64s(l.array);
    final b = _float64s(r.array);
    final values = Float64List(length);
    for (var i = 0; i < length; i++) {
      if (validity != null && !_bitAt(validity, i)) continue;
      final x = a[i * l.stride];
      final y = b[i * r.stride];
      if (y == 0 && checked) throw _divideByZero();
      var m = x.remainder(y);
      if (floored) {
        if (m == 0) {
          m = y.isNegative ? -0.0 : 0.0;
        } else if ((m < 0) != (y < 0)) {
          m += y;
        }
      }
      values[i] = m;
    }
    return _fromFloat64s(common, values, validity);
  }
  final a = l.type;
  final b = r.type;
  if (a is DecimalType || b is DecimalType) {
    if (left.type is DictionaryType || right.type is DictionaryType) {
      throw noKernel;
    }
    if (a is FloatingType || b is FloatingType) {
      return _modulo(
        name,
        _Operand(_castArray(l.array, float64()), l.stride),
        _Operand(_castArray(r.array, float64()), r.stride),
        length,
      );
    }
    if (!(a is DecimalType || _isInteger(a)) ||
        !(b is DecimalType || _isInteger(b))) {
      throw noKernel;
    }
    final (p1, s1) = _decimalShape(a);
    final (p2, s2) = _decimalShape(b);
    final hasNull = left.type is NullType || right.type is NullType;
    if (hasNull ? !_isWideDecimal(a) : s1 < 0 || s2 < 0) throw noKernel;
    final scale = math.max(s1, s2);
    final wide = [a, b].any((t) => t is DecimalType && t.bitWidth == 256);
    final precision = math.max(p1 - s1, p2 - s2) + scale;
    final out = DecimalType(precision, scale, bitWidth: wide ? 256 : 128);
    final validity = _jointValidity([l, r], length);
    final x = _bigInts(l.array);
    final y = _bigInts(r.array);
    final ten = BigInt.from(10);
    final fx = ten.pow(scale - s1);
    final fy = ten.pow(scale - s2);
    return _fromBigInts(out, [
      for (var i = 0; i < length; i++)
        if (validity != null && !_bitAt(validity, i))
          BigInt.zero
        else
          () {
            final u = x[i * l.stride] * fx;
            final v = y[i * r.stride] * fy;
            if (v == BigInt.zero) throw _divideByZero();
            var m = u.remainder(v);
            if (floored && m != BigInt.zero && m.isNegative != v.isNegative) {
              m += v;
            }
            return m;
          }(),
    ], validity);
  }
  throw noKernel;
}

// ------------------------------------------- element-wise min / max --

Object _elementWiseExtreme(
  String name,
  List<Object?> args,
  FunctionOptions? options,
) {
  if (options != null && options is! ElementWiseAggregateOptions) {
    throw _wrongOptions(name, options);
  }
  // PyArrow answers no arguments with an empty null array.
  if (args.isEmpty) return _nullArray(const NullType(), 0);
  final skipNulls =
      options is! ElementWiseAggregateOptions || options.skipNulls;
  return _variadic(name, args, (operands, length) {
    final types = [for (final o in operands) o.type];
    final common = _minMaxType(types);
    if (common == null) throw _noKernel(name, types);
    final all = _concatArrays([
      for (final o in operands) _expand(o.cast(common), length),
    ]);
    final key = _sortKeys(all).single;
    final sign = name == 'max_element_wise' ? -1 : 1;
    final rows = List<int?>.filled(length, null);
    for (var i = 0; i < length; i++) {
      int? best;
      var sawNull = false;
      for (var k = 0; k < operands.length; k++) {
        final j = k * length + i;
        final c = key.classes[j];
        if (c == 2) {
          sawNull = true;
          continue;
        }
        if (best == null ||
            key.classes[best] == 1 && c == 0 ||
            c == 0 &&
                key.classes[best] == 0 &&
                sign * key.compare(j, best) < 0) {
          best = j;
        }
      }
      rows[i] = sawNull && !skipNulls ? null : best;
    }
    return _takeArray(all, rows);
  }, splitChunks: true);
}

/// The common type of `min_element_wise` and `max_element_wise`, or null.
DataType? _minMaxType(List<DataType> types) {
  final known = [for (final t in types) t is DictionaryType ? t.valueType : t];
  final first = known.first;
  if (known.every((t) => _isInteger(t) || _isWideFloat(t))) {
    return known.reduce((a, b) => _commonNumeric(a, b)!);
  }
  if (known.every((t) => t == first)) {
    return _isWideDecimal(first) ||
            first is TimeType ||
            first is DurationType ||
            first is DateType ||
            first is TimestampType && first.timeZone == null ||
            first is FixedSizeBinaryType ||
            _isBytes(first) && !_isView(first)
        ? first
        : null;
  }
  TimeUnit? unitOf(DataType t) => switch (t) {
    TimeType(:final unit) || DurationType(:final unit) => unit,
    TimestampType(:final unit, timeZone: null) => unit,
    DateType(:final unit) =>
      unit == DateUnit.day ? TimeUnit.second : TimeUnit.millisecond,
    _ => null,
  };
  final units = [for (final t in known) unitOf(t)];
  if (units.contains(null)) return null;
  final unit = units.cast<TimeUnit>().reduce(_maxUnit);
  if (known.every((t) => t is TimeType)) return TimeType(unit);
  if (known.every((t) => t is DurationType)) return DurationType(unit);
  if (known.every((t) => t is DateType)) return date64();
  if (known.every((t) => t is DateType || t is TimestampType)) {
    return TimestampType(unit);
  }
  return null;
}

/// Operand [o] repeated or as is to [length] rows.
Array _expand(_Operand o, int length) =>
    o.stride == 1 ? o.array : _takeArray(o.array, List.filled(length, 0));

/// Like [_elementwise] for any number of arguments.
Object _variadic(
  String name,
  List<Object?> args,
  Array Function(List<_Operand> args, int length) kernel, {
  bool splitChunks = false,
}) {
  final data = [for (final arg in args) _datum(arg)];
  int? length;
  for (final value in data) {
    final n = switch (value) {
      Array(:final length) || ChunkedArray(:final length) => length,
      _ => null,
    };
    if (n == null) continue;
    if (length != null && n != length) {
      throw ArrowInvalid('Array arguments must all be the same length');
    }
    length = n;
  }
  final result = kernel([
    for (final value in data)
      switch (value) {
        Array() => _Operand(value, 1),
        ChunkedArray() => _Operand(_combine(value), 1),
        _ => _Operand(_arrayOf([value], (value as Scalar).type), 0),
      },
  ], length ?? 1);
  if (length == null) return result[0];
  if (!data.any((value) => value is ChunkedArray)) return result;
  if (!splitChunks) {
    return ChunkedArray._(
      List.unmodifiable([if (length > 0) result]),
      result.type,
    );
  }
  // One chunk per span between the chunk boundaries of all arguments.
  final ends = <int>{
    length,
    for (final value in data)
      if (value is ChunkedArray)
        for (var i = 0, end = 0; i < value.chunks.length; i++)
          end += value.chunks[i].length,
  }.toList()..sort();
  var start = 0;
  final chunks = <Array>[];
  for (final end in ends) {
    if (end > start) chunks.add(result.slice(start, end - start));
    start = end;
  }
  return ChunkedArray._(List.unmodifiable(chunks), result.type);
}

final Map<String, _ComputeFunction> _mathFunctions = {
  for (final name in [
    'sqrt',
    'exp',
    'expm1',
    'ln',
    'log10',
    'log1p',
    'log2',
    'sin',
    'cos',
    'tan',
    'asin',
    'acos',
    'atan',
    'sinh',
    'cosh',
    'tanh',
    'asinh',
    'acosh',
    'atanh',
  ])
    name: _elementwise(name, 1, (args, n) => _unaryMath(name, args[0].array)),
  for (final name in [
    'sqrt',
    'ln',
    'log10',
    'log1p',
    'log2',
    'sin',
    'cos',
    'tan',
    'asin',
    'acos',
    'acosh',
    'atanh',
  ])
    '${name}_checked': _elementwise(
      '${name}_checked',
      1,
      (args, n) => _unaryMath('${name}_checked', args[0].array),
    ),
  for (final name in ['floor', 'ceil', 'trunc'])
    name: _elementwise(
      name,
      1,
      (args, n) => _floorCeilTrunc(name, args[0].array),
    ),
  'round': (args, options) => _elementwise(
    'round',
    1,
    (args, n) => _round(args[0].array, options),
  )(args, null),
  'round_to_multiple': (args, options) => _elementwise(
    'round_to_multiple',
    1,
    (args, n) => _roundToMultiple(args[0].array, options),
  )(args, null),
  'round_binary': (args, options) => _elementwise(
    'round_binary',
    2,
    (args, n) => _roundBinary(args[0], args[1], n, options),
  )(args, null),
  for (final name in ['atan2', 'hypot', 'logb', 'logb_checked'])
    name: _elementwise(
      name,
      2,
      (args, n) => _binaryMath(name, args[0], args[1], n),
    ),
  for (final checked in [false, true])
    checked ? 'power_checked' : 'power': _elementwise(
      checked ? 'power_checked' : 'power',
      2,
      (args, n) => _power(args[0], args[1], n, checked),
    ),
  for (final name in [
    'modulo',
    'modulo_checked',
    'remainder',
    'remainder_checked',
  ])
    name: _elementwise(
      name,
      2,
      (args, n) => _modulo(name, args[0], args[1], n),
    ),
  for (final name in [
    'bit_wise_and',
    'bit_wise_or',
    'bit_wise_xor',
    'shift_left',
    'shift_left_checked',
    'shift_right',
    'shift_right_checked',
  ])
    name: _elementwise(
      name,
      2,
      (args, n) => _bitwise(name, args[0], args[1], n),
    ),
  'bit_wise_not': _elementwise(
    'bit_wise_not',
    1,
    (args, n) => _bitWiseNot(args[0].array),
  ),
  for (final name in ['is_finite', 'is_inf'])
    name: _elementwise(
      name,
      1,
      (args, n) => _floatPredicate(name, args[0].array),
    ),
  'true_unless_null': (args, _) {
    _checkArity('true_unless_null', args, 1);
    // PyArrow keeps the chunks here, dropping empty ones.
    return switch (_datum(args[0])) {
      final ChunkedArray c => ChunkedArray._(
        List.unmodifiable([
          for (final chunk in c.chunks)
            if (chunk.length > 0) _trueUnlessNull(chunk),
        ]),
        boolType(),
      ),
      final Array a => _trueUnlessNull(a),
      final Scalar s => _trueUnlessNull(_arrayOf([s], s.type))[0],
      _ => throw StateError('unreachable'),
    };
  },
  for (final name in ['max_element_wise', 'min_element_wise'])
    name: (args, options) => _elementWiseExtreme(name, args, options),
};
