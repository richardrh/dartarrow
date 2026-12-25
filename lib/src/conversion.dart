part of 'core.dart';

bool _isNested(DataType type) =>
    type is ListType ||
    type is FixedSizeListType ||
    type is StructType ||
    type is MapType ||
    type is UnionType ||
    type is RunEndEncodedType;

StructType _mapEntries(MapType type) =>
    StructType([type.keyField, type.valueField]);

/// For each target field, the source field Arrow's struct cast reads: the
/// first not yet used source field of the same name, or null when there is
/// none, which fills the field with nulls. A missing non-nullable field is an
/// [ArrowTypeError].
List<int?> _structFieldSources(StructType from, StructType to) {
  final used = <int>{};
  return [
    for (final field in to.fields)
      () {
        for (var i = 0; i < from.fields.length; i++) {
          if (from.fields[i].name == field.name && used.add(i)) return i;
        }
        if (!field.nullable) {
          throw ArrowTypeError(
            'Struct cast cannot fill non-nullable field ${field.name}',
          );
        }
        return null;
      }(),
  ];
}

/// Throws unless Arrow 26 implements a cast from [from] to [to]:
/// [ArrowNotImplementedError] for missing kernels, [ArrowTypeError] for a map
/// to list cast and [ArrowInvalid] where Arrow rejects the target type itself
/// (a decimal too narrow for every value of an integer type). Integer to
/// dictionary casts are a deliberate extension.
void _checkCast(DataType from, DataType to) {
  if (from is MapType &&
      to is ListType &&
      !to.view &&
      to.valueType is! StructType) {
    throw ArrowTypeError('Cannot cast $from to $to');
  }
  if (from is MapType && to is FixedSizeListType) {
    throw ArrowInvalid('Cannot cast $from to $to');
  }
  if (from is FixedSizeListType &&
      to is FixedSizeListType &&
      from.size != to.size) {
    throw ArrowTypeError('Size of FixedSizeList is not the same');
  }
  if (!_castSupported(from, to)) {
    // Arrow decodes a dictionary and then casts its values, reporting a
    // missing value kernel as invalid data, except for nested and view
    // targets, which have no dictionary decoding kernel at all.
    if (from is DictionaryType &&
        to is! DictionaryType &&
        !_isView(to) &&
        !_isNested(to)) {
      throw ArrowInvalid('Unsupported cast from ${from.valueType} to $to');
    }
    throw ArrowNotImplementedError('Unsupported cast from $from to $to');
  }
  final integer = from is DictionaryType ? from.valueType : from;
  if (integer is IntegerType && to is DecimalType) {
    final from = integer;
    final digits = (from.signed ? from.minimum.abs() : from.maximum)
        .toString()
        .length;
    if (to.precision - to.scale < digits) {
      throw ArrowInvalid(
        'Precision is not great enough for the result. It should be at '
        'least ${digits + to.scale}',
      );
    }
  }
}

bool _castSupported(DataType from, DataType to) {
  if (from == to) return true;
  if (from is ExtensionType) {
    return _castSupported(
      from.storageType,
      to is ExtensionType ? to.storageType : to,
    );
  }
  if (to is ExtensionType) return _castSupported(from, to.storageType);
  if (from is NullType) {
    return to is! RunEndEncodedType && !(to is ListType && to.view);
  }
  if (from is DictionaryType) {
    if (to is NullType) return true;
    if (to is DictionaryType) {
      return _castSupported(from.valueType, to.valueType);
    }
    return !_isView(to) && _castSupported(from.valueType, to);
  }
  if (from is RunEndEncodedType) return false;
  final string = from is Utf8Type && !_isView(from);
  final binary = from is BinaryType && !_isView(from);
  final text = from is Utf8Type || from is BinaryType;
  bool integer(int bitWidth) =>
      from is IntegerType && from.signed && from.bitWidth == bitWidth;
  return switch (to) {
    BooleanType() =>
      from is IntegerType ||
          from is FloatingType && from.bitWidth != 16 ||
          text,
    IntegerType() =>
      from is BooleanType ||
          from is IntegerType ||
          from is FloatingType ||
          from is DecimalType ||
          text ||
          to.signed &&
              to.bitWidth == 32 &&
              (from is DateType && from.unit == DateUnit.day ||
                  from is TimeType && _unitScale(from.unit) <= 3) ||
          to.signed &&
              to.bitWidth == 64 &&
              (from is DateType && from.unit == DateUnit.millisecond ||
                  from is TimeType && _unitScale(from.unit) > 3 ||
                  from is TimestampType ||
                  from is DurationType),
    FloatingType(bitWidth: 16) =>
      from is IntegerType || from is FloatingType || string || binary,
    FloatingType() =>
      from is BooleanType ||
          from is IntegerType ||
          from is FloatingType ||
          from is DecimalType ||
          text,
    DecimalType() =>
      from is IntegerType ||
          from is FloatingType && from.bitWidth != 16 ||
          from is DecimalType ||
          text,
    Utf8Type() =>
      from is BooleanType ||
          from is IntegerType ||
          from is FloatingType ||
          from is DecimalType ||
          text ||
          from is FixedSizeBinaryType ||
          from is DateType ||
          from is TimeType ||
          from is TimestampType ||
          from is DurationType,
    BinaryType() ||
    FixedSizeBinaryType() => text || from is FixedSizeBinaryType,
    DateType() =>
      integer(to.unit == DateUnit.day ? 32 : 64) ||
          string ||
          from is DateType ||
          from is TimestampType,
    TimeType() =>
      integer(_unitScale(to.unit) <= 3 ? 32 : 64) ||
          from is TimeType ||
          from is TimestampType,
    TimestampType() =>
      integer(64) || string || from is DateType || from is TimestampType,
    DurationType() => integer(64) || from is DurationType,
    ListType(view: false, :final valueType) =>
      from is ListType ||
          from is FixedSizeListType ||
          from is MapType &&
              valueType is StructType &&
              _castSupported(_mapEntries(from), valueType),
    ListType(view: true, :final offsetWidth) =>
      from is ListType && from.view && from.offsetWidth == offsetWidth,
    FixedSizeListType() => from is ListType || from is FixedSizeListType,
    StructType() => from is StructType,
    MapType() => from is MapType,
    DictionaryType(:final valueType) =>
      (string || binary || from is IntegerType) &&
          _castSupported(from, valueType),
    _ => false,
  };
}

