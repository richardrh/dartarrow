part of 'core.dart';

// Conditional and selection-by-value compute functions: if_else,
// case_when, choose, coalesce, replace_with_mask, fill_null_forward and
// fill_null_backward, the set lookups is_in and index_in, and cast.
// Each picks rows out of the concatenated arguments with one gather, so
// that every type, nested and dictionary ones included, works the same.

/// PyArrow's `SetLookupOptions`: the [valueSet] to look values up in;
/// with [skipNulls] a null never matches.
final class SetLookupOptions extends FunctionOptions {
  const SetLookupOptions(this.valueSet, {this.skipNulls = false});
  final Object valueSet;
  final bool skipNulls;
}

/// PyArrow's `CastOptions`: the [targetType] and which lossy conversions
/// are allowed.
final class CastOptions extends FunctionOptions {
  const CastOptions({
    this.targetType,
    this.allowIntOverflow = false,
    this.allowTimeTruncate = false,
    this.allowTimeOverflow = false,
    this.allowDecimalTruncate = false,
    this.allowFloatTruncate = false,
    this.allowInvalidUtf8 = false,
  });

  /// Options that reject every lossy conversion.
  const CastOptions.safe([this.targetType])
    : allowIntOverflow = false,
      allowTimeTruncate = false,
      allowTimeOverflow = false,
      allowDecimalTruncate = false,
      allowFloatTruncate = false,
      allowInvalidUtf8 = false;

  /// Options that allow every lossy conversion.
  const CastOptions.unsafe([this.targetType])
    : allowIntOverflow = true,
      allowTimeTruncate = true,
      allowTimeOverflow = true,
      allowDecimalTruncate = true,
      allowFloatTruncate = true,
      allowInvalidUtf8 = true;

  final DataType? targetType;
  final bool allowIntOverflow;
  final bool allowTimeTruncate;
  final bool allowTimeOverflow;
  final bool allowDecimalTruncate;
  final bool allowFloatTruncate;
  final bool allowInvalidUtf8;
}

// ------------------------------------------------------- common type --

/// Arrow's common type of the value arguments of `coalesce`, `if_else`
/// and `case_when`, or null if there is none.
DataType? _commonValueType(List<DataType> types) {
  final first = types.first;
  if (types.every((t) => t == first) && first is! DecimalType) return first;
  final known = [for (final t in types) t is DictionaryType ? t.valueType : t];
  if (known.any((t) => t is NullType)) return null;
  if (known.any((t) => t is DecimalType)) {
    final numeric = known.every(
      (t) => t is DecimalType || _isInteger(t) || t is FloatingType,
    );
    if (!numeric) return null;
    if (known.any((t) => t is FloatingType)) return float64();
    var scale = 0;
    var digits = 0;
    var wide = false;
    for (final t in known) {
      final (p, s) = _decimalShape(t);
      scale = math.max(scale, s);
      digits = math.max(digits, p - s);
      if (t is DecimalType && t.bitWidth == 256) wide = true;
    }
    return DecimalType(digits + scale, scale, bitWidth: wide ? 256 : 128);
  }
  if (known.every((t) => t == known.first)) return known.first;
  if (known.every((t) => _isInteger(t) || _isWideFloat(t))) {
    return known.reduce((a, b) => _commonNumeric(a, b)!);
  }
  if (known.every((t) => t is DateType || t is TimestampType)) {
    final zones = {
      for (final t in known)
        if (t is TimestampType) t.timeZone,
    };
    if (zones.length > 1) {
      // Arrow then falls back to the kernel of the first type.
      return known.every((t) => t is TimestampType) ? known.first : null;
    }
    final unit = [for (final t in known) _unitOf(t)].reduce(_maxUnit);
    if (zones.isEmpty) {
      return known.any((t) => t is DateType && t.unit == DateUnit.millisecond)
          ? date64()
          : date32();
    }
    final hasSeconds = known.any(
      (t) =>
          t is TimestampType || t is DateType && t.unit == DateUnit.millisecond,
    );
    return TimestampType(
      hasSeconds ? unit : TimeUnit.second,
      timeZone: zones.single,
    );
  }
  if (known.every((t) => t is TimeType)) {
    return TimeType([for (final t in known) _unitOf(t)].reduce(_maxUnit));
  }
  if (known.every((t) => t is DurationType)) {
    return DurationType([for (final t in known) _unitOf(t)].reduce(_maxUnit));
  }
  if (known.every((t) => _isBytes(t) && !_isView(t))) {
    final large = known.any(
      (t) =>
          t is Utf8Type && t.offsetWidth == OffsetWidth.large ||
          t is BinaryType && t.offsetWidth == OffsetWidth.large,
    );
    final width = large ? OffsetWidth.large : OffsetWidth.normal;
    return known.every((t) => t is Utf8Type)
        ? Utf8Type(width)
        : BinaryType(width);
  }
  return null;
}

