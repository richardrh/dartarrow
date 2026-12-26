part of 'core.dart';

Array array(
  Object values, {
  DataType? type,
  Iterable<bool>? mask,
  int? size,
  bool safe = true,
}) {
  try {
    if (values is Array) {
      // Existing arrays already own their validity and length. PyArrow ignores
      // construction-only mask/size options on this input path.
      return type == null || type == values.type
          ? values
          : values.cast(type, safe: safe);
    }
    if (values is ChunkedArray) {
      if (type != null && type != values.type) {
        throw ArrowInvalid(
          'Cannot append scalar of type ${values.type} to builder for type $type',
        );
      }
      final source = values.combineChunks();
      if (mask != null) {
        return array(
          source.scalars.toList(),
          type: source.type,
          mask: mask,
          safe: safe,
        );
      }
      return source;
    }
    if (values is! Iterable) {
      throw ArrowTypeError('Expected iterable, Array, or ChunkedArray');
    }
    if (size != null && size < 0) throw ArgumentError.value(size, 'size');
    final List<Object?> input = values is List
        ? values.cast<Object?>()
        : (size == null ? values : values.take(size)).cast<Object?>().toList();
    final flags = mask is List<bool> ? mask : mask?.toList();
    if (flags != null && flags.length != input.length) {
      throw ArgumentError('Mask length must match values');
    }
    Object? at(int i) => flags != null && flags[i] ? null : input[i];
    var dtype = type ?? _inferNativeType(Iterable.generate(input.length, at));
    // PyArrow's string builder switches to binary when the top-level
    // sequence it inferred as string also holds bytes.
    if (type == null &&
        dtype is Utf8Type &&
        Iterable.generate(input.length, at).any((v) => v is Uint8List)) {
      dtype = const BinaryType();
    }
    if (_typeNestsDictionary(dtype)) {
      return _arrayWithNestedDictionaries(
        [for (var i = 0; i < input.length; i++) at(i)],
        dtype,
        safe,
      );
    }
    if (dtype is DictionaryType) {
      final unique = <_Value?>[];
      final lookup = <_Value, int>{};
      final indices = <_Value?>[];
      for (var i = 0; i < input.length; i++) {
        final value = _nativeRaw(at(i), dtype.valueType, safe: safe);
        if (value == null) {
          indices.add(null);
          continue;
        }
        final index = lookup.putIfAbsent(value, () {
          unique.add(value);
          return unique.length - 1;
        });
        indices.add(_DictionaryIndexValue(index));
      }
      var indexType = dtype.indexType as IntegerType;
      while (BigInt.from(unique.length - 1) > indexType.maximum) {
        if (indexType.bitWidth >= 64) {
          throw ArgumentError('Dictionary exceeds index capacity');
        }
        indexType = IntegerType(
          indexType.bitWidth * 2,
          signed: indexType.signed,
        );
      }
      return Array._fromRaw(
        DictionaryType(indexType, dtype.valueType, ordered: dtype.ordered),
        indices,
        dictionary: Array._fromRaw(dtype.valueType, unique),
      );
    }
    if (dtype is NullType ||
        dtype is BooleanType ||
        dtype is IntegerType ||
        dtype is FloatingType ||
        (dtype is Utf8Type || dtype is BinaryType) && !_isView(dtype) ||
        dtype is DecimalType ||
        dtype is DateType ||
        dtype is TimeType ||
        dtype is TimestampType ||
        dtype is DurationType) {
      return _encodeNative(dtype, input.length, at, safe);
    }
    return Array._fromRaw(
      dtype,
      _NativeValues(input.length, (i) => _nativeRaw(at(i), dtype, safe: safe)),
    );
  } on ArrowInvalid {
    rethrow;
  } on _PythonValueError {
    rethrow;
  } on ArrowTypeError {
    rethrow;
  } on ArgumentError catch (error) {
    throw ArrowInvalid(error.message?.toString() ?? error.toString());
  } on FormatException catch (error) {
    throw ArrowInvalid(error.message);
  }
}