/// [array] as the equal type [target], which may differ in list and map child
/// names or in metadata; buffers are shared.
Array _retype(Array array, DataType target) {
  if (array.type.equals(target, checkMetadata: true)) return array;
  final fields = _childFields(_physicalType(target));
  final dictionary = array.dictionary;
  return Array._(
    target,
    array.length,
    array.offset,
    array._physicalBuffers,
    List.unmodifiable([
      for (var c = 0; c < fields.length; c++)
        _retype(array.children[c], fields[c].type),
    ]),
    dictionary == null
        ? null
        : _retype(dictionary, _dictionaryType(target)!.valueType),
    array._owner ?? array,
  );
}

Array _castArray(Array source, DataType target, {bool safe = true}) {
  try {
    if (source.type == target) return _retype(source, target);
    final from = source.type;
    _checkCast(from, target);
    if (from is ExtensionType) {
      final storage = Array._(
        from.storageType,
        source.length,
        source.offset,
        source._physicalBuffers,
        source.children,
        source.dictionary,
        source,
      );
      final converted = _castArray(
        storage,
        target is ExtensionType ? target.storageType : target,
        safe: safe,
      );
      return target is ExtensionType
          ? Array._(
              target,
              converted.length,
              converted.offset,
              converted._physicalBuffers,
              converted.children,
              converted.dictionary,
              converted,
            )
          : converted;
    }
    if (target is ExtensionType) {
      final converted = _castArray(source, target.storageType, safe: safe);
      return Array._(
        target,
        converted.length,
        converted.offset,
        converted._physicalBuffers,
        converted.children,
        converted.dictionary,
        converted,
      );
    }
    if (from is MapType && target is ListType && !target.view) {
      // A map is physically a list of key/value structs.
      final entries = Array._(
        ListType(Field(from.entriesName, _mapEntries(from), nullable: false)),
        source.length,
        source.offset,
        source._physicalBuffers,
        source.children,
        null,
        source,
      );
      return _castArray(entries, target, safe: safe);
    }
    if (from is ListType && target is ListType && !from.view && !target.view) {
      final start = source._offsetAt(source.offset);
      final end = source._offsetAt(source.offset + source.length);
      final child = _castArray(
        source.children.single.slice(start, end - start),
        target.valueField.type,
        safe: safe,
      );
      final width = _offsetSize(target);
      final offsets = Uint8List((source.length + 1) * width);
      final bytes = ByteData.sublistView(offsets);
      for (var i = 0; i <= source.length; i++) {
        final offset = source._offsetAt(source.offset + i) - start;
        if (width == 4) {
          if (offset > 0x7fffffff) {
            throw ArrowInvalid('List offset exceeds 32-bit capacity');
          }
          bytes.setInt32(i * width, offset, Endian.little);
        } else {
          bytes.setInt64(i * width, offset, Endian.little);
        }
      }
      return Array._(
        target,
        source.length,
        0,
        [_visibleValidity(source), offsets.asUnmodifiableView()],
        [child],
        null,
        source,
      );
    }
    if (from is FixedSizeListType &&
        target is FixedSizeListType &&
        from.size == target.size) {
      final toField = target.valueField;
      final child = _castArray(
        source.children.single,
        toField.type,
        safe: safe,
      );
      final result = Array._(
        target,
        source.length,
        source.offset,
        source._physicalBuffers,
        [child],
        null,
        source,
      );
      result._validate();
      return result;
    }
    if (from is StructType && target is StructType) {
      final children = <Array>[];
      final sources = _structFieldSources(from, target);
      for (var i = 0; i < target.fields.length; i++) {
        final field = target.fields[i];
        final index = sources[i];
        children.add(
          index == null
              ? array(
                  List<Object?>.filled(source.length, null),
                  type: field.type,
                )
              : _castArray(
                  source.children[index].slice(source.offset, source.length),
                  field.type,
                  safe: safe,
                ),
        );
      }
      final result = Array._(
        target,
        source.length,
        0,
        [_visibleValidity(source)],
        children,
        null,
        source,
      );
      result._validate();
      return result;
    }
    if (target is NullType) {
      return Array._(target, source.length, 0, const [], const [], null);
    }
    final fast = _fastCast(source, target, safe);
    if (fast != null) return fast;
    // Dictionary construction consumes decoded values, never physical indices.
    if (target is DictionaryType) {
      final decoded = <_Value?>[];
      final indices = <_Value?>[];
      final lookup = <_Value, int>{};
      for (var i = 0; i < source.length; i++) {
        final value = _castRaw(
          source._rawValue(i),
          source.type,
          target.valueType,
          safe,
          source.dictionary,
        );
        if (value == null) {
          indices.add(null);
          continue;
        }
        final index = lookup.putIfAbsent(value, () {
          decoded.add(value);
          return decoded.length - 1;
        });
        indices.add(_DictionaryIndexValue(index));
      }
      final indexType = target.indexType as IntegerType;
      if (BigInt.from(decoded.length - 1) > indexType.maximum) {
        throw ArrowInvalid(
          'Dictionary of ${decoded.length} values cannot be indexed by '
          '$indexType',
        );
      }
      return Array._fromRaw(
        target,
        indices,
        dictionary: Array._fromRaw(target.valueType, decoded),
      );
    }
    final values = <_Value?>[];
    for (var i = 0; i < source.length; i++) {
      values.add(
        _castRaw(
          source._rawValue(i),
          source.type,
          target,
          safe,
          source.dictionary,
        ),
      );
    }
    return Array._fromRaw(target, values);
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

Uint8List? _visibleValidity(Array source) {
  if (source._physicalBuffers.isEmpty ||
      source._physicalBuffers.first == null) {
    return null;
  }
  final validity = Uint8List((source.length + 7) ~/ 8);
  for (var i = 0; i < source.length; i++) {
    if (source._isValid(i)) validity[i >> 3] |= 1 << (i & 7);
  }
  return validity.asUnmodifiableView();
}

_Value? _castRaw(
  _Value? raw,
  DataType source,
  DataType target,
  bool safe,
  Array? dictionary,
) {
  if (raw == null) return null;
  if (source == target) return raw;
  if (source is DictionaryType && raw is _DictionaryIndexValue) {
    if (dictionary == null) throw ArgumentError('Missing dictionary');
    return _castRaw(
      dictionary._rawValue(raw.index.toInt()),
      source.valueType,
      target,
      safe,
      dictionary.dictionary,
    );
  }
  if (source is ExtensionType && raw is _ExtensionValue) {
    final destination = target is ExtensionType ? target.storageType : target;
    final result = _castRaw(
      raw.storage,
      source.storageType,
      destination,
      safe,
      dictionary,
    );
    return target is ExtensionType && result != null
        ? _ExtensionValue(result)
        : result;
  }
  if (target is ExtensionType) {
    final result = _castRaw(raw, source, target.storageType, safe, dictionary);
    return result == null ? null : _ExtensionValue(result);
  }
  if (raw is _TemporalValue) {
    if (target is IntegerType) {
      return _nativeRaw(raw.value, target, safe: safe, casting: true);
    }
    final result = _castTemporal(raw.value, source, target, safe);
    if (result != null) return result;
    throw ArrowNotImplementedError('Unsupported cast from $source to $target');
  }
  if (raw is _BinaryValue &&
      (target is IntegerType ||
          target is FloatingType ||
          target is DecimalType)) {
    // Arrow parses binary as text for numeric targets.
    return _nativeRaw(
      utf8.decode(raw.bytes),
      target,
      safe: safe,
      casting: true,
    );
  }
  if ((raw is _StringValue || raw is _BinaryValue) &&
      (target is BooleanType ||
          target is DateType ||
          target is TimestampType)) {
    final text = raw is _StringValue
        ? raw.value
        : utf8.decode((raw as _BinaryValue).bytes);
    return switch (target) {
      BooleanType() => _parseBoolean(text),
      DateType() => _parseDate(text, target),
      TimestampType() => _parseTimestamp(text, target),
      _ => throw StateError('unreachable'),
    };
  }
  if (safe &&
      raw is _IntegerValue &&
      source is IntegerType &&
      source.bitWidth <= 32 &&
      target is FloatingType &&
      target.bitWidth == 16 &&
      raw.value.abs() > BigInt.one << 24) {
    // Arrow bounds 8- to 32-bit integers by float32's exact range here.
    throw ArrowInvalid('Integer ${raw.value} is not exactly representable');
  }
  if (raw is _FloatingValue && target is Utf8Type) {
    return _StringValue(_formatFloat(raw));
  }
  if (raw is _DecimalValue && source is DecimalType) {
    return _nativeRaw(
      DecimalValue(raw.unscaled, source.scale),
      target,
      safe: safe,
      casting: true,
    );
  }
  if (raw is _ListValue &&
      (source is ListType || source is FixedSizeListType) &&
      (target is ListType || target is FixedSizeListType)) {
    final from = source is ListType
        ? source.valueField
        : (source as FixedSizeListType).valueField;
    final to = target is ListType
        ? target.valueField
        : (target as FixedSizeListType).valueField;
    if (target is FixedSizeListType && raw.values.length != target.size) {
      throw ArgumentError('Fixed-size list length mismatch');
    }
    return _ListValue([
      for (final child in raw.values)
        _castRaw(child, from.type, to.type, safe, dictionary),
    ]);
  }
  if (raw is _MapValue && source is MapType && target is MapType) {
    return _MapValue([
      for (final entry in raw.entries)
        _MapEntry(
          _castRaw(
                entry.key,
                source.keyField.type,
                target.keyField.type,
                safe,
                dictionary,
              ) ??
              (throw ArgumentError('Map keys cannot be null')),
          _castRaw(
            entry.value,
            source.valueField.type,
            target.valueField.type,
            safe,
            dictionary,
          ),
        ),
    ]);
  }
  if (source is RunEndEncodedType) {
    return _castRaw(raw, source.valuesField.type, target, safe, dictionary);
  }
  if (target is RunEndEncodedType) {
    return _castRaw(raw, source, target.valuesField.type, safe, dictionary);
  }
  if (raw is _StructValue && source is StructType && target is StructType) {
    final result = <_StructEntry>[];
    final sources = _structFieldSources(source, target);
    for (var i = 0; i < target.fields.length; i++) {
      final field = target.fields[i];
      final index = sources[i];
      result.add(
        _StructEntry(
          field.name,
          index == null
              ? null
              : _castRaw(
                  raw.fields[index].value,
                  source.fields[index].type,
                  field.type,
                  safe,
                  dictionary,
                ),
        ),
      );
    }
    return _StructValue(result);
  }
  return _nativeRaw(
    Scalar._fromRaw(source, raw, dictionary: dictionary).asDart(),
    target,
    safe: safe,
    casting: true,
  );
}

BigInt _conversionInteger(Object value) {
  if (value is BigInt) return value;
  if (value is int) return BigInt.from(value);
  throw ArgumentError('Expected integer, got $value');
}

BigInt _rescale(BigInt value, int from, int to, bool safe) {
  final difference = to - from;
  if (difference == 0) return value;
  if (difference.abs() > 10000) {
    throw ArgumentError('Scale difference exceeds supported value range');
  }
  final factor = BigInt.from(10).pow(difference.abs());
  if (difference > 0) return value * factor;
  if (safe && value.remainder(factor) != BigInt.zero) {
    throw ArgumentError('Conversion would lose precision');
  }
  return value ~/ factor;
}

int _unitScale(TimeUnit unit) => switch (unit) {
  TimeUnit.second => 0,
  TimeUnit.millisecond => 3,
  TimeUnit.microsecond => 6,
  TimeUnit.nanosecond => 9,
};

_Value? _nativeRaw(
  Object? value,
  DataType type, {
  bool safe = true,
  bool casting = false,
}) {
  if (value == null) return null;
  if (value is Scalar) {
    if (!value.isValid) return null;
    return _castRaw(
      value._rawValue,
      value.type,
      type,
      safe,
      value is DictionaryScalar ? value.dictionary : value._dictionary,
    );
  }
  if (type is NullType) throw ArgumentError('Non-null value for null datatype');
  if (type is BooleanType) {
    if (value is bool) return _BooleanValue(value);
    if (casting && (value is num || value is BigInt)) {
      return _BooleanValue(value != 0 && value != BigInt.zero);
    }
    if (!casting) throw ArrowInvalid('Cannot convert $value to $type');
  }
  if (type is IntegerType) {
    BigInt n;
    if (_isHostInteger(value)) {
      n = _conversionInteger(value);
    } else if (value is double) {
      // Construction truncates toward zero like PyArrow's builder; a cast
      // with safe=true rejects a fractional part.
      if (!value.isFinite) {
        throw ArrowInvalid('Float $value cannot be converted to $type');
      }
      if (casting && safe && value.truncateToDouble() != value) {
        throw ArgumentError('Float cannot be represented as integer');
      }
      n = BigInt.from(value);
    } else if (casting && value is bool) {
      n = value ? BigInt.one : BigInt.zero;
    } else if (casting && value is String) {
      n = _parseIntegerText(value, type);
    } else if (value is DecimalValue) {
      n = _rescale(value.unscaled, value.scale, 0, casting && safe);
    } else if (casting && value is TemporalValue) {
      n = value.counter;
    } else if (value is bool) {
      throw ArrowTypeError('Cannot convert $value to $type');
    } else {
      throw ArgumentError('Cannot convert $value to integer');
    }
    if (n < type.minimum || n > type.maximum) {
      if (!casting || safe) {
        throw ArgumentError(
          'Integer $n outside ${type.minimum}..${type.maximum}',
        );
      }
      final modulus = BigInt.one << type.bitWidth;
      n = n % modulus;
      if (type.signed && n > type.maximum) n -= modulus;
    }
    return _IntegerValue(n);
  }
  if (type is FloatingType) {
    if (casting && value is DecimalValue) {
      final n = _decimalToFloat(value.unscaled, value.scale, type.bitWidth);
      return type.bitWidth == 64
          ? _FloatingValue.float64(n)
          : _FloatingValue.float32(n);
    }
    double n;
    if (value is num) {
      n = value.toDouble();
    } else if (value is BigInt) {
      n = value.toDouble();
    } else if (casting && value is String) {
      n = _parseFloatText(value, type);
    } else if (value is bool) {
      n = value ? 1 : 0;
    } else {
      throw ArgumentError('Cannot convert $value to float');
    }
    // Python's int-to-float exactness rules apply to host integers.
    final integral = _isHostInteger(value);
    if (!casting &&
        integral &&
        (_conversionInteger(value) < _minInt ||
            _conversionInteger(value) > _maxInt)) {
      throw ArrowInvalid('Integer $value does not fit int64');
    }
    if ((safe || !casting) &&
        integral &&
        (!n.isFinite || BigInt.from(n) != _conversionInteger(value))) {
      throw ArgumentError('Integer is not exactly representable as float');
    }
    if ((safe || !casting) && integral) {
      // Arrow checks float16 against the float64 integer range.
      final bound = BigInt.one << (type.bitWidth == 32 ? 24 : 53);
      if (_conversionInteger(value).abs() > bound) {
        throw ArgumentError(
          'Integer outside exactly representable floating range',
        );
      }
    }
    if (type.bitWidth == 64) return _FloatingValue.float64(n);
    if (type.bitWidth == 32) return _FloatingValue.float32(n);
    return _FloatingValue.float16(_half(n));
  }
  if (type is Utf8Type) {
    if (value is String) return _StringValue(value);
    if (value is Uint8List) return _StringValue(utf8.decode(value));
    if (casting && value is DecimalValue) {
      return _StringValue(_decimalText(value.unscaled, value.scale));
    }
    if (casting && (value is num || value is BigInt || value is bool)) {
      return _StringValue(value.toString());
    }
  }
  if (type is BinaryType || type is FixedSizeBinaryType) {
    final bytes = value is List<int>
        ? value
        : value is String
        ? utf8.encode(value)
        : null;
    if (bytes != null) {
      if (type is FixedSizeBinaryType && bytes.length != type.byteWidth) {
        throw ArgumentError(
          'Expected ${type.byteWidth} bytes, got ${bytes.length}',
        );
      }
      return _BinaryValue(bytes);
    }
  }
  if (type is MapType) {
    final Iterable<(Object?, Object?)> pairs = switch (value) {
      Map() => value.entries.map((e) => (e.key, e.value)),
      List() when value is! Uint8List => value.map(
        (entry) => switch (entry) {
          (Object? key, Object? item) => (key, item),
          MapEntry(:final key, :final value) => (key, value),
          List(length: 2) => (entry[0], entry[1]),
          _ when !casting => throw ArrowTypeError(
            'Map entries must be (key, value) records, MapEntry, or pairs',
          ),
          _ => throw ArgumentError(
            'Map entries must be (key, value) records, MapEntry, or pairs',
          ),
        },
      ),
      _ when !casting => throw ArrowTypeError('Cannot convert $value to $type'),
      _ => throw ArgumentError('Expected map or list of entries'),
    };
    return _MapValue([
      for (final (key, item) in pairs)
        _MapEntry(
          _nativeRaw(key, type.keyField.type, safe: safe, casting: casting) ??
              (throw ArgumentError('Map keys cannot be null')),
          _nativeRaw(item, type.valueField.type, safe: safe, casting: casting),
        ),
    ]);
  }
  if (type is IntervalType) {
    if (value is IntervalValue && value.unit == type.unit) {
      return _IntervalValue(value);
    }
    if (type.unit == IntervalUnit.monthDayNano) {
      if (value case (int months, int days, Object nanoseconds)) {
        return _IntervalValue(
          IntervalValue.monthDayNano(months, days, nanoseconds),
        );
      }
      if (value case [int months, int days, Object nanoseconds]) {
        return _IntervalValue(
          IntervalValue.monthDayNano(months, days, nanoseconds),
        );
      }
      if (value is Duration) {
        // Python's timedelta split: whole days and the remaining nanoseconds.
        final micros = BigInt.from(value.inMicroseconds);
        final day = BigInt.from(Duration.microsecondsPerDay);
        final days = _floorDivide(micros, day);
        return _IntervalValue(
          IntervalValue.monthDayNano(
            0,
            days.toInt(),
            (micros - days * day) * BigInt.from(1000),
          ),
        );
      }
    }
    if (!casting) throw ArrowTypeError('Cannot convert $value to $type');
    throw ArgumentError('Cannot convert $value to $type');
  }
  if (type is RunEndEncodedType) {
    return _nativeRaw(
      value,
      type.valuesField.type,
      safe: safe,
      casting: casting,
    );
  }
  if (type is UnionType) {
    throw ArrowNotImplementedError(
      'Union arrays cannot be built from native values; use Array.fromBuffers',
    );
  }
  if (type is DecimalType) {
    BigInt unscaled;
    if (value is DecimalValue) {
      // Construction never drops digits, even with safe=false.
      unscaled = _rescale(
        value.unscaled,
        value.scale,
        type.scale,
        safe || !casting,
      );
    } else if (_isHostInteger(value)) {
      unscaled = _rescale(_conversionInteger(value), 0, type.scale, true);
    } else if (casting && value is double) {
      // Arrow rounds the exact binary value half to even; safe=false turns
      // NaN, infinities and overflow into zero instead of failing.
      final rounded = value.isFinite
          ? _roundDoubleToScale(value, type.scale)
          : null;
      if (rounded == null || rounded.abs().toString().length > type.precision) {
        if (safe) {
          throw ArrowInvalid('Cannot convert $value to $type without overflow');
        }
        return _DecimalValue(BigInt.zero);
      }
      unscaled = rounded;
    } else if (casting && value is String) {
      final text = value.toString();
      final match = RegExp(
        r'^([+-]?)(?=\.?\d)(\d*)(?:\.(\d*))?(?:[eE]([+-]?\d+))?$',
      ).firstMatch(text);
      if (match == null) throw ArgumentError('Invalid decimal $text');
      final fraction = match.group(3) ?? '';
      final coefficient = BigInt.parse(
        '${match.group(1)}${match.group(2)}$fraction',
      );
      unscaled = _rescale(
        coefficient,
        fraction.length - int.parse(match.group(4) ?? '0'),
        type.scale,
        safe,
      );
    } else if (!casting && value is! bool) {
      throw ArrowTypeError('Cannot convert $value to $type');
    } else {
      throw ArgumentError('Expected exact decimal or integer');
    }
    if (unscaled.abs().toString().length > type.precision) {
      throw ArgumentError('Decimal exceeds precision ${type.precision}');
    }
    return _DecimalValue(unscaled);
  }
  if (type is DateType ||
      type is TimeType ||
      type is TimestampType ||
      type is DurationType) {
    final unit = switch (type) {
      DateType t => t.unit == DateUnit.day ? null : TimeUnit.millisecond,
      TimeType t => t.unit,
      TimestampType t => t.unit,
      DurationType t => t.unit,
      _ => null,
    };
    BigInt n;
    if (value is int || value is BigInt) {
      n = _conversionInteger(value);
    } else if (!casting && value is double) {
      // The builder truncates a float to an integer counter. Python raises
      // a plain ValueError for NaN and an OverflowError for infinity.
      if (value.isNaN) {
        throw _PythonValueError('cannot convert float NaN to integer');
      }
      if (value.isInfinite) {
        throw ArrowInvalid('Float $value cannot be converted to $type');
      }
      n = BigInt.from(value);
    } else if (!casting && value is DecimalValue) {
      n = _rescale(value.unscaled, value.scale, 0, false);
    } else if (type is DateType &&
        (value is DateTime ||
            value is TemporalValue && value.kind == 'timestamp')) {
      // A DateTime contributes its own calendar date; a timestamp is floored
      // to its (zone-local) day, as Arrow's timestamp-to-date cast does.
      final BigInt days;
      if (value is DateTime) {
        days = BigInt.from(
          DateTime.utc(
                value.year,
                value.month,
                value.day,
              ).millisecondsSinceEpoch ~/
              Duration.millisecondsPerDay,
        );
      } else {
        final timestamp = value as TemporalValue;
        final unit = TimestampType(
          timestamp.unit,
          timeZone: timestamp.timeZone,
        );
        days = _floorDivide(
          _localCounter(timestamp.counter, unit),
          _secondsPerDay * _perSecond(timestamp.unit),
        );
      }
      n = type.unit == DateUnit.day
          ? days
          : days * BigInt.from(Duration.millisecondsPerDay);
    } else {
      BigInt counter;
      int scale;
      if (value is TemporalValue) {
        counter = value.counter;
        if (value.kind == 'date' && value.dateUnit == DateUnit.day) {
          counter *= BigInt.from(86400);
          scale = 0;
        } else {
          scale = _unitScale(value.unit);
        }
      } else if (value is DateTime && type is TimestampType) {
        counter = BigInt.from(value.microsecondsSinceEpoch);
        scale = 6;
      } else if (value is Duration && type is DurationType) {
        counter = BigInt.from(value.inMicroseconds);
        scale = 6;
      } else if (!casting && value is! num && value is! DecimalValue) {
        throw ArrowTypeError('Cannot convert $value to $type');
      } else {
        throw ArgumentError('Cannot convert $value to temporal datatype');
      }
      if (unit == null) {
        final micros = _rescale(counter, scale, 6, safe);
        final day = BigInt.from(86400000000);
        if (safe && micros.remainder(day) != BigInt.zero) {
          throw ArgumentError('Date conversion loses time of day');
        }
        n = micros ~/ day;
      } else if (!casting) {
        // Host DateTime and Duration values are floored to the unit.
        final target = _unitScale(unit);
        n = target >= scale
            ? counter * BigInt.from(10).pow(target - scale)
            : _floorDivide(counter, BigInt.from(10).pow(scale - target));
      } else {
        n = _rescale(counter, scale, _unitScale(unit), safe);
      }
    }
    final width =
        type is DateType && type.unit == DateUnit.day ||
            type is TimeType &&
                (type.unit == TimeUnit.second ||
                    type.unit == TimeUnit.millisecond)
        ? 32
        : 64;
    final checked = _nativeRaw(
      n,
      IntegerType(width),
      safe: safe,
      casting: casting,
    ) as _IntegerValue;
    if (type is TimeType) {
      final endOfDay =
          BigInt.from(86400) * BigInt.from(10).pow(_unitScale(type.unit));
      if (checked.value.isNegative || checked.value >= endOfDay) {
        throw RangeError('Time counter must fall within one day');
      }
    }
    return _TemporalValue(checked.value);
  }
  if (type is ListType || type is FixedSizeListType) {
    if (value is! List) {
      if (!casting && value is! String) {
        throw ArrowTypeError('Cannot convert $value to $type');
      }
      throw ArgumentError('Expected list');
    }
    final field = type is ListType
        ? type.valueField
        : (type as FixedSizeListType).valueField;
    if (type is FixedSizeListType && value.length != type.size) {
      throw ArgumentError('Fixed-size list length mismatch');
    }
    return _ListValue([
      for (final child in value)
        _nativeRaw(child, field.type, safe: safe, casting: casting),
    ]);
  }
  if (type is StructType) {
    // PyArrow also builds a struct from a sequence of (name, value) pairs.
    if (!casting &&
        value is List &&
        value.every((e) => e is (String, Object?))) {
      value = <Object?, Object?>{
        for (final entry in value.cast<(String, Object?)>()) entry.$1: entry.$2,
      };
    }
    if (value is! Map) {
      if (!casting) throw ArrowTypeError('Cannot convert $value to $type');
      throw ArgumentError('Expected struct map');
    }
    return _StructValue([
      for (final field in type.fields)
        _StructEntry(
          field.name,
          _nativeRaw(
            value[field.name],
            field.type,
            safe: safe,
            casting: casting,
          ),
        ),
    ]);
  }
  if (type is ExtensionType) {
    final storage = _nativeRaw(
      value,
      type.storageType,
      safe: safe,
      casting: casting,
    );
    return storage == null ? null : _ExtensionValue(storage);
  }
  if (!casting) {
    throw ArrowTypeError(
      'Cannot convert ${value.runtimeType} value $value to $type',
    );
  }
  throw ArrowNotImplementedError(
    'Conversion of ${value.runtimeType} to $type is unsupported',
  );
}

BigInt _floorDivide(BigInt a, BigInt b) {
  final quotient = a ~/ b;
  return a.remainder(b) < BigInt.zero ? quotient - BigInt.one : quotient;
}

final _hexIntegerText = RegExp(r'^0[xX]([0-9a-fA-F]+)$');
final _signedIntegerText = RegExp(r'^-?[0-9]+$');
final _unsignedIntegerText = RegExp(r'^[0-9]+$');

/// Parses [text] as Arrow's string-to-integer cast does: optional `-` (signed
/// types only) and decimal digits, or `0x` with at most bitWidth/4 hex digits
/// reinterpreted in two's complement. No whitespace, `+`, or out-of-range.
BigInt _parseIntegerText(String text, IntegerType type) {
  BigInt? n;
  final hex = _hexIntegerText.firstMatch(text);
  if (hex != null) {
    final digits = hex[1]!;
    if (digits.length <= type.bitWidth ~/ 4) {
      n = BigInt.parse(digits, radix: 16);
      if (type.signed && n > type.maximum) n -= BigInt.one << type.bitWidth;
    }
  } else if ((type.signed ? _signedIntegerText : _unsignedIntegerText).hasMatch(
    text,
  )) {
    n = BigInt.parse(text);
    if (n < type.minimum || n > type.maximum) n = null;
  }
  if (n == null) {
    throw ArrowInvalid("Failed to parse string: '$text' as a scalar of $type");
  }
  return n;
}

final _floatText = RegExp(
  r'^[+-]?(?:(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|(inf(?:inity)?)'
  r'|(nan(?:\([0-9A-Za-z_]*\))?))$',
  caseSensitive: false,
);

/// Accepts the same spellings as Arrow's string-to-float cast: decimal or
/// exponent notation with an optional sign, and case-insensitive `inf`,
/// `infinity`, `nan`. No surrounding whitespace or hexadecimal floats.
///
/// Values are correctly rounded for float64 only. Float32 (and float16)
/// targets parse to the nearest double first and then round that double, so
/// a decimal string within about 2^-29 relative of a float32 rounding
/// midpoint can land one float32 ULP away from Arrow, which rounds the
/// decimal directly: `'1.00000005960464477539062500000001'` gives `1.0`
/// where PyArrow gives `1.0000001192092896`.
double _parseFloatText(String text, FloatingType type) {
  final match = _floatText.firstMatch(text);
  if (match == null) {
    throw ArrowInvalid("Failed to parse string: '$text' as a scalar of $type");
  }
  if (match[2] != null) return double.nan;
  if (match[1] != null) {
    return text.startsWith('-') ? double.negativeInfinity : double.infinity;
  }
  return double.parse(text);
}

/// Arrow's decimal text: plain notation when the scale is non-negative and
/// the adjusted exponent is at least -6, otherwise scientific (`1.2E+3`).
String _decimalText(BigInt unscaled, int scale) {
  final sign = unscaled.isNegative ? '-' : '';
  final digits = unscaled.abs().toString();
  final adjusted = digits.length - 1 - scale;
  if (scale >= 0 && adjusted >= -6) {
    if (scale == 0) return '$sign$digits';
    if (digits.length > scale) {
      final point = digits.length - scale;
      return '$sign${digits.substring(0, point)}.${digits.substring(point)}';
    }
    return '${sign}0.${'0' * (scale - digits.length)}$digits';
  }
  final fraction = digits.length > 1 ? '.${digits.substring(1)}' : '';
  final exponent = adjusted >= 0 ? '+$adjusted' : '$adjusted';
  return '$sign${digits[0]}${fraction}E$exponent';
}

/// Arrow's float-to-string cast: double-conversion shortest round-trip
/// digits (as float32 for float32 values, as float64 otherwise), fixed
/// notation for decimal exponents in (-6, 10], else `d.ddde±x`.
String _formatFloat(_FloatingValue raw) => _formatDouble(
  _floating(raw),
  float32Bits: raw.bitWidth == 32 ? raw.bits.toInt() : null,
);

/// [_formatFloat] of [value]; [float32Bits] is set for a float32 value.
String _formatDouble(double value, {int? float32Bits}) {
  if (value.isNaN) return 'nan';
  final sign = value.isNegative ? '-' : '';
  if (value.isInfinite) return '${sign}inf';
  if (value == 0) return '${sign}0';
  final (digits, point) = float32Bits != null
      ? _shortestFloat32(float32Bits)
      : _shortestDigits(value.abs());
  String body;
  if (point > -6 && point <= 10) {
    if (point <= 0) {
      body = '0.${'0' * -point}$digits';
    } else if (point >= digits.length) {
      body = '$digits${'0' * (point - digits.length)}';
    } else {
      body = '${digits.substring(0, point)}.${digits.substring(point)}';
    }
  } else {
    final exponent = point - 1;
    final fraction = digits.length > 1 ? '.${digits.substring(1)}' : '';
    body = '${digits[0]}${fraction}e${exponent >= 0 ? '+' : ''}$exponent';
  }
  return '$sign$body';
}

/// Shortest round-trip digits of a positive finite double (Dart's `toString`
/// is shortest round-trip on every platform), as (digits, decimal point):
/// value = 0.digits × 10^point.
(String, int) _shortestDigits(double value) {
  final text = value.toString();
  final e = text.indexOf('e');
  final mantissa = e < 0 ? text : text.substring(0, e);
  final exponent = e < 0 ? 0 : int.parse(text.substring(e + 1));
  final dot = mantissa.indexOf('.');
  final digits = dot < 0
      ? mantissa
      : mantissa.substring(0, dot) + mantissa.substring(dot + 1);
  var first = 0;
  while (first < digits.length && digits.codeUnitAt(first) == 0x30) {
    first++;
  }
  var last = digits.length;
  while (last > first && digits.codeUnitAt(last - 1) == 0x30) {
    last--;
  }
  final point = (dot < 0 ? mantissa.length : dot) + exponent - first;
  return (digits.substring(first, last), point);
}

/// Shortest decimal digits that round-trip to the float32 with [bits]
/// (positive, finite, non-zero), choosing the closest such candidate, as
/// double-conversion's `ToShortestSingle` does. Exact BigInt arithmetic.
(String, int) _shortestFloat32(int bits) {
  final biased = (bits >> 23) & 0xff;
  final fraction = bits & 0x7fffff;
  final m = biased == 0 ? fraction : fraction | 0x800000;
  final e = biased == 0 ? -149 : biased - 150;
  // Work in units of 2^(e-2): value = 4m, neighbours' midpoints at ±2 (or
  // -1 below a power of two whose predecessor has a smaller exponent).
  final value = BigInt.from(4 * m);
  final high = BigInt.from(4 * m + 2);
  final low = BigInt.from(fraction == 0 && biased > 1 ? 4 * m - 1 : 4 * m - 2);
  final inclusive = m.isEven;
  final ten = BigInt.from(10);
  final binaryUp = e - 2 > 0 ? BigInt.one << (e - 2) : BigInt.one;
  final binaryDown = e - 2 < 0 ? BigInt.one << (2 - e) : BigInt.one;
  // Compare d·10^s against x·2^(e-2) as integers.
  BigInt left(BigInt d, int s) =>
      d * (s > 0 ? ten.pow(s) : BigInt.one) * binaryDown;
  BigInt right(BigInt x, int s) =>
      x * (s < 0 ? ten.pow(-s) : BigInt.one) * binaryUp;
  var k = (math.log(m * math.pow(2.0, e)) / math.ln10).floor();
  while (left(BigInt.one, k) > right(value, k)) {
    k--;
  }
  while (left(BigInt.one, k + 1) <= right(value, k + 1)) {
    k++;
  }
  for (var precision = 1; ; precision++) {
    final s = k - precision + 1;
    final floor = right(value, s) ~/ left(BigInt.one, s);
    BigInt? best;
    BigInt? bestDistance;
    for (final candidate in [floor, floor + BigInt.one]) {
      final scaled = left(candidate, s);
      final lowBound = right(low, s);
      final highBound = right(high, s);
      final inside = inclusive
          ? scaled >= lowBound && scaled <= highBound
          : scaled > lowBound && scaled < highBound;
      if (!inside) continue;
      final distance = (scaled - right(value, s)).abs();
      // Exact ties take the even candidate, matching double-conversion.
      if (bestDistance == null ||
          distance < bestDistance ||
          distance == bestDistance && candidate.isEven) {
        best = candidate;
        bestDistance = distance;
      }
    }
    if (best != null) {
      final text = best.toString();
      final point = k + 1 + (text.length - precision);
      return (text.replaceFirst(RegExp(r'0+$'), ''), point);
    }
  }
}

/// The exact binary value of finite [value] times 10^[scale], rounded half
/// to even.
BigInt _roundDoubleToScale(double value, int scale) {
  final data = ByteData(8)..setFloat64(0, value);
  final high = data.getUint32(0);
  final exponentBits = (high >> 20) & 0x7ff;
  var mantissa =
      (BigInt.from(high & 0xfffff) << 32) | BigInt.from(data.getUint32(4));
  if (exponentBits != 0) mantissa |= BigInt.one << 52;
  final exponent = (exponentBits == 0 ? 1 : exponentBits) - 1075;
  var numerator = mantissa;
  var denominator = BigInt.one;
  if (exponent >= 0) {
    numerator <<= exponent;
  } else {
    denominator <<= -exponent;
  }
  final power = BigInt.from(10).pow(scale.abs());
  if (scale >= 0) {
    numerator *= power;
  } else {
    denominator *= power;
  }
  var quotient = numerator ~/ denominator;
  final twice = (numerator - quotient * denominator) * BigInt.two;
  if (twice > denominator || twice == denominator && quotient.isOdd) {
    quotient += BigInt.one;
  }
  return value.isNegative ? -quotient : quotient;
}

/// Arrow's decimal-to-float conversion, reproduced operation by operation
/// in the target precision: the unscaled integer (built from 64-bit words)
/// times a tabulated power of ten, splitting off the whole part first when
/// the unscaled value exceeds the target's exactly representable integers.
/// The result is a double holding a float32 value for [bitWidth] 32.
double _decimalToFloat(BigInt unscaled, int scale, int bitWidth) {
  if (unscaled.isNegative) return -_decimalToFloat(-unscaled, scale, bitWidth);
  final single = bitWidth == 32;
  final scratch = Float32List(1);
  double round(double x) => single ? (scratch..[0] = x)[0] : x;
  double integer(BigInt value) {
    final words = <BigInt>[];
    for (var v = value; v > BigInt.zero; v >>= 64) {
      words.add(v.toUnsigned(64));
    }
    var x = 0.0;
    for (final word in words.reversed) {
      final part = single ? _bigToFloat32(word) : word.toDouble();
      x = round(x * 18446744073709551616.0 + part);
    }
    return x;
  }

  double power(int exponent) => round(
    exponent.abs() <= 38
        ? double.parse('1e$exponent')
        : math.pow(10, exponent).toDouble(),
  );
  double noSplit(BigInt value, int scale) =>
      round(integer(value) * power(-scale));
  if (scale <= 0 || unscaled <= BigInt.one << (single ? 24 : 53)) {
    return noSplit(unscaled, scale);
  }
  final factor = BigInt.from(10).pow(scale);
  return round(
    noSplit(unscaled ~/ factor, 0) + noSplit(unscaled.remainder(factor), scale),
  );
}

/// The nearest float32 (ties to even) to a nonnegative integer.
double _bigToFloat32(BigInt value) {
  final shift = value.bitLength - 24;
  if (shift <= 0) return value.toDouble();
  var top = value >> shift;
  final rest = value - (top << shift);
  final half = BigInt.one << (shift - 1);
  if (rest > half || rest == half && top.isOdd) top += BigInt.one;
  return top.toDouble() * math.pow(2, shift).toDouble();
}

/// The nearest float16 bits (ties to even) to [value].
int _half(double value, [ByteData? scratch]) {
  final data = scratch ?? ByteData(4);
  data.setFloat32(0, value, Endian.little);
  var bits = data.getUint32(0, Endian.little);
  final single = data.getFloat32(0, Endian.little);
  if (single != value && !value.isNaN) {
    // Round the float32 step to odd so the float16 step sees the lost bits.
    if (single.abs() > value.abs()) bits--;
    bits |= 1;
  }
  final sign = (bits >> 16) & 0x8000;
  final exponent = ((bits >> 23) & 255) - 127;
  final fraction = bits & 0x7fffff;
  if (exponent == 128) return sign | 0x7c00 | (fraction == 0 ? 0 : 0x200);
  if (exponent > 15) return sign | 0x7c00;
  if (exponent < -25) return sign;
  final significand = fraction | 0x800000;
  final shift = exponent < -14 ? -exponent - 1 : 13;
  var rounded = significand >> shift;
  final remainder = significand & ((1 << shift) - 1);
  final halfway = 1 << (shift - 1);
  if (remainder > halfway || remainder == halfway && rounded.isOdd) rounded++;
  return sign | (exponent < -14 ? rounded : ((exponent + 14) << 10) + rounded);
}