extension on List<DataType> {
  List<DataType> ifEmpty(DataType fallback) => isEmpty ? [fallback] : this;
}

bool _isTemporal(DataType t) =>
    t is DateType || t is TimestampType || t is TimeType || t is DurationType;

/// Whether the conditional kernels handle values of [type].
bool _hasConditionalKernel(DataType type) =>
    !_isView(type) && type is! RunEndEncodedType && type is! ExtensionType;

/// The rows of [operands], cast to [type], one after the other with
/// [length] rows each.
Array _stacked(List<_Operand> operands, DataType type, int length) =>
    _concatArrays([for (final o in operands) _expand(o.cast(type), length)]);

/// Whether row [i] of the boolean operand [o] is valid and true; null if
/// it is null.
bool? _flag(_Operand o, int i) {
  final array = o.array;
  if (array.type is NullType) return null;
  final j = i * o.stride;
  if (!array._isValid(j)) return null;
  return _bitAt(array._physicalBuffers[1]!, array.offset + j);
}

// ---------------------------------------------------------- if_else --

Array _ifElse(List<_Operand> args, int length) {
  final [cond, left, right] = args;
  if (cond.type is! BooleanType && cond.type is! NullType) {
    throw _noKernel('if_else', [cond.type, left.type, right.type]);
  }
  final type = _commonValueType(
    [
      for (final t in [left.type, right.type])
        if (t is! NullType) t,
    ].ifEmpty(const NullType()),
  );
  if (type == null &&
      (_childFields(left.type).isNotEmpty ||
          _childFields(right.type).isNotEmpty)) {
    throw ArrowTypeError(
      'All types must be compatible, expected: ${left.type}, but got: '
      '${right.type}',
    );
  }
  if (type == null || !_hasConditionalKernel(type)) {
    throw _noKernel('if_else', [cond.type, left.type, right.type]);
  }
  final all = _stacked([left, right], type, length);
  return _takeArray(all, [
    for (var i = 0; i < length; i++)
      switch (_flag(cond, i)) {
        null => null,
        true => i,
        false => length + i,
      },
  ]);
}

// --------------------------------------------------------- coalesce --

Array _coalesce(List<_Operand> args, int length) {
  final types = [for (final a in args) a.type];
  final type = _commonValueType(types);
  if (type == null || !_hasConditionalKernel(type)) {
    throw _noKernel('coalesce', types);
  }
  final all = _stacked(args, type, length);
  final rows = List<int?>.filled(length, null);
  for (var i = 0; i < length; i++) {
    for (var k = 0; k < args.length; k++) {
      if (all._isValid(k * length + i)) {
        rows[i] = k * length + i;
        break;
      }
    }
  }
  return _takeArray(all, rows);
}

// ----------------------------------------------------------- choose --

Array _choose(List<_Operand> args, int length) {
  final types = [for (final a in args) a.type];
  final index = args.first;
  final values = args.sublist(1);
  final valueTypes = [for (final v in values) v.type];
  final first = valueTypes.first is DictionaryType
      ? (valueTypes.first as DictionaryType).valueType
      : valueTypes.first;
  // One type is kept as it is (decimals too); dictionaries decode.
  final type =
      valueTypes.every((t) => (t is DictionaryType ? t.valueType : t) == first)
      ? first
      : _commonValueType(valueTypes);
  if (type == null ||
      !_hasConditionalKernel(type) ||
      type is DecimalType && !_isWideDecimal(type) ||
      _childFields(type).isNotEmpty) {
    throw _noKernel('choose', types);
  }
  final indices = _int64s(index.cast(int64()).array);
  final all = _stacked(values, type, length);
  final rows = List<int?>.filled(length, null);
  for (var i = 0; i < length; i++) {
    final j = i * index.stride;
    if (!index.array._isValid(j)) continue;
    final k = indices[j];
    if (k < 0 || k >= values.length) {
      throw RangeError('choose: index $k out of range');
    }
    rows[i] = k * length + i;
  }
  return _takeArray(all, rows);
}

