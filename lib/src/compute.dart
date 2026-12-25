part of 'core.dart';

// The `pyarrow.compute` function registry and its element-wise kernels:
// arithmetic, comparisons, boolean logic and null tests. The typed public
// functions are in package:dartarrow/compute.dart; aggregates are in
// aggregate.dart.

/// Options of a compute function, as PyArrow's `FunctionOptions`.
sealed class FunctionOptions {
  const FunctionOptions();
}

/// PyArrow's `ScalarAggregateOptions`: without [skipNulls] a null makes the
/// result null, and so do fewer than [minCount] valid values.
final class ScalarAggregateOptions extends FunctionOptions {
  const ScalarAggregateOptions({this.skipNulls = true, this.minCount = 1});
  final bool skipNulls;
  final int minCount;
}

/// PyArrow's `CountOptions`; [mode] is `'only_valid'`, `'only_null'` or
/// `'all'`.
final class CountOptions extends FunctionOptions {
  const CountOptions({this.mode = 'only_valid'});
  final String mode;
}

/// PyArrow's `VarianceOptions`: the divisor is the count minus [ddof].
final class VarianceOptions extends FunctionOptions {
  const VarianceOptions({
    this.ddof = 0,
    this.skipNulls = true,
    this.minCount = 0,
  });
  final int ddof;
  final bool skipNulls;
  final int minCount;
}

/// PyArrow's `NullOptions` of `is_null`.
final class NullOptions extends FunctionOptions {
  const NullOptions({this.nanIsNull = false});
  final bool nanIsNull;
}

typedef _ComputeFunction = Object Function(List<Object?>, FunctionOptions?);

final Map<String, _ComputeFunction> _functions = {
  ..._mathFunctions,
  ..._conditionalFunctions,
  ..._vectorFunctions,
  ..._nestedFunctions,
  ..._statisticsFunctions,
  for (final op in _Arithmetic.values)
    for (final checked in [false, true])
      checked ? '${op.name}_checked' : op.name: _elementwise(
        checked ? '${op.name}_checked' : op.name,
        2,
        (args, n) => _arithmetic(op, checked, args[0], args[1], n),
      ),
  for (final op in _Comparison.values)
    op.function: _elementwise(
      op.function,
      2,
      (args, n) => _compare(op, args[0], args[1], n),
    ),
  for (final op in _Logic.values)
    op.function: _elementwise(
      op.function,
      2,
      (args, n) => _logic(op, args[0], args[1], n),
    ),
  for (final checked in [false, true]) ...{
    for (final negate in [false, true])
      '${negate ? 'negate' : 'abs'}${checked ? '_checked' : ''}': _elementwise(
        '${negate ? 'negate' : 'abs'}${checked ? '_checked' : ''}',
        1,
        (args, n) => _negateOrAbs(args[0].array, negate, checked),
      ),
  },
  'sign': _elementwise('sign', 1, (args, n) => _signOf(args[0].array)),
  'invert': _elementwise('invert', 1, (args, n) => _invert(args[0].array)),
  'is_valid': _elementwise('is_valid', 1, (args, n) => args[0].array.isValid()),
  'is_nan': _elementwise('is_nan', 1, (args, n) => args[0].array.isNan()),
  'is_null': (args, options) => _elementwise(
    'is_null',
    1,
    (args, n) => args[0].array.isNull(
      nanIsNull: options is NullOptions && options.nanIsNull,
    ),
  )(args, null),
  ..._temporalFunctions,
  for (final name in _scalarAggregates)
    name: (args, options) {
      _checkArity(name, args, 1);
      return _aggregateColumn(name, _datum(args[0]), options)[0];
    },
  ..._stringFunctions,
};

/// Calls the compute function [name] (PyArrow's registry name, such as
/// `'and_kleene'`) with array, scalar or host arguments, as
/// `pyarrow.compute.call_function`. An unknown name is an [ArgumentError].
/// With an [Expression] among [args] the result is an expression.
Object callFunction(
  String name,
  List<Object?> args, [
  FunctionOptions? options,
]) {
  final function = _functions[name];
  if (function == null) {
    throw ArgumentError('No function registered with name: $name');
  }
  if (args.any((arg) => arg is Expression)) {
    return Expression._call(name, args, options);
  }
  return function(args, options);
}

/// The names [callFunction] accepts, sorted.
List<String> listFunctions() => _functions.keys.toList()..sort();