Scalar scalar(Object? value, {DataType? type}) {
  if (value is Scalar && type != null && type != value.type) {
    throw ArrowInvalid(
      'Cannot append scalar of type ${value.type} to builder for type $type',
    );
  }
  if (value is Scalar) return value;
  try {
    final dtype = type ?? _inferNativeType([value]);
    if (dtype is ListType ||
        dtype is FixedSizeListType ||
        dtype is StructType ||
        dtype is MapType ||
        dtype is UnionType ||
        dtype is RunEndEncodedType ||
        dtype is DictionaryType ||
        dtype is ExtensionType) {
      // Nested/encoded scalars keep their child arrays and dictionary context.
      return array([value], type: dtype)[0];
    }
    return Scalar._fromRaw(dtype, _nativeRaw(value, dtype));
  } on ArrowInvalid {
    rethrow;
  } on ArrowTypeError {
    rethrow;
  } on ArgumentError catch (error) {
    throw ArrowInvalid(error.message?.toString() ?? error.toString());
  } on FormatException catch (error) {
    throw ArrowInvalid(error.message);
  }
}

class _NativeValues extends ListBase<_Value?> {
  _NativeValues(this._length, this.read);
  final int _length;
  final _Value? Function(int) read;
  @override
  int get length => _length;
  @override
  set length(int value) => throw UnsupportedError('Read only');
  @override
  _Value? operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return read(index);
  }

  @override
  void operator []=(int index, _Value? value) =>
      throw UnsupportedError('Read only');
}

/// The Arrow datatype PyArrow's `infer_type` gives [values]: masked entries
/// (where [mask] is true) count as nulls.
///
/// Inference follows Arrow's sequence type inferrer. Each value is counted by
/// kind and the result is chosen by priority: list, struct, decimal, float,
/// int, timestamp, duration, bool, binary, string, interval, then null.
/// Scanning a sequence stops at its first bool, float, string, bytes,
/// `DateTime`, `Duration` or interval value, so `[1, 'a']` infers int64 and
/// `['a', 1]` string. Lists and maps cannot be mixed with other non-null
/// values ([ArrowInvalid]); map keys must be strings ([ArrowTypeError]).
/// Decimals take the largest integer-digit count plus the largest scale,
/// switching to decimal256 above precision 38. Scalars give their own type and
/// cannot be mixed with host values or scalars of another type.
DataType inferType(List<Object?> values, {Iterable<bool>? mask}) {
  final flags = mask?.toList();
  if (flags != null && flags.length != values.length) {
    throw ArrowInvalid('Mask length must match values');
  }
  return _inferNativeType(
    flags == null
        ? values
        : [for (var i = 0; i < values.length; i++) flags[i] ? null : values[i]],
  );
}

DataType _inferNativeType(Iterable<Object?> values) =>
    (_NativeTypeInference()..visitSequence(values)).finish();

// Only type summaries survive the scan, including for nested child values.
class _NativeTypeInference {
  int total = 0;
  int nones = 0;
  int bools = 0;
  int ints = 0;
  int floats = 0;
  int strings = 0;
  int binaries = 0;
  int dateTimes = 0;
  int durations = 0;
  int intervals = 0;
  int decimals = 0;
  int lists = 0;
  int structs = 0;
  int scalars = 0;
  int temporals = 0;
  String? zone;
  DataType? scalarType;
  TemporalValue? temporal;
  int? maxScale;
  int? maxIntegerDigits;
  _NativeTypeInference? child;
  final fields = <String, _NativeTypeInference>{};

  void visitSequence(Iterable<Object?> values) {
    for (final value in values) {
      if (!visit(value)) break;
    }
  }