// -------------------------------------------------------- case_when --

Array _caseWhen(List<_Operand> args, int length) {
  final cond = args.first;
  final condType = cond.type;
  final values = args.sublist(1);
  if (condType is! StructType ||
      condType.fields.any((f) => f.type is! BooleanType)) {
    throw ArrowTypeError(
      'case_when: first argument must be a struct of boolean, got $condType',
    );
  }
  final cases = condType.fields.length;
  if (values.length != cases && values.length != cases + 1) {
    throw ArrowInvalid(
      'case_when: number of value arguments must equal number of '
      'conditions or one more for an else clause',
    );
  }
  if (values.isEmpty) {
    throw ArrowInvalid('case_when: at least one value is required');
  }
  if (cond.array.nullCount != 0) {
    throw ArrowInvalid('cond struct must not have top-level nulls');
  }
  final types = [for (final v in values) v.type];
  final type = _commonValueType(types);
  if (type == null || !_hasConditionalKernel(type)) {
    throw _noKernel('case_when', [condType, ...types]);
  }
  final all = _stacked(values, type, length);
  final fields = [
    for (final f in _flattenStructRaw(cond.array)) _Operand(f, cond.stride),
  ];
  final rows = List<int?>.filled(length, null);
  for (var i = 0; i < length; i++) {
    if (cond.array._isValid(i * cond.stride)) {
      var k = 0;
      while (k < cases && _flag(fields[k], i) != true) {
        k++;
      }
      if (k < cases) {
        rows[i] = k * length + i;
        continue;
      }
    }
    if (values.length > cases) rows[i] = cases * length + i;
  }
  return _takeArray(all, rows);
}

/// The children of a struct array, sliced to it, without its validity.
List<Array> _flattenStructRaw(Array array) => [
  for (final child in array.children) child.slice(array.offset, array.length),
];

// ------------------------------------------------- replace_with_mask --

bool _fillsNulls(DataType type) =>
    _hasConditionalKernel(type) &&
    _childFields(type).isEmpty &&
    type is! DictionaryType &&
    type is! DurationType &&
    !(type is DecimalType && !_isWideDecimal(type));

Object _replaceWithMask(List<Object?> args, FunctionOptions? options) {
  _checkArity('replace_with_mask', args, 3);
  final values = _datum(args[0]);
  final mask = _datum(args[1]);
  final replacements = _datum(args[2]);
  DataType typeOf(Object d) => switch (d) {
    Array(:final type) ||
    ChunkedArray(:final type) ||
    Scalar(:final type) => type,
    _ => throw StateError('unreachable'),
  };
  final type = typeOf(values);
  final maskType = typeOf(mask);
  if (!_fillsNulls(type) || maskType is! BooleanType) {
    throw _noKernel('replace_with_mask', [
      type,
      maskType,
      typeOf(replacements),
    ]);
  }
  if (typeOf(replacements) != type) {
    throw ArrowNotImplementedError(
      'Replacements must be of same type (expected $type but got '
      '${typeOf(replacements)})',
    );
  }
  final data = switch (values) {
    Array() => values,
    ChunkedArray() => _combine(values),
    _ => _arrayOf([values], type),
  };
  final n = data.length;
  final flags = switch (mask) {
    Scalar() => List<bool?>.filled(
      n,
      mask.isValid ? (mask._rawValue! as _BooleanValue).value : null,
    ),
    ChunkedArray() => throw ArrowInvalid(
      'replace_with_mask: a chunked mask is not supported',
    ),
    _ => _maskList(mask, type),
  };
  if (flags.length != n) {
    throw ArrowInvalid(
      'Mask must be of same length as array (expected $n items but got '
      '${flags.length} items)',
    );
  }
  final source = switch (replacements) {
    Array() => replacements,
    ChunkedArray() => _combine(replacements),
    _ => _takeArray(
      _arrayOf([replacements], type),
      List.filled(flags.where((f) => f == true).length, 0),
    ),
  };
  final all = _concatArrays([data, source]);
  var next = 0;
  final rows = <int?>[];
  for (var i = 0; i < n; i++) {
    switch (flags[i]) {
      case null:
        rows.add(null);
      case false:
        rows.add(i);
      case true:
        if (next >= source.length) {
          throw ArrowInvalid(
            'Replacement array must be of appropriate length (expected '
            '${flags.where((f) => f == true).length} items but got '
            '${source.length} items)',
          );
        }
        rows.add(n + next++);
    }
  }
  final result = _takeArray(all, rows);
  return switch (values) {
    Array() => result,
    ChunkedArray(:final chunks) => _sliceLike(result, chunks),
    _ => result[0],
  };
}