void _checkArity(String name, List<Object?> args, int arity) {
  if (args.length != arity) {
    throw ArrowInvalid(
      "Function '$name' accepts $arity arguments but got ${args.length}",
    );
  }
}

/// An Array, ChunkedArray or Scalar; lists become arrays and other host
/// values scalars, as PyArrow packs compute arguments.
Object _datum(Object? value) => switch (value) {
  Array() || ChunkedArray() || Scalar() => value!,
  List() when value is! Uint8List => array(value),
  _ => scalar(value),
};

/// One argument of an element-wise kernel: row `i` is slot `i * stride`, so
/// that a scalar is a one-element array of stride 0.
final class _Operand {
  const _Operand(this.array, this.stride);
  final Array array;
  final int stride;
  DataType get type => array.type;

  _Operand decoded() => array._storage is DictionaryType
      ? _Operand(_dictionaryDecode(array), stride)
      : this;

  _Operand cast(DataType target) => type == target
      ? this
      : _Operand(
          type is NullType
              ? _nullArray(target, array.length)
              : _castArray(array, target),
          stride,
        );
}

/// Wraps an array [kernel] so that it broadcasts scalars and accepts chunked
/// arrays. The result is a Scalar if every argument is one, a ChunkedArray of
/// a single chunk if any argument is chunked, and an Array otherwise.
_ComputeFunction _elementwise(
  String name,
  int arity,
  Array Function(List<_Operand> args, int length) kernel,
) => (args, _) {
  _checkArity(name, args, arity);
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
  return ChunkedArray._(
    List.unmodifiable([if (length > 0) result]),
    result.type,
  );
};

// ------------------------------------------------------ typed values --

/// The integers (or temporal counters) of [array], at most 64 bits wide.
Int64List _int64s(Array array) {
  final type = array._storage;
  final width = _byteWidth(type);
  final signed = type is! IntegerType || type.signed;
  final data = array._data;
  final offset = array.offset;
  final out = Int64List(array.length);
  for (var i = 0; i < out.length; i++) {
    out[i] = _intAt(data, offset + i, width, signed);
  }
  return out;
}

Float64List _float64s(Array array) {
  final width = _byteWidth(array._storage);
  final data = array._data;
  final offset = array.offset;
  final out = Float64List(array.length);
  for (var i = 0; i < out.length; i++) {
    out[i] = _doubleAt(data, offset + i, width);
  }
  return out;
}

/// The unscaled decimals (or integers) of [array]; null slots are arbitrary.
List<BigInt> _bigInts(Array array) {
  final type = array._storage;
  final width = _byteWidth(type);
  final signed = type is! IntegerType || type.signed;
  final data = array._data;
  return [
    for (var i = 0; i < array.length; i++)
      _readInteger(data, (array.offset + i) * width, width, signed),
  ];
}

Array _primitive(DataType type, int length, Uint8List? validity, Uint8List d) =>
    _owned(type, length, [validity, d]);

Array _fromInt64s(DataType type, Int64List values, Uint8List? validity) {
  final width = _byteWidth(type);
  if (width == 8) {
    return _primitive(
      type,
      values.length,
      validity,
      Uint8List.sublistView(values),
    );
  }
  final out = Uint8List(values.length * width);
  final data = ByteData.sublistView(out);
  for (var i = 0; i < values.length; i++) {
    switch (width) {
      case 1:
        out[i] = values[i];
      case 2:
        data.setInt16(i * 2, values[i], Endian.little);
      default:
        data.setInt32(i * 4, values[i], Endian.little);
    }
  }
  return _primitive(type, values.length, validity, out);
}

Array _fromFloat64s(DataType type, Float64List values, Uint8List? validity) {
  final width = _byteWidth(type);
  if (width == 8) {
    return _primitive(
      type,
      values.length,
      validity,
      Uint8List.sublistView(values),
    );
  }
  final out = Uint8List(values.length * width);
  final data = ByteData.sublistView(out);
  final scratch = ByteData(4);
  for (var i = 0; i < values.length; i++) {
    if (width == 4) {
      data.setFloat32(i * 4, values[i], Endian.little);
    } else {
      data.setUint16(i * 2, _half(values[i], scratch), Endian.little);
    }
  }
  return _primitive(type, values.length, validity, out);
}