  /// Counts [value]; false when Arrow stops scanning the enclosing sequence.
  bool visit(Object? value) {
    total++;
    switch (value) {
      case null:
        nones++;
      case Scalar():
        scalars++;
        if (scalarType != null && scalarType != value.type) {
          throw ArrowInvalid(
            'Cannot mix scalars of type $scalarType and ${value.type}',
          );
        }
        scalarType = value.type;
      case bool():
        bools++;
        return false;
      case _ when _isHostInteger(value):
        ints++;
      case num():
        floats++;
        return false;
      case String():
        strings++;
        return false;
      case Uint8List():
        binaries++;
        return false;
      case DateTime():
        if (dateTimes++ == 0) zone = value.isUtc ? 'UTC' : null;
        return false;
      case Duration():
        durations++;
        return false;
      case IntervalValue():
        intervals++;
        return false;
      case TemporalValue():
        temporals++;
        final previous = temporal;
        if (previous != null &&
            (previous.kind != value.kind ||
                previous.unit != value.unit ||
                previous.timeZone != value.timeZone ||
                previous.dateUnit != value.dateUnit)) {
          throw ArrowInvalid('Cannot mix temporal values of different types');
        }
        temporal = value;
      case DecimalValue():
        decimals++;
        final digits = value.unscaled.abs().toString().length;
        final int precision;
        final int scale;
        if (value.scale <= 0) {
          precision = digits - value.scale;
          scale = 0;
        } else {
          scale = value.scale;
          precision = math.max(digits, scale);
        }
        if (maxScale == null || scale > maxScale!) maxScale = scale;
        final integerDigits = precision - scale;
        if (maxIntegerDigits == null || integerDigits > maxIntegerDigits!) {
          maxIntegerDigits = integerDigits;
        }
      case List():
        lists++;
        (child ??= _NativeTypeInference()).visitSequence(value);
      case Map():
        structs++;
        for (final MapEntry(:key, value: item) in value.entries) {
          if (key is! String) {
            throw ArrowTypeError(
              'Expected dict key of type str or bytes, got ${key.runtimeType}',
            );
          }
          (fields[key] ??= _NativeTypeInference()).visit(item);
        }
      default:
        throw ArrowInvalid(
          'Cannot infer an Arrow datatype for ${value.runtimeType} value',
        );
    }
    return true;
  }

  DataType finish() {
    if (scalars > 0) {
      if (scalars + nones != total) {
        throw ArrowInvalid(
          'Arrow scalars cannot be mixed with other host values',
        );
      }
      return scalarType!;
    }
    if (temporals > 0) {
      if (temporals + nones != total) {
        throw ArrowInvalid(
          'TemporalValue cannot be mixed with other host values',
        );
      }
      final value = temporal!;
      return switch (value.kind) {
        'date' => DateType(value.dateUnit ?? DateUnit.day),
        'time' => TimeType(value.unit),
        'duration' => DurationType(value.unit),
        _ => TimestampType(value.unit, timeZone: value.timeZone),
      };
    }
    if (lists > 0) {
      if (lists + nones != total) {
        throw ArrowInvalid('cannot mix list and non-list, non-null values');
      }
      return ListType(Field('item', child!.finish()));
    }
    if (structs > 0) {
      if (structs + nones != total) {
        throw ArrowInvalid('cannot mix struct and non-struct, non-null values');
      }
      return StructType([
        for (final MapEntry(:key, :value) in fields.entries)
          Field(key, value.finish()),
      ]);
    }
    if (decimals > 0) {
      final precision = maxIntegerDigits! + maxScale!;
      if (precision > 76) {
        throw ArrowInvalid('Decimal precision $precision exceeds 76');
      }
      return DecimalType(
        precision,
        maxScale!,
        bitWidth: precision > 38 ? 256 : 128,
      );
    }
    if (floats > 0) return float64();
    if (ints > 0) return int64();
    if (dateTimes > 0) {
      return TimestampType(TimeUnit.microsecond, timeZone: zone);
    }
    if (durations > 0) return const DurationType(TimeUnit.microsecond);
    if (bools > 0) return const BooleanType();
    if (binaries > 0) return const BinaryType();
    if (strings > 0) return const Utf8Type();
    if (intervals > 0) return monthDayNanoInterval();
    return const NullType();
  }
}