/// [result] cut into chunks of the lengths of [chunks].
ChunkedArray _sliceLike(Array result, List<Array> chunks) {
  var start = 0;
  final out = <Array>[];
  for (final chunk in chunks) {
    out.add(result.slice(start, chunk.length));
    start += chunk.length;
  }
  return ChunkedArray._(List.unmodifiable(out), result.type);
}

// ---------------------------------------------------------- fill_null --

Object _fillNullDirection(String name, List<Object?> args, bool forward) {
  _checkArity(name, args, 1);
  final values = _datum(args[0]);
  final type = switch (values) {
    Array(:final type) ||
    ChunkedArray(:final type) ||
    Scalar(:final type) => type,
    _ => throw StateError('unreachable'),
  };
  if (!_fillsNulls(type)) throw _noKernel(name, [type]);
  final data = switch (values) {
    Array() => values,
    ChunkedArray() => _combine(values),
    _ => _arrayOf([values], type),
  };
  final n = data.length;
  final rows = List<int?>.filled(n, null);
  int? last;
  for (var k = 0; k < n; k++) {
    final i = forward ? k : n - 1 - k;
    if (data._isValid(i)) last = i;
    rows[i] = last;
  }
  final result = data.nullCount == 0 ? data : _takeArray(data, rows);
  // A scalar comes back as a one-row array, as in PyArrow.
  return values is ChunkedArray ? _sliceLike(result, values.chunks) : result;
}

// ------------------------------------------------------- set lookup --

Object _setLookup(
  String name,
  List<Object?> args,
  FunctionOptions? options, {
  required bool binary,
}) {
  final Object valueSet;
  final bool skipNulls;
  if (binary) {
    _checkArity(name, args, 2);
    valueSet = args[1]!;
    skipNulls = false;
  } else {
    _checkArity(name, args, 1);
    if (options is! SetLookupOptions) {
      throw ArrowInvalid(
        "Attempted to initialize KernelState from null FunctionOptions",
      );
    }
    valueSet = options.valueSet;
    skipNulls = options.skipNulls;
  }
  final index = name.startsWith('index_in');
  return _elementwise(name, 1, (operands, length) {
    final input = operands.single;
    final values = input.decoded().array;
    final type = values.type;
    if (type is FloatingType && type.bitWidth == 16 ||
        type is DecimalType && !_isWideDecimal(type) ||
        _isView(type) ||
        _childFields(type).isNotEmpty ||
        type is ExtensionType ||
        type is RunEndEncodedType) {
      throw _noKernel(name, [input.type]);
    }
    var set = switch (_datum(valueSet)) {
      final Array a => a,
      final ChunkedArray c => _combine(c),
      final Scalar s =>
        binary
            ? throw ArrowInvalid('value_set should be an array')
            : _arrayOf([s], s.type),
      _ => throw StateError('unreachable'),
    };
    Never mismatch() => throw ArrowTypeError(
      "Array type doesn't match type of values set: $type vs ${set.type}",
    );
    if (set.type is DictionaryType) {
      final valueType = (set.type as DictionaryType).valueType;
      if (!(_isInteger(valueType) ||
          valueType is FloatingType ||
          valueType is DecimalType)) {
        mismatch();
      }
      set = _dictionaryDecode(set);
    }
    var lookup = values;
    if (set.type != type) {
      if (set.type is NullType && type is! Utf8Type) {
        set = _nullArray(type, set.length);
      } else if (type is NullType && set.type is! Utf8Type) {
        lookup = _nullArray(set.type, values.length);
      } else if (type is NullType ||
          type is Utf8Type &&
              (!_isBytes(set.type) || set.type is FixedSizeBinaryType)) {
        mismatch();
      } else {
        // As Arrow: the set is cast to the input's type, or else the input
        // to the set's, though never to string.
        Array? cast;
        try {
          cast = _castArray(set, type);
        } on ArrowInvalid {
          // Some value does not fit.
        } on ArrowNotImplementedError {
          // No such cast.
        }
        if (cast != null) {
          set = cast;
        } else if (set.type is Utf8Type && !_isBytes(type)) {
          mismatch();
        } else {
          try {
            lookup = _castArray(values, set.type);
          } on ArrowNotImplementedError {
            mismatch();
          }
        }
      }
    }
    final setKey = _hashKeys(set);
    final positions = <Object, int>{};
    for (var i = 0; i < set.length; i++) {
      positions.putIfAbsent(setKey(i), () => i);
    }
    final key = _hashKeys(lookup);
    final n = values.length;
    final found = List<int?>.generate(n, (i) {
      final k = key(i);
      if (identical(k, _nullKey) && skipNulls) return null;
      return positions[k];
    });
    if (!index) {
      return _booleans(n, null, (i) => found[i] != null);
    }
    final validity = Uint8List((n + 7) ~/ 8);
    final codes = Int64List(n);
    var nulls = false;
    for (var i = 0; i < n; i++) {
      final f = found[i];
      if (f == null) {
        nulls = true;
      } else {
        codes[i] = f;
        validity[i >> 3] |= 1 << (i & 7);
      }
    }
    return _fromInt64s(int32(), codes, nulls ? validity : null);
  })([args[0]], null);
}