Array _fromBigInts(DataType type, List<BigInt> values, Uint8List? validity) {
  final width = _byteWidth(type);
  final out = Uint8List(values.length * width);
  final data = ByteData.sublistView(out);
  for (var i = 0; i < values.length; i++) {
    if (validity == null || _bitAt(validity, i)) {
      _writeInteger(data, i * width, width, values[i]);
    }
  }
  return _primitive(type, values.length, validity, out);
}

/// Validity of [length] rows that need every one of [args], null if all are.
Uint8List? _jointValidity(List<_Operand> args, int length) {
  Uint8List? out;
  for (final arg in args) {
    final array = arg.array;
    if (array.nullCount == 0) continue;
    final bits = array._physicalBuffers[0]!;
    if (out == null) {
      out = Uint8List((length + 7) ~/ 8)..fillRange(0, (length + 7) ~/ 8, 255);
      if (length % 8 != 0) out[out.length - 1] = (1 << (length % 8)) - 1;
    }
    for (var i = 0; i < length; i++) {
      if (!_bitAt(bits, array.offset + i * arg.stride)) {
        out[i >> 3] &= ~(1 << (i & 7));
      }
    }
  }
  return out;
}

// -------------------------------------------------------- type rules --

bool _isInteger(DataType t) => t is IntegerType && t.bitWidth <= 64;

/// float32 and float64; most kernels have no float16 variant.
bool _isWideFloat(DataType t) => t is FloatingType && t.bitWidth > 16;

bool _isWideDecimal(DataType t) => t is DecimalType && t.bitWidth >= 128;

/// Arrow's `CommonNumeric` of integers and float32/float64, or null.
DataType? _commonNumeric(DataType a, DataType b) {
  if (!(_isInteger(a) || _isWideFloat(a)) ||
      !(_isInteger(b) || _isWideFloat(b))) {
    return null;
  }
  if (a is FloatingType || b is FloatingType) {
    final wide =
        a is FloatingType && a.bitWidth == 64 ||
        b is FloatingType && b.bitWidth == 64;
    return wide ? float64() : float32();
  }
  final x = a as IntegerType;
  final y = b as IntegerType;
  if (x.signed == y.signed) return x.bitWidth >= y.bitWidth ? x : y;
  final signed = x.signed ? x.bitWidth : y.bitWidth;
  final unsigned = x.signed ? y.bitWidth : x.bitWidth;
  return IntegerType(signed > unsigned ? signed : math.min(unsigned * 2, 64));
}

/// Digits and scale of a decimal, or of an integer converted to one.
(int, int) _decimalShape(DataType t) => t is DecimalType
    ? (t.precision, t.scale)
    : (
        switch ((t as IntegerType).bitWidth) {
          8 => 3,
          16 => 5,
          32 => 10,
          _ => t.signed ? 19 : 20,
        },
        0,
      );

/// The unit in which Arrow does arithmetic on a temporal type.
TimeUnit _unitOf(DataType t) => switch (t) {
  DateType(:final unit) =>
    unit == DateUnit.day ? TimeUnit.second : TimeUnit.millisecond,
  TimeType(:final unit) ||
  TimestampType(:final unit) ||
  DurationType(:final unit) => unit,
  _ => throw StateError('Not a temporal type: $t'),
};

bool _isInstant(DataType t) => t is DateType || t is TimestampType;

String? _zoneNameOf(DataType t) => t is TimestampType ? t.timeZone : null;

// -------------------------------------------------------- arithmetic --

enum _Arithmetic { add, subtract, multiply, divide }

ArrowInvalid _overflow() => ArrowInvalid('overflow');
ArrowInvalid _divideByZero() => ArrowInvalid('divide by zero');