Array _encodeNative(
  DataType type,
  int length,
  Object? Function(int) at,
  bool safe,
) {
  if (type is NullType) {
    for (var i = 0; i < length; i++) {
      _nativeRaw(at(i), type, safe: safe);
    }
    return Array._(type, length, 0, const [], const [], null);
  }
  final variable = type is Utf8Type || type is BinaryType;
  final width = variable
      ? _offsetSize(type)
      : type is BooleanType
      ? 0
      : _byteWidth(type);
  final data = Uint8List(
    variable
        ? (length + 1) * width
        : width == 0
        ? (length + 7) ~/ 8
        : length * width,
  );
  final bytes = ByteData.sublistView(data);
  final payload = variable ? BytesBuilder(copy: false) : null;
  final halfScratch = type is FloatingType && width == 2 ? ByteData(4) : null;
  final integer = type is IntegerType ? type : null;
  final integerMinimum = integer == null ? 0 : integer.minimum.toInt();
  final integerMaximum = integer == null ? 0 : integer.maximum.toInt();
  Uint8List? validity;
  for (var i = 0; i < length; i++) {
    final native = at(i);
    if (native == null) {
      if (validity == null) {
        validity = Uint8List((length + 7) ~/ 8);
        validity.fillRange(0, validity.length, 255);
      }
      validity[i >> 3] &= ~(1 << (i & 7));
    } else if (integer != null && width <= 8 && native is int) {
      if (native < integerMinimum || native > integerMaximum) {
        throw ArrowInvalid(
          'Integer $native outside ${integer.minimum}..${integer.maximum}',
        );
      }
      final start = i * width;
      switch (width) {
        case 1:
          bytes.setInt8(start, native);
        case 2:
          bytes.setInt16(start, native, Endian.little);
        case 4:
          bytes.setInt32(start, native, Endian.little);
        case 8:
          bytes.setInt64(start, native, Endian.little);
      }
    } else if (type is BooleanType && native is bool) {
      if (native) data[i >> 3] |= 1 << (i & 7);
    } else if (type is FloatingType && native is double) {
      final start = i * width;
      switch (width) {
        case 2:
          bytes.setUint16(start, _half(native, halfScratch), Endian.little);
        case 4:
          bytes.setFloat32(start, native, Endian.little);
        case 8:
          bytes.setFloat64(start, native, Endian.little);
      }
    } else if (variable && native is String) {
      payload!.add(utf8.encode(native));
    } else if (type is BinaryType && native is Uint8List) {
      payload!.add(native);
    } else {
      final value = _nativeRaw(native, type, safe: safe);
      if (value == null) {
        if (validity == null) {
          validity = Uint8List((length + 7) ~/ 8);
          validity.fillRange(0, validity.length, 255);
        }
        validity[i >> 3] &= ~(1 << (i & 7));
      } else if (variable) {
        if (value is _StringValue) payload!.add(utf8.encode(value.value));
        if (value is _BinaryValue) payload!.add(value.bytes);
      } else if (value is _BooleanValue) {
        if (value.value) data[i >> 3] |= 1 << (i & 7);
      } else {
        final number = switch (value) {
          _IntegerValue() => value.value,
          _FloatingValue() => value.bits,
          _DecimalValue() => value.unscaled,
          _TemporalValue() => value.value,
          _ => throw StateError('Unexpected primitive value'),
        };
        _writeInteger(bytes, i * width, width, number);
      }
    }
    if (variable) {
      if (width == 4) {
        bytes.setInt32((i + 1) * width, payload!.length, Endian.little);
      } else {
        bytes.setInt64((i + 1) * width, payload!.length, Endian.little);
      }
    }
  }
  if (validity != null && length % 8 != 0) {
    validity[validity.length - 1] &= (1 << (length % 8)) - 1;
  }
  return Array._(
    type,
    length,
    0,
    List.unmodifiable([
      validity?.asUnmodifiableView(),
      data.asUnmodifiableView(),
      if (variable) payload!.toBytes().asUnmodifiableView(),
    ]),
    const [],
    null,
  );
}