// -------------------------------------------------------------- cast --

Object _castFunction(List<Object?> args, FunctionOptions? options) {
  _checkArity('cast', args, 1);
  if (options is! CastOptions) {
    throw ArrowInvalid(
      'Cast requires that options be passed with the '
      'to_type populated',
    );
  }
  final target = options.targetType;
  if (target == null) {
    throw ArrowInvalid(
      'Cast requires that options be passed with the '
      'to_type populated',
    );
  }
  Array cast(Array array) {
    final from = array._storage;
    final bool allowed;
    if (target is IntegerType && from is FloatingType) {
      allowed = options.allowFloatTruncate;
    } else if (target is IntegerType || target is FloatingType) {
      allowed = from is DecimalType
          ? options.allowDecimalTruncate
          : options.allowIntOverflow;
    } else if (target is DecimalType) {
      allowed = options.allowDecimalTruncate;
    } else if (target is TimestampType ||
        target is DurationType ||
        target is TimeType ||
        target is DateType) {
      allowed = options.allowTimeTruncate;
    } else {
      allowed = options.allowInvalidUtf8;
    }
    return array.cast(target, safe: !allowed);
  }

  return switch (_datum(args[0])) {
    final Array a => cast(a),
    final ChunkedArray c => ChunkedArray._(
      List.unmodifiable([cast(_combine(c))]),
      target,
    ),
    final Scalar s => cast(_arrayOf([s], s.type))[0],
    _ => throw StateError('unreachable'),
  };
}

final Map<String, _ComputeFunction> _conditionalFunctions = {
  'if_else': _elementwise('if_else', 3, _ifElse),
  'coalesce': (args, _) {
    if (args.isEmpty) {
      throw ArrowInvalid(
        "VarArgs function 'coalesce' needs at least 1 arguments but only 0 "
        'passed',
      );
    }
    return _variadic('coalesce', args, _coalesce);
  },
  'choose': (args, _) {
    if (args.length < 2) {
      throw ArrowInvalid(
        "VarArgs function 'choose' needs at least 2 arguments but only "
        '${args.length} passed',
      );
    }
    return _variadic('choose', args, _choose);
  },
  'case_when': (args, _) {
    if (args.isEmpty) {
      throw ArrowInvalid(
        "VarArgs function 'case_when' needs at least 1 arguments but only 0 "
        'passed',
      );
    }
    return _variadic('case_when', args, _caseWhen);
  },
  'replace_with_mask': _replaceWithMask,
  'fill_null_forward': (args, _) =>
      _fillNullDirection('fill_null_forward', args, true),
  'fill_null_backward': (args, _) =>
      _fillNullDirection('fill_null_backward', args, false),
  'is_in': (args, options) => _setLookup('is_in', args, options, binary: false),
  'index_in': (args, options) =>
      _setLookup('index_in', args, options, binary: false),
  'is_in_meta_binary': (args, options) =>
      _setLookup('is_in_meta_binary', args, options, binary: true),
  'index_in_meta_binary': (args, options) =>
      _setLookup('index_in_meta_binary', args, options, binary: true),
  'cast': _castFunction,
};