Array _arithmetic(
  _Arithmetic op,
  bool checked,
  _Operand left,
  _Operand right,
  int length,
) {
  final noKernel = _noKernel(checked ? '${op.name}_checked' : op.name, [
    left.type,
    right.type,
  ]);
  final encoded = left.type is DictionaryType || right.type is DictionaryType;
  var l = left.decoded();
  var r = right.decoded();
  if (l.type is NullType && r.type is NullType) {
    return _nullArray(l.type, length);
  }
  final hasNull = l.type is NullType || r.type is NullType;
  if (l.type is NullType) l = l.cast(r.type);
  if (r.type is NullType) r = r.cast(l.type);
  final a = l.type;
  final b = r.type;

  final numeric = _commonNumeric(a, b);
  if (numeric != null) {
    l = l.cast(numeric);
    r = r.cast(numeric);
    return numeric is IntegerType
        ? _intArithmetic(op, checked, l, r, length, numeric)
        : _floatArithmetic(op, checked, l, r, length, numeric);
  }
  if (a is DecimalType || b is DecimalType) {
    if (encoded) throw noKernel;
    if (hasNull) {
      if (!_isWideDecimal(a)) throw noKernel;
      return _decimalArithmetic(op, l, r, length, promote: false);
    }
    if (a is FloatingType || b is FloatingType) {
      return _floatArithmetic(
        op,
        checked,
        l.cast(float64()),
        r.cast(float64()),
        length,
        float64(),
      );
    }
    if (!(a is DecimalType || _isInteger(a)) ||
        !(b is DecimalType || _isInteger(b)) ||
        _decimalShape(a).$2 < 0 ||
        _decimalShape(b).$2 < 0) {
      throw noKernel;
    }
    return _decimalArithmetic(op, l, r, length, promote: true);
  }

  Array counters(_Operand l, _Operand r, DataType out) =>
      _intArithmetic(op, checked, l, r, length, out);
  final sum = op == _Arithmetic.add || op == _Arithmetic.subtract;
  if (a is DurationType && b is DurationType) {
    final common = DurationType(_maxUnit(a.unit, b.unit));
    if (sum) return counters(l.cast(common), r.cast(common), common);
    if (op == _Arithmetic.divide) {
      _Operand doubles(_Operand x) => _Operand(
        x.cast(common).array.cast(int64()).cast(float64(), safe: false),
        x.stride,
      );
      return _floatArithmetic(
        op,
        checked,
        doubles(l),
        doubles(r),
        length,
        float64(),
      );
    }
    throw noKernel;
  }
  if (!sum) {
    if (a is DurationType && _isInteger(b)) {
      return counters(l, r.cast(int64()), a);
    }
    if (op == _Arithmetic.multiply && _isInteger(a) && b is DurationType) {
      return counters(l.cast(int64()), r, b);
    }
    throw noKernel;
  }
  if (op == _Arithmetic.subtract) {
    if (_isInstant(a) && _isInstant(b)) {
      if ((_zoneNameOf(a) == null) != (_zoneNameOf(b) == null)) {
        throw ArrowInvalid(
          'Subtraction of zoned and non-zoned times is ambiguous. ($a, $b).',
        );
      }
      final unit = _maxUnit(_unitOf(a), _unitOf(b));
      return counters(
        l.cast(TimestampType(unit, timeZone: _zoneNameOf(a))),
        r.cast(TimestampType(unit, timeZone: _zoneNameOf(b))),
        DurationType(unit),
      );
    }
    if (a is TimeType && b is TimeType) {
      final unit = _maxUnit(a.unit, b.unit);
      return counters(
        l.cast(TimeType(unit)),
        r.cast(TimeType(unit)),
        DurationType(unit),
      );
    }
  }
  // An instant or time of day plus or minus a duration.
  final swap = a is DurationType;
  if (swap && op == _Arithmetic.subtract) throw noKernel;
  final point = swap ? r : l;
  final span = swap ? l : r;
  final pointType = point.type;
  final spanType = span.type;
  if (spanType is! DurationType) throw noKernel;
  if (!_isInstant(pointType) && pointType is! TimeType) throw noKernel;
  final unit = _maxUnit(_unitOf(pointType), spanType.unit);
  final out = pointType is TimeType
      ? TimeType(unit)
      : TimestampType(unit, timeZone: _zoneNameOf(pointType));
  return counters(point.cast(out), span.cast(DurationType(unit)), out);
}

/// Wrapping (or [checked]) arithmetic on integers and temporal counters.
Array _intArithmetic(
  _Arithmetic op,
  bool checked,
  _Operand left,
  _Operand right,
  int length,
  DataType out,
) {
  final validity = _jointValidity([left, right], length);
  final a = _int64s(left.array);
  final b = _int64s(right.array);
  final apply = _intFunction(
    op,
    checked,
    _byteWidth(out) * 8,
    out is! IntegerType || out.signed,
  );
  final values = Int64List(length);
  for (var i = 0; i < length; i++) {
    if (validity == null || _bitAt(validity, i)) {
      values[i] = apply(a[i * left.stride], b[i * right.stride]);
    }
  }
  if (out is TimeType) {
    final day = 86400 * _perSecond(out.unit).toInt();
    for (final value in values) {
      if (value < 0 || value >= day) {
        throw ArrowInvalid(
          '$value is not within the acceptable range of '
          '[0, $day) s',
        );
      }
    }
  }
  return _fromInt64s(out, values, validity);
}

int Function(int, int) _intFunction(
  _Arithmetic op,
  bool checked,
  int bits,
  bool signed,
) {
  final narrow = bits < 64;
  final minimum = signed ? -1 << (bits - 1) : 0;
  final maximum = signed ? ~minimum : (narrow ? (1 << bits) - 1 : -1);
  BigInt unsigned(int x) => BigInt.from(x).toUnsigned(64);
  // Exact in int64 for narrow types, except that a uint32 product beyond
  // 2^63 wraps to a negative number, which is out of range as well.
  int fit(int value) =>
      value < minimum || value > maximum ? throw _overflow() : value;
  switch (op) {
    case _Arithmetic.add:
      if (!checked) return (x, y) => x + y;
      if (narrow) return (x, y) => fit(x + y);
      return signed
          ? (x, y) {
              final sum = x + y;
              return (x ^ sum) & (y ^ sum) < 0 ? throw _overflow() : sum;
            }
          : (x, y) {
              final sum = x + y;
              // Unsigned comparison: the sum wrapped if it is below x.
              return sum ^ _int64Min < x ^ _int64Min ? throw _overflow() : sum;
            };
    case _Arithmetic.subtract:
      if (!checked) return (x, y) => x - y;
      if (narrow) return (x, y) => fit(x - y);
      return signed
          ? (x, y) {
              final difference = x - y;
              return (x ^ y) & (x ^ difference) < 0
                  ? throw _overflow()
                  : difference;
            }
          : (x, y) => x ^ _int64Min < y ^ _int64Min ? throw _overflow() : x - y;
    case _Arithmetic.multiply:
      if (!checked) return (x, y) => x * y;
      if (narrow) return (x, y) => fit(x * y);
      return signed
          ? (x, y) => (BigInt.from(x) * BigInt.from(y)).isValidInt
                ? x * y
                : throw _overflow()
          : (x, y) => (unsigned(x) * unsigned(y)).bitLength <= 64
                ? x * y
                : throw _overflow();
    case _Arithmetic.divide:
      if (!signed && !narrow) {
        return (x, y) => y == 0
            ? throw _divideByZero()
            : (unsigned(x) ~/ unsigned(y)).toSigned(64).toInt();
      }
      return (x, y) {
        if (y == 0) throw _divideByZero();
        // Arrow defines the unrepresentable minimum / -1 as 0.
        if (signed && y == -1 && x == minimum) {
          return checked ? throw _overflow() : 0;
        }
        return x ~/ y;
      };
  }
}

/// Flipping this bit maps uint64 order onto int64 order.
const int _int64Min = -1 << 63;

Array _floatArithmetic(
  _Arithmetic op,
  bool checked,
  _Operand left,
  _Operand right,
  int length,
  DataType out,
) {
  final validity = _jointValidity([left, right], length);
  final a = _float64s(left.array);
  final b = _float64s(right.array);
  final double Function(double, double) apply = switch (op) {
    _Arithmetic.add => (x, y) => x + y,
    _Arithmetic.subtract => (x, y) => x - y,
    _Arithmetic.multiply => (x, y) => x * y,
    _Arithmetic.divide =>
      checked
          ? (x, y) => y == 0 ? throw _divideByZero() : x / y
          : (x, y) => x / y,
  };
  final values = Float64List(length);
  for (var i = 0; i < length; i++) {
    if (validity == null || _bitAt(validity, i)) {
      values[i] = apply(a[i * left.stride], b[i * right.stride]);
    }
  }
  return _fromFloat64s(out, values, validity);
}

/// Exact decimal arithmetic with Arrow's result precision and scale;
/// division truncates. Arrow only rescales the dividend when [promote].
Array _decimalArithmetic(
  _Arithmetic op,
  _Operand left,
  _Operand right,
  int length, {
  required bool promote,
}) {
  final (p1, s1) = _decimalShape(left.type);
  final (p2, s2) = _decimalShape(right.type);
  final wide = [
    left.type,
    right.type,
  ].any((t) => t is DecimalType && t.bitWidth == 256);
  final scale = math.max(s1, s2);
  var dividendShift = 0;
  final int precision;
  final int outScale;
  switch (op) {
    case _Arithmetic.add || _Arithmetic.subtract:
      precision = math.max(p1 - s1, p2 - s2) + scale + 1;
      outScale = scale;
    case _Arithmetic.multiply:
      precision = p1 + p2 + 1;
      outScale = s1 + s2;
    case _Arithmetic.divide:
      if (promote) dividendShift = math.max(4, s1 + p2 - s2 + 1) + s2 - s1;
      precision = p1 + dividendShift;
      outScale = s1 + dividendShift - s2;
  }
  if (precision > (wide ? 76 : 38)) {
    throw ArrowInvalid(
      'Decimal precision out of range [1, ${wide ? 76 : 38}]: $precision',
    );
  }
  final out = DecimalType(precision, outScale, bitWidth: wide ? 256 : 128);
  final validity = _jointValidity([left, right], length);
  final a = _bigInts(left.array);
  final b = _bigInts(right.array);
  final ten = BigInt.from(10);
  final rescale = op == _Arithmetic.add || op == _Arithmetic.subtract;
  final leftFactor = ten.pow(rescale ? scale - s1 : dividendShift);
  final rightFactor = ten.pow(rescale ? scale - s2 : 0);
  return _fromBigInts(out, [
    for (var i = 0; i < length; i++)
      if (validity != null && !_bitAt(validity, i))
        BigInt.zero
      else
        switch ((
          a[i * left.stride] * leftFactor,
          b[i * right.stride] * rightFactor,
        )) {
          (final x, final y) => switch (op) {
            _Arithmetic.add => x + y,
            _Arithmetic.subtract => x - y,
            _Arithmetic.multiply => x * y,
            _Arithmetic.divide =>
              y == BigInt.zero ? throw _divideByZero() : x ~/ y,
          },
        },
  ], validity);
}

// ------------------------------------------------------------- unary --

/// Numbers, wide decimals and durations with [array] decoded, or null.
Array? _signedOperand(Array array) {
  final encoded = array.type is DictionaryType;
  final decoded = encoded ? _dictionaryDecode(array) : array;
  final type = decoded.type;
  return _isInteger(type) ||
          type is FloatingType ||
          _isWideDecimal(type) && !encoded ||
          type is DurationType
      ? decoded
      : null;
}

Array _negateOrAbs(Array input, bool negate, bool checked) {
  if (input.type is NullType) return input;
  final name = '${negate ? 'negate' : 'abs'}${checked ? '_checked' : ''}';
  final array = _signedOperand(input);
  final type = array?.type;
  if (array == null ||
      type is FloatingType && type.bitWidth == 16 && !negate ||
      type is IntegerType && !type.signed && negate && checked) {
    throw _noKernel(name, [input.type]);
  }
  final validity = _jointValidity([_Operand(array, 1)], array.length);
  if (type is FloatingType) {
    final values = _float64s(array);
    for (var i = 0; i < values.length; i++) {
      values[i] = negate ? -values[i] : values[i].abs();
    }
    return _fromFloat64s(type, values, validity);
  }
  if (type is DecimalType) {
    return _fromBigInts(type, [
      for (final value in _bigInts(array)) negate ? -value : value.abs(),
    ], validity);
  }
  if (type is IntegerType && !type.signed && !negate) return array;
  final minimum = -1 << (_byteWidth(type!) * 8 - 1);
  final values = _int64s(array);
  for (var i = 0; i < values.length; i++) {
    if (validity != null && !_bitAt(validity, i)) continue;
    final value = values[i];
    if (checked && value == minimum) throw _overflow();
    if (negate || value < 0) values[i] = -value;
  }
  return _fromInt64s(type, values, validity);
}

/// int8 for integers and durations, int64 for decimals, and the input type
/// for floats (NaN stays NaN).
Array _signOf(Array input) {
  if (input.type is NullType) return input;
  final array = _signedOperand(input);
  if (array == null) throw _noKernel('sign', [input.type]);
  final type = array.type;
  final validity = _jointValidity([_Operand(array, 1)], array.length);
  if (type is FloatingType) {
    final values = _float64s(array);
    for (var i = 0; i < values.length; i++) {
      final value = values[i];
      if (!value.isNaN) values[i] = value == 0 ? 0 : value.sign;
    }
    return _fromFloat64s(type, values, validity);
  }
  if (type is DecimalType) {
    return _fromInt64s(
      int64(),
      Int64List.fromList([for (final value in _bigInts(array)) value.sign]),
      validity,
    );
  }
  final values = _int64s(array);
  final signed = type is! IntegerType || type.signed;
  for (var i = 0; i < values.length; i++) {
    values[i] = signed ? values[i].sign : (values[i] == 0 ? 0 : 1);
  }
  return _fromInt64s(int8(), values, validity);
}

// ------------------------------------------------------- comparisons --

enum _Comparison {
  equal('equal'),
  notEqual('not_equal'),
  less('less'),
  lessEqual('less_equal'),
  greater('greater'),
  greaterEqual('greater_equal');

  const _Comparison(this.function);
  final String function;

  /// Whether the comparison holds given the sign of `left - right`.
  bool holds(int order) => switch (this) {
    equal => order == 0,
    notEqual => order != 0,
    less => order < 0,
    lessEqual => order <= 0,
    greater => order > 0,
    greaterEqual => order >= 0,
  };
}

Array _booleans(int length, Uint8List? validity, bool Function(int) at) {
  final out = Uint8List((length + 7) ~/ 8);
  for (var i = 0; i < length; i++) {
    if ((validity == null || _bitAt(validity, i)) && at(i)) {
      out[i >> 3] |= 1 << (i & 7);
    }
  }
  return _primitive(boolType(), length, validity, out);
}

bool _isBytes(DataType t) =>
    t is Utf8Type || t is BinaryType || t is FixedSizeBinaryType;

Array _compare(_Comparison op, _Operand left, _Operand right, int length) {
  final noKernel = _noKernel(op.function, [left.type, right.type]);
  final encoded = left.type is DictionaryType || right.type is DictionaryType;
  var l = left.decoded();
  var r = right.decoded();
  var a = l.type;
  var b = r.type;
  if (a is NullType || b is NullType) {
    final other = a is NullType ? b : a;
    if (!(other is BooleanType ||
        _isInteger(other) ||
        _isWideFloat(other) ||
        _isWideDecimal(other) ||
        _isInstant(other) ||
        other is TimeType ||
        other is DurationType ||
        _isBytes(other))) {
      throw noKernel;
    }
    return _nullArray(boolType(), length);
  }
  if (a is BooleanType && b is BooleanType) {
    l = l.cast(int8());
    r = r.cast(int8());
  } else if (a is DecimalType || b is DecimalType) {
    if (encoded) throw noKernel;
    if (a is! FloatingType && b is! FloatingType) {
      if (!(a is DecimalType || _isInteger(a)) ||
          !(b is DecimalType || _isInteger(b))) {
        throw noKernel;
      }
      return _compareDecimals(op, l, r, length, noKernel);
    }
    l = l.cast(float64());
    r = r.cast(float64());
  } else if (_isBytes(a) && _isBytes(b)) {
    if ((_isView(a) || _isView(b)) && a != b) throw noKernel;
    final x = _byteReader(l.array);
    final y = _byteReader(r.array);
    return _booleans(
      length,
      _jointValidity([l, r], length),
      (i) => op.holds(_compareBytes(x(i * l.stride), y(i * r.stride))),
    );
  } else {
    final common =
        _commonNumeric(a, b) ?? _commonTemporal(a, b, () => noKernel);
    if (common == null) throw noKernel;
    // Instants of different zones but one unit compare as they are.
    if (!(a is TimestampType && b is TimestampType && a.unit == b.unit)) {
      l = l.cast(common);
      r = r.cast(common);
    }
  }
  a = l.type;
  final validity = _jointValidity([l, r], length);
  if (a is FloatingType) {
    final x = _float64s(l.array);
    final y = _float64s(r.array);
    return _booleans(length, validity, (i) {
      final p = x[i * l.stride];
      final q = y[i * r.stride];
      if (p.isNaN || q.isNaN) return op == _Comparison.notEqual;
      return op.holds(p < q ? -1 : (p > q ? 1 : 0));
    });
  }
  final flip = a is IntegerType && !a.signed ? _int64Min : 0;
  final x = _int64s(l.array);
  final y = _int64s(r.array);
  return _booleans(length, validity, (i) {
    final p = x[i * l.stride] ^ flip;
    final q = y[i * r.stride] ^ flip;
    return op.holds(p < q ? -1 : (p > q ? 1 : 0));
  });
}

Array _compareDecimals(
  _Comparison op,
  _Operand l,
  _Operand r,
  int length,
  ArrowNotImplementedError noKernel,
) {
  final s1 = _decimalShape(l.type).$2;
  final s2 = _decimalShape(r.type).$2;
  if (s1 < 0 || s2 < 0) throw noKernel;
  final scale = math.max(s1, s2);
  final x = _bigInts(l.array);
  final y = _bigInts(r.array);
  final leftFactor = BigInt.from(10).pow(scale - s1);
  final rightFactor = BigInt.from(10).pow(scale - s2);
  return _booleans(
    length,
    _jointValidity([l, r], length),
    (i) => op.holds(
      (x[i * l.stride] * leftFactor).compareTo(y[i * r.stride] * rightFactor),
    ),
  );
}

/// The type in which Arrow compares two temporal types, or null.
DataType? _commonTemporal(
  DataType a,
  DataType b,
  ArrowNotImplementedError Function() noKernel,
) {
  if (_isInstant(a) && _isInstant(b)) {
    if (a is DateType && b is DateType) {
      return a.unit == DateUnit.millisecond ? a : b;
    }
    final x = _zoneNameOf(a);
    final y = _zoneNameOf(b);
    final unit = _maxUnit(_unitOf(a), _unitOf(b));
    if (a is TimestampType && b is TimestampType && x != y) {
      if (a.unit != b.unit) throw noKernel();
      if (x == null || y == null) {
        throw ArrowInvalid(
          'Cannot compare timestamp with timezone to timestamp without '
          'timezone, got: $a and $b',
        );
      }
    }
    return TimestampType(unit, timeZone: x ?? y);
  }
  if (a is TimeType && b is TimeType) return TimeType(_maxUnit(a.unit, b.unit));
  if (a is DurationType && b is DurationType) {
    return DurationType(_maxUnit(a.unit, b.unit));
  }
  return null;
}

/// Reads the bytes of a string or binary slot, as a view.
Uint8List Function(int) _byteReader(Array array) {
  final type = array._storage;
  final offset = array.offset;
  if (_isView(type)) {
    return (i) => _viewBytes(array, offset + i);
  }
  if (type is FixedSizeBinaryType) {
    final width = type.byteWidth;
    final data = array._physicalBuffers[1]!;
    return (i) => Uint8List.sublistView(
      data,
      (offset + i) * width,
      (offset + i + 1) * width,
    );
  }
  final data = array._physicalBuffers[2]!;
  return (i) => Uint8List.sublistView(
    data,
    array._offsetAt(offset + i),
    array._offsetAt(offset + i + 1),
  );
}

// ----------------------------------------------------- boolean logic --

enum _Logic {
  and('and'),
  andKleene('and_kleene'),
  or('or'),
  orKleene('or_kleene'),
  xor('xor'),
  andNot('and_not'),
  andNotKleene('and_not_kleene');

  const _Logic(this.function);
  final String function;

  bool? apply(bool? x, bool? y) => switch (this) {
    and => x == null || y == null ? null : x && y,
    or => x == null || y == null ? null : x || y,
    xor => x == null || y == null ? null : x != y,
    andNot => x == null || y == null ? null : x && !y,
    andKleene =>
      x == false || y == false ? false : (x == null || y == null ? null : true),
    orKleene =>
      x == true || y == true ? true : (x == null || y == null ? null : false),
    andNotKleene => andKleene.apply(x, y == null ? null : !y),
  };
}

Array _logic(_Logic op, _Operand left, _Operand right, int length) {
  if (left.type is! BooleanType || right.type is! BooleanType) {
    throw _noKernel(op.function, [left.type, right.type]);
  }
  final a = _maskList(left.array, left.type);
  final b = _maskList(right.array, right.type);
  final values = Uint8List((length + 7) ~/ 8);
  final validity = Uint8List((length + 7) ~/ 8);
  var nulls = false;
  for (var i = 0; i < length; i++) {
    final result = op.apply(a[i * left.stride], b[i * right.stride]);
    if (result == null) {
      nulls = true;
      continue;
    }
    validity[i >> 3] |= 1 << (i & 7);
    if (result) values[i >> 3] |= 1 << (i & 7);
  }
  return _primitive(boolType(), length, nulls ? validity : null, values);
}

Array _invert(Array array) {
  if (array.type is! BooleanType) throw _noKernel('invert', [array.type]);
  final bits = array._physicalBuffers[1]!;
  return _booleans(
    array.length,
    _jointValidity([_Operand(array, 1)], array.length),
    (i) => !_bitAt(bits, array.offset + i),
  );
}
