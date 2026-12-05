part of 'core.dart';

// PyArrow-compatible printing: `str()` of types, fields, schemas, scalars,
// arrays, chunked arrays, record batches and tables, following Arrow C++
// `pretty_print.cc` and the Python `as_py` reprs that PyArrow scalars use.

// ------------------------------------------------------------------ types --

String _typeToString(DataType t) => switch (t) {
  NullType() => 'null',
  BooleanType() => 'bool',
  IntegerType(:final bitWidth, :final signed) =>
    '${signed ? '' : 'u'}int$bitWidth',
  FloatingType(:final bitWidth) => switch (bitWidth) {
    16 => 'halffloat',
    32 => 'float',
    _ => 'double',
  },
  DecimalType(:final precision, :final scale, :final bitWidth) =>
    'decimal$bitWidth($precision, $scale)',
  Utf8Type(:final offsetWidth) => switch (offsetWidth) {
    OffsetWidth.normal => 'string',
    OffsetWidth.large => 'large_string',
    OffsetWidth.view => 'string_view',
  },
  BinaryType(:final offsetWidth) => switch (offsetWidth) {
    OffsetWidth.normal => 'binary',
    OffsetWidth.large => 'large_binary',
    OffsetWidth.view => 'binary_view',
  },
  FixedSizeBinaryType(:final byteWidth) => 'fixed_size_binary[$byteWidth]',
  DateType(:final unit) => unit == DateUnit.day ? 'date32[day]' : 'date64[ms]',
  TimestampType(:final unit, :final timeZone) =>
    'timestamp[${unit.shortName}'
        '${timeZone == null || timeZone.isEmpty ? '' : ', tz=$timeZone'}]',
  TimeType(:final unit) =>
    '${t.bitWidth == 32 ? 'time32' : 'time64'}[${unit.shortName}]',
  DurationType(:final unit) => 'duration[${unit.shortName}]',
  IntervalType(:final unit) => switch (unit) {
    IntervalUnit.yearMonth => 'month_interval',
    IntervalUnit.dayTime => 'day_time_interval',
    IntervalUnit.monthDayNano => 'month_day_nano_interval',
  },
  ListType(:final valueField, :final offsetWidth, :final view) =>
    '${offsetWidth == OffsetWidth.large ? 'large_' : ''}'
        'list${view ? '_view' : ''}<${_fieldString(valueField)}>',
  FixedSizeListType(:final valueField, :final size) =>
    'fixed_size_list<${_fieldString(valueField)}>[$size]',
  StructType(:final fields) => 'struct<${fields.map(_fieldString).join(', ')}>',
  MapType() => _mapTypeString(t),
  DictionaryType(:final indexType, :final valueType, :final ordered) =>
    'dictionary<values=$valueType, indices=$indexType, '
        'ordered=${ordered ? 1 : 0}>',
  UnionType(:final fields, :final mode, :final typeIds) =>
    '${mode.name}_union<'
        '${[for (var i = 0; i < fields.length; i++) '${_fieldString(fields[i])}=${typeIds[i]}'].join(', ')}>',
  RunEndEncodedType() =>
    'run_end_encoded<run_ends: ${t.runEndType}, values: ${t.valueType}>',
  ExtensionType() => t.toString(),
};

String _fieldString(Field f) =>
    '${f.name}: ${f.type}${f.nullable ? '' : ' not null'}';

String _mapTypeString(MapType t) {
  final out = StringBuffer('map<')..write(t.keyType);
  if (t.keyField.name != 'key') out.write(" ('${t.keyField.name}')");
  out
    ..write(', ')
    ..write(t.itemType);
  if (t.valueField.name != 'value') out.write(" ('${t.valueField.name}')");
  if (t.keysSorted) out.write(', keys_sorted');
  if (t.entriesName != 'entries') out.write(" ('${t.entriesName}')");
  out.write('>');
  return out.toString();
}

// ----------------------------------------------------------------- schema --

String _formatSchema(
  Schema schema, {
  bool truncateMetadata = true,
  bool showFieldMetadata = true,
  bool showSchemaMetadata = true,
  int elementSizeLimit = 100,
}) {
  final out = _ByteSink(elementSizeLimit);
  var indent = 0;
  void newline() => out.text('\n');
  void writeIndent() => out.text(' ' * indent);

  void metadata(String title, ByteMetadata? values) {
    if (values == null || values.isEmpty) return;
    newline();
    writeIndent();
    out.write(title);
    for (final MapEntry(:key, :value) in values.entries) {
      newline();
      writeIndent();
      if (!truncateMetadata) {
        out.limited([...key, ...utf8.encode(": '"), ...value, 0x27]);
        continue;
      }
      final keep = math.max(10, 70 - key.length - indent);
      out.limited([
        ...key,
        ...utf8.encode(": '"),
        ...(value.length <= keep ? value : value.sublist(0, keep)),
        0x27,
        if (value.length > keep) ...utf8.encode(' + ${value.length - keep}'),
      ]);
    }
  }

  void field(Field f) {
    out
      ..write(f.name)
      ..write(': ')
      ..write('${f.type}');
    if (!f.nullable) out.write(' not null');
    final children = _childFieldsOf(f.type);
    // Arrow indents grandchildren four columns deeper than children.
    final step = indent == 0 ? 2 : 4;
    for (var i = 0; i < children.length; i++) {
      newline();
      indent += step;
      writeIndent();
      out.write('child $i, ');
      field(children[i]);
      indent -= step;
    }
    if (showFieldMetadata) {
      indent += 2;
      metadata('-- field metadata --', f.metadata);
      indent -= 2;
    }
  }

  for (var i = 0; i < schema.fields.length; i++) {
    if (i > 0) newline();
    field(schema.fields[i]);
  }
  if (showSchemaMetadata) metadata('-- schema metadata --', schema.metadata);
  return out.toString();
}

/// Accumulates UTF-8 output; [limited] truncates one element to the
/// element size limit as Arrow does.
final class _ByteSink {
  _ByteSink(this.limit);
  final int limit;
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  void text(String value) => _bytes.add(utf8.encode(value));

  /// [value] as one Arrow `Write`, truncated to the element size limit.
  void write(String value) => limited(utf8.encode(value));

  void limited(List<int> value) {
    if (value.length <= limit) {
      _bytes.add(value);
      return;
    }
    _bytes.add(value.sublist(0, limit));
    text(' (... ${value.length - limit} chars omitted)');
  }

  @override
  String toString() => _lossyUtf8(_bytes.toBytes());
}

// ----------------------------------------------------------------- arrays --

final class _PrettyOptions {
  const _PrettyOptions({
    this.indent = 0,
    this.indentSize = 2,
    this.window = 10,
    this.containerWindow = 2,
    this.skipNewLines = false,
    this.elementSizeLimit = 100,
  });
  final int indent;
  final int indentSize;
  final int window;
  final int containerWindow;
  final bool skipNewLines;
  final int elementSizeLimit;

  _PrettyOptions withIndent(int indent) => _PrettyOptions(
    indent: indent,
    indentSize: indentSize,
    window: window,
    containerWindow: containerWindow,
    skipNewLines: skipNewLines,
    elementSizeLimit: elementSizeLimit,
  );
}

String _formatArray(Array array, _PrettyOptions options) {
  final out = _ByteSink(options.elementSizeLimit);
  _ArrayPrinter(options, out).print(array);
  return out.toString();
}

final class _ArrayPrinter {
  _ArrayPrinter(this.options, this.out) : indent = options.indent;
  final _PrettyOptions options;
  final _ByteSink out;
  int indent;

  bool get _skip => options.skipNewLines;
  void _newline() {
    if (!_skip) out.text('\n');
  }

  void _indent() => out.text(' ' * indent);
  void _indentAfterNewline() {
    if (!_skip) _indent();
  }

  void _child(Array array, {bool increment = false}) => _ArrayPrinter(
    options.withIndent(increment ? indent + options.indentSize : indent),
    out,
  ).print(array);

  void _open(Array array) {
    if (!_skip) _indent();
    out.text('[');
    if (array.length > 0) {
      _newline();
      indent += options.indentSize;
    }
  }

  void _close(Array array) {
    if (array.length > 0) {
      indent -= options.indentSize;
      if (!_skip) _indent();
    }
    out.text(']');
  }

  void _values(
    Array array,
    void Function(int i) write, {
    bool indentValues = true,
    bool container = false,
  }) {
    final window = container ? options.containerWindow : options.window;
    final n = array.length;
    for (var i = 0; i < n; i++) {
      final last = i == n - 1;
      if (n > 2 * window + 1 && i >= window && i < n - window) {
        _indentAfterNewline();
        out.text('...');
        if (!last && _skip) out.text(',');
        i = n - window - 1;
      } else if (!array._isValid(i)) {
        _indentAfterNewline();
        out.text('null');
        if (!last) out.text(',');
      } else {
        if (indentValues) _indentAfterNewline();
        write(i);
        if (!last) out.text(',');
      }
      _newline();
    }
  }

  void _primitive(Array array, String Function(_Value value) format) {
    _open(array);
    _values(
      array,
      (i) => out.limited(utf8.encode(format(array._rawValue(i)!))),
    );
    _close(array);
  }

  void print(Array array) {
    if (array.type is ExtensionType) return print(array.storage);
    final type = _physicalType(array.type);
    switch (type) {
      case NullType():
        out.text('${array.length} nulls');
      case Utf8Type():
        _open(array);
        _values(array, (i) {
          final bytes = utf8.encode(
            (array._rawValue(i)! as _StringValue).value,
          );
          final keep = options.elementSizeLimit - 2;
          out.text('"');
          if (bytes.length > keep) {
            out
              .._bytes.add(bytes.sublist(0, keep))
              ..text(' (... ${bytes.length - keep} chars omitted)');
          } else {
            out._bytes.add(bytes);
          }
          out.text('"');
        });
        _close(array);
      case ListType() || FixedSizeListType():
        _open(array);
        _values(
          array,
          (i) => _child(_listElement(array, i)),
          indentValues: false,
          container: true,
        );
        _close(array);
      case MapType():
        _open(array);
        final entries = array.children.single;
        _values(array, (i) {
          final (start, size) = _listRange(array, array.offset + i);
          _indentAfterNewline();
          out.text('keys:');
          _newline();
          _child(entries.children[0].slice(entries.offset + start, size));
          _newline();
          _indentAfterNewline();
          out.text('values:');
          _newline();
          _child(entries.children[1].slice(entries.offset + start, size));
        }, indentValues: false);
        _close(array);
      case StructType():
        _validity(array);
        _children([
          for (final child in array.children)
            child.slice(array.offset, array.length),
        ], type.fields);
      case UnionType(:final mode):
        _validity(array);
        _newline();
        _indent();
        out.write('-- type_ids: ');
        _child(
          _bufferArray(array, IntegerType(8), 1, array.offset, array.length),
          increment: true,
        );
        if (mode == UnionMode.dense) {
          _newline();
          _indent();
          out.write('-- value_offsets: ');
          _child(
            _bufferArray(array, IntegerType(32), 2, array.offset, array.length),
            increment: true,
          );
        }
        _children([
          for (final child in array.children)
            mode == UnionMode.sparse
                ? child.slice(array.offset, array.length)
                : child,
        ], type.fields);
      case DictionaryType(:final indexType):
        _newline();
        _indent();
        out.write('-- dictionary:\n');
        _child(array.dictionary!, increment: true);
        _newline();
        _indent();
        out.write('-- indices:\n');
        _child(
          Array._(
            indexType,
            array.length,
            array.offset,
            [array._physicalBuffers[0], array._physicalBuffers[1]],
            const [],
            null,
            array,
          ),
          increment: true,
        );
      case RunEndEncodedType():
        _newline();
        _indent();
        out.write('-- run_ends:\n');
        _child(array.children[0], increment: true);
        _newline();
        _indent();
        out.write('-- values:\n');
        _child(array.children[1], increment: true);
      default:
        _primitive(array, (value) => _formatArrowValue(type, value));
    }
  }

  void _validity(Array array) {
    _indent();
    out.write('-- is_valid:');
    if (array.nullCount > 0) {
      _newline();
      _indent();
      _child(array.isValid(), increment: true);
    } else {
      out.write(' all not null');
    }
  }

  void _children(List<Array> children, List<Field> fields) {
    for (var i = 0; i < children.length; i++) {
      out.text('\n');
      _indent();
      out.write('-- child $i type: ${fields[i].type}\n');
      _child(children[i], increment: true);
    }
  }
}

/// The child values of list-like [array] at logical index [i].
Array _listElement(Array array, int i) {
  final type = _physicalType(array.type);
  final physical = array.offset + i;
  if (type is FixedSizeListType) {
    return array.children[0].slice(physical * type.size, type.size);
  }
  final (start, size) = _listRange(array, physical);
  return array.children[0].slice(start, size);
}

/// A non-null array of [type] over physical buffer [slot] of [array].
Array _bufferArray(Array array, DataType type, int slot, int offset, int n) =>
    Array._(
      type,
      n,
      offset,
      [null, array._physicalBuffers[slot]],
      const [],
      null,
      array,
    );

/// Arrow C++ `FormatValue` text of a primitive [value] of [type].
String _formatArrowValue(DataType type, _Value value) => switch (value) {
  _BooleanValue(:final value) => '$value',
  _IntegerValue(:final value) => '$value',
  _FloatingValue() => _formatFloat(value),
  _DecimalValue(:final unscaled) => _decimalText(
    unscaled,
    (type as DecimalType).scale,
  ),
  _BinaryValue(:final bytes) => [
    for (final byte in bytes)
      byte.toRadixString(16).padLeft(2, '0').toUpperCase(),
  ].join(),
  _IntervalValue(:final value) => switch (value.unit) {
    IntervalUnit.yearMonth => '${value.months}M',
    IntervalUnit.dayTime => '${value.days}d${value.milliseconds}ms',
    IntervalUnit.monthDayNano =>
      '${value.months}M${value.days}d${value.nanoseconds}ns',
  },
  _TemporalValue(value: final counter) => switch (type) {
    DateType(:final unit) => _civilDate(
      unit == DateUnit.day
          ? counter
          : counter ~/ BigInt.from(86400000), // Arrow truncates toward zero.
    ),
    TimestampType(:final unit, :final timeZone) =>
      '${_dateTimeText(counter, unit, ' ')}'
          '${timeZone == null || timeZone.isEmpty ? '' : 'Z'}',
    TimeType(:final unit) => _timeOfDayText(counter, unit, fixed: true),
    _ => '$counter',
  },
  _ => throw StateError('No primitive text for $type'),
};

// --------------------------------------------------------- chunked arrays --

String _formatChunkedArray(ChunkedArray chunked, _PrettyOptions options) {
  final out = _ByteSink(options.elementSizeLimit);
  final indent = ' ' * options.indent;
  final window = options.containerWindow;
  final skip = options.skipNewLines && chunked.type is! StructType;
  final n = chunked.numChunks;
  out
    ..text(indent)
    ..text('[');
  if (!skip) out.text('\n');
  var skipped = false;
  for (var i = 0; i < n; i++) {
    if (i >= window && i < n - window) {
      if (!skipped) {
        out.text(indent);
        out.text('...,');
        if (!skip) out.text('\n');
        skipped = true;
      }
      continue;
    }
    _ArrayPrinter(
      options.withIndent(options.indent + options.indentSize),
      out,
    ).print(chunked.chunks[i]);
    if (i < n - 1) {
      out.text(',');
      if (!skip) out.text('\n');
    }
  }
  if (!options.skipNewLines) out.text('\n');
  out
    ..text(indent)
    ..text(']');
  return out.toString();
}

// ---------------------------------------------------------------- tabular --

String _formatTabular(
  String kind,
  Schema schema,
  String Function(int column) preview, {
  required bool showMetadata,
  required int previewCols,
}) {
  final pieces = [
    'pyarrow.$kind\n${_formatSchema(schema, showFieldMetadata: showMetadata, showSchemaMetadata: showMetadata)}',
  ];
  if (previewCols != 0) {
    pieces.add('----');
    for (var i = 0; i < math.min(schema.length, previewCols); i++) {
      pieces.add('${schema.fields[i].name}: ${preview(i)}');
    }
    if (previewCols < schema.length) pieces.add('...');
  }
  return pieces.join('\n');
}

// ---------------------------------------------------------- number text --

/// [digits] × 10^[exponent] as plain decimal text (no exponent).
String _plainDigits(String digits, int exponent) {
  if (exponent < 0) return '0.${'0' * (-exponent - 1)}$digits';
  if (digits.length <= exponent + 1) {
    return digits + '0' * (exponent + 1 - digits.length);
  }
  return '${digits.substring(0, exponent + 1)}.${digits.substring(exponent + 1)}';
}

/// Python `repr(float)`.
String _pythonFloat(double value) {
  if (value.isNaN) return 'nan';
  if (value.isInfinite) return value > 0 ? 'inf' : '-inf';
  if (value == 0) return value.isNegative ? '-0.0' : '0.0';
  final sign = value < 0 ? '-' : '';
  final (digits, point) = _shortestDigits(value.abs());
  final exponent = point - 1;
  if (exponent >= -4 && exponent < 16) {
    final plain = _plainDigits(digits, exponent);
    return '$sign$plain${plain.contains('.') ? '' : '.0'}';
  }
  final mantissa = digits.length == 1
      ? digits
      : '${digits[0]}.${digits.substring(1)}';
  final power = exponent.abs().toString().padLeft(2, '0');
  return '$sign${mantissa}e${exponent < 0 ? '-' : '+'}$power';
}

// --------------------------------------------------------- temporal text --

BigInt _floorDiv(BigInt a, BigInt b) {
  final q = a ~/ b;
  return (a.remainder(b) != BigInt.zero && a.isNegative != b.isNegative)
      ? q - BigInt.one
      : q;
}

/// Civil (year, month, day) of [days] since 1970-01-01.
(int, int, int) _civil(BigInt days) {
  final z = days + BigInt.from(719468);
  final era = _floorDiv(z, BigInt.from(146097));
  final doe = (z - era * BigInt.from(146097)).toInt();
  final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
  final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
  final mp = (5 * doy + 2) ~/ 153;
  final day = doy - (153 * mp + 2) ~/ 5 + 1;
  final month = mp < 10 ? mp + 3 : mp - 9;
  final year = (era * BigInt.from(400)).toInt() + yoe + (month <= 2 ? 1 : 0);
  return (year, month, day);
}

String _two(int value) => value.toString().padLeft(2, '0');

String _year(int year) => year < 0
    ? '-${(-year).toString().padLeft(4, '0')}'
    : year.toString().padLeft(4, '0');

String _civilDate(BigInt days) {
  final (y, m, d) = _civil(days);
  return '${_year(y)}-${_two(m)}-${_two(d)}';
}

BigInt _unitsPerSecond(TimeUnit unit) => BigInt.from(switch (unit) {
  TimeUnit.second => 1,
  TimeUnit.millisecond => 1000,
  TimeUnit.microsecond => 1000000,
  TimeUnit.nanosecond => 1000000000,
});

int _fractionDigits(TimeUnit unit) => switch (unit) {
  TimeUnit.second => 0,
  TimeUnit.millisecond => 3,
  TimeUnit.microsecond => 6,
  TimeUnit.nanosecond => 9,
};

/// `HH:MM:SS` plus the fraction of [counter] (in [unit]) within its day.
/// [fixed] prints every fraction digit of the unit, as Arrow does;
/// otherwise Python's rule (none when zero, else six, or nine for a
/// sub-microsecond remainder) applies.
String _timeOfDayText(BigInt counter, TimeUnit unit, {required bool fixed}) {
  final perSecond = _unitsPerSecond(unit);
  final perDay = perSecond * BigInt.from(86400);
  final inDay = counter - _floorDiv(counter, perDay) * perDay;
  final seconds = (inDay ~/ perSecond).toInt();
  final fraction = (inDay - BigInt.from(seconds) * perSecond).toInt();
  final clock =
      '${_two(seconds ~/ 3600)}:${_two(seconds ~/ 60 % 60)}:${_two(seconds % 60)}';
  return '$clock${_fractionText(fraction, unit, fixed: fixed)}';
}

String _fractionText(int fraction, TimeUnit unit, {required bool fixed}) {
  final digits = _fractionDigits(unit);
  if (fixed) {
    return digits == 0 ? '' : '.${fraction.toString().padLeft(digits, '0')}';
  }
  if (fraction == 0) return '';
  final nanos = fraction * math.pow(10, 9 - digits).toInt();
  return nanos % 1000 == 0
      ? '.${(nanos ~/ 1000).toString().padLeft(6, '0')}'
      : '.${nanos.toString().padLeft(9, '0')}';
}

/// `YYYY-MM-DD<sep>HH:MM:SS.fff` for [counter] [unit]s since the epoch.
String _dateTimeText(
  BigInt counter,
  TimeUnit unit,
  String separator, {
  bool fixed = true,
}) {
  final perDay = _unitsPerSecond(unit) * BigInt.from(86400);
  return '${_civilDate(_floorDiv(counter, perDay))}$separator'
      '${_timeOfDayText(counter, unit, fixed: fixed)}';
}

// ------------------------------------------------------- Python scalars --

/// A Python object rendered by `str()` and `repr()`.
sealed class _Py {
  const _Py();
  String get repr;
  String get str => repr;
}

final class _PyLeaf extends _Py {
  const _PyLeaf(this.str, this.repr);
  @override
  final String str;
  @override
  final String repr;
}

final class _PyList extends _Py {
  const _PyList(this.items);
  final List<_Py> items;
  @override
  String get repr => '[${items.map((e) => e.repr).join(', ')}]';
}

final class _PyTuple extends _Py {
  const _PyTuple(this.items);
  final List<_Py> items;
  @override
  String get repr => items.length == 1
      ? '(${items.single.repr},)'
      : '(${items.map((e) => e.repr).join(', ')})';
}

final class _PyDict extends _Py {
  const _PyDict(this.entries);
  final List<(_Py, _Py)> entries;
  @override
  String get repr =>
      '{${entries.map((e) => '${e.$1.repr}: ${e.$2.repr}').join(', ')}}';
}

const _pyNone = _PyLeaf('None', 'None');

_Py _pyString(String value) => _PyLeaf(value, _pythonStringRepr(value));

/// PyArrow `str(scalar)`: `str(scalar.as_py())`, with a struct scalar
/// shown as its list of `(name, value)` tuples.
String _formatScalar(Scalar scalar) {
  final type = scalar.type;
  if (scalar.isValid && type is StructType) {
    final raw = scalar._rawValue! as _StructValue;
    return _PyList([
      for (var i = 0; i < type.fields.length; i++)
        _PyTuple([
          _pyString(type.fields[i].name),
          _pyValue(
            scalar._child(
              type.fields[i].type,
              raw.fields[i].value,
              i,
              struct: true,
            ),
          ),
        ]),
    ]).str;
  }
  return _pyValue(scalar).str;
}

/// The Python object PyArrow's `as_py()` returns for [scalar].
_Py _pyValue(Scalar scalar) {
  if (!scalar.isValid) return _pyNone;
  if (scalar is DictionaryScalar) return _pyValue(scalar.value);
  if (scalar is ExtensionScalar) {
    final type = scalar.type as ExtensionType;
    final storage = scalar.value!;
    return switch (type) {
      UuidType() => () {
        final text = type.scalarAsDart(storage)! as String;
        return _PyLeaf(text, "UUID('$text')");
      }(),
      Bool8Type() => _pyBool(type.scalarAsDart(storage)! as bool),
      _ => _pyValue(storage),
    };
  }
  final type = scalar.type;
  final raw = scalar._rawValue!;
  switch (type) {
    case UnionType() || RunEndEncodedType():
      return _pyValue(scalar._selected());
    case MapType():
      return _PyList([
        for (final (key, item) in scalar._mapEntries())
          _PyTuple([_pyValue(key), _pyValue(item)]),
      ]);
    case ListType() || FixedSizeListType():
      final childType = type is ListType
          ? type.valueType
          : (type as FixedSizeListType).valueType;
      final values = (raw as _ListValue).values;
      return _PyList([
        for (var i = 0; i < values.length; i++)
          _pyValue(scalar._child(childType, values[i], i)),
      ]);
    case StructType(:final fields):
      final values = (raw as _StructValue).fields;
      final entries = <String, (_Py, _Py)>{};
      for (var i = 0; i < fields.length; i++) {
        entries[fields[i].name] = (
          _pyString(fields[i].name),
          _pyValue(
            scalar._child(fields[i].type, values[i].value, i, struct: true),
          ),
        );
      }
      return _PyDict(entries.values.toList());
    default:
      return _pyPrimitive(type, raw);
  }
}

_Py _pyBool(bool value) {
  final text = value ? 'True' : 'False';
  return _PyLeaf(text, text);
}

_Py _pyPrimitive(DataType type, _Value raw) {
  switch (raw) {
    case _BooleanValue(:final value):
      return _pyBool(value);
    case _IntegerValue(:final value):
      return _PyLeaf('$value', '$value');
    case _FloatingValue():
      final text = _pythonFloat(_floating(raw));
      return _PyLeaf(text, text);
    case _StringValue(:final value):
      return _pyString(value);
    case _BinaryValue(:final bytes):
      final text = _pythonBytesRepr(bytes);
      return _PyLeaf(text, text);
    case _DecimalValue(:final unscaled):
      final text = _decimalText(unscaled, (type as DecimalType).scale);
      return _PyLeaf(text, "Decimal('$text')");
    case _IntervalValue(:final value):
      final text =
          'MonthDayNano(months=${value.months}, days=${value.days}, '
          'nanoseconds=${value.nanoseconds})';
      return _PyLeaf(text, text);
    case _TemporalValue(value: final counter):
      return _pyTemporal(type, counter);
    default:
      throw StateError('No Python value for $type');
  }
}

_Py _pyTemporal(DataType type, BigInt counter) {
  final unit = switch (type) {
    TimeType(:final unit) || DurationType(:final unit) => unit,
    TimestampType(:final unit) => unit,
    _ => null,
  };
  if (unit == TimeUnit.nanosecond &&
      counter.remainder(BigInt.from(1000)) != BigInt.zero) {
    // Python's datetime types stop at microseconds; PyArrow raises.
    throw ArrowInvalid(
      'Nanosecond resolution temporal type $counter is not safely '
      'convertible to microseconds',
    );
  }
  switch (type) {
    case DateType(:final unit):
      final days = unit == DateUnit.day
          ? counter
          : _floorDiv(counter, BigInt.from(86400000));
      final (y, m, d) = _civil(days);
      return _PyLeaf(_civilDate(days), 'datetime.date($y, $m, $d)');
    case TimeType(:final unit):
      final perSecond = _unitsPerSecond(unit);
      final seconds = (counter ~/ perSecond).toInt();
      final fraction = (counter - BigInt.from(seconds) * perSecond).toInt();
      return _PyLeaf(
        _timeOfDayText(counter, unit, fixed: false),
        _pythonClockRepr('datetime.time(', [], seconds, fraction, unit, ''),
      );
    case DurationType(:final unit):
      return _pyTimedelta(counter, unit);
    case TimestampType(:final unit, :final timeZone):
      return _pyDateTime(counter, unit, timeZone);
    default:
      throw StateError('No Python value for $type');
  }
}

/// `datetime.time(h, m[, s[, us]]...)`-style repr: trailing zero
/// seconds/microseconds are omitted, as Python does.
String _pythonClockRepr(
  String prefix,
  List<int> leading,
  int secondsInDay,
  int fraction,
  TimeUnit unit,
  String suffix,
) {
  final micros =
      fraction * math.pow(10, 9 - _fractionDigits(unit)).toInt() ~/ 1000;
  final parts = [
    ...leading,
    secondsInDay ~/ 3600,
    secondsInDay ~/ 60 % 60,
    if (secondsInDay % 60 != 0 || micros != 0) secondsInDay % 60,
    if (micros != 0) micros,
  ];
  return '$prefix${parts.join(', ')}$suffix)';
}

_Py _pyTimedelta(BigInt counter, TimeUnit unit) {
  final perSecond = _unitsPerSecond(unit);
  final perDay = perSecond * BigInt.from(86400);
  final days = _floorDiv(counter, perDay);
  final rest = counter - days * perDay;
  final seconds = (rest ~/ perSecond).toInt();
  final fraction = (rest - BigInt.from(seconds) * perSecond).toInt();
  final dayText = days == BigInt.zero
      ? ''
      : '$days day${days.abs() == BigInt.one ? '' : 's'}, ';
  final str =
      '$dayText${seconds ~/ 3600}:${_two(seconds ~/ 60 % 60)}:'
      '${_two(seconds % 60)}${_fractionText(fraction, unit, fixed: false)}';
  final nanos = fraction * math.pow(10, 9 - _fractionDigits(unit)).toInt();
  final parts = [
    if (days != BigInt.zero) 'days=$days',
    if (seconds != 0) 'seconds=$seconds',
    if (nanos ~/ 1000 != 0) 'microseconds=${nanos ~/ 1000}',
  ];
  return _PyLeaf(
    str,
    'datetime.timedelta(${parts.isEmpty ? '0' : parts.join(', ')})',
  );
}

_Py _pyDateTime(BigInt counter, TimeUnit unit, String? timeZone) {
  var offset = 0;
  String? tzRepr;
  var zoned = timeZone != null && timeZone.isNotEmpty;
  if (zoned) {
    try {
      offset = _zoneOf(timeZone)!
          .offsetAt(_floorDivide(counter, _unitsPerSecond(unit)));
      final fixedOffset = timeZone.startsWith('+') || timeZone.startsWith('-');
      tzRepr = !fixedOffset
          ? "zoneinfo.ZoneInfo(key='$timeZone')"
          : offset == 0
          ? 'datetime.timezone.utc'
          : 'datetime.timezone(${_pyTimedelta(BigInt.from(offset), TimeUnit.second).repr})';
    } on ArgumentError {
      zoned = false;
    } on UnsupportedError {
      zoned = false;
    }
  }
  final local = counter + BigInt.from(offset) * _unitsPerSecond(unit);
  final text = _dateTimeText(local, unit, ' ', fixed: false);
  final suffix = !zoned
      ? (timeZone == null || timeZone.isEmpty ? '' : 'Z')
      : '${offset < 0 ? '-' : '+'}${_two(offset.abs() ~/ 3600)}:'
            '${_two(offset.abs() ~/ 60 % 60)}';
  final perSecond = _unitsPerSecond(unit);
  final perDay = perSecond * BigInt.from(86400);
  final days = _floorDiv(local, perDay);
  final rest = local - days * perDay;
  final seconds = (rest ~/ perSecond).toInt();
  final fraction = (rest - BigInt.from(seconds) * perSecond).toInt();
  final (y, m, d) = _civil(days);
  return _PyLeaf(
    '$text$suffix',
    _pythonClockRepr(
      'datetime.datetime(',
      [y, m, d],
      seconds,
      fraction,
      unit,
      tzRepr == null ? '' : ', tzinfo=$tzRepr',
    ),
  );
}

/// Python `repr(str)`.
String _pythonStringRepr(String value) {
  final quote = value.contains("'") && !value.contains('"') ? '"' : "'";
  final out = StringBuffer(quote);
  for (final rune in value.runes) {
    if (rune == quote.codeUnitAt(0) || rune == 0x5c) {
      out.write('\\${String.fromCharCode(rune)}');
    } else if (rune == 0x09) {
      out.write(r'\t');
    } else if (rune == 0x0a) {
      out.write(r'\n');
    } else if (rune == 0x0d) {
      out.write(r'\r');
    } else if (!_pythonPrintable(rune)) {
      out.write(
        rune < 0x100
            ? '\\x${rune.toRadixString(16).padLeft(2, '0')}'
            : rune < 0x10000
            ? '\\u${rune.toRadixString(16).padLeft(4, '0')}'
            : '\\U${rune.toRadixString(16).padLeft(8, '0')}',
      );
    } else {
      out.writeCharCode(rune);
    }
  }
  out.write(quote);
  return out.toString();
}

/// Python's `str.isprintable` for the code points likely in data: controls,
/// separators other than space, format characters, surrogates, private use
/// and noncharacters are not printable.
bool _pythonPrintable(int rune) =>
    !(rune < 0x20 ||
        (rune >= 0x7f && rune <= 0xa0) ||
        rune == 0xad ||
        rune == 0x1680 ||
        (rune >= 0x2000 && rune <= 0x200f) ||
        (rune >= 0x2028 && rune <= 0x202f) ||
        (rune >= 0x205f && rune <= 0x206f) ||
        rune == 0x3000 ||
        (rune >= 0xd800 && rune <= 0xf8ff) ||
        rune == 0xfeff ||
        (rune >= 0xfff0 && rune <= 0xfffb) ||
        rune == 0xfffe ||
        rune == 0xffff ||
        rune >= 0xf0000);

/// Python `repr(bytes)`.
String _pythonBytesRepr(Uint8List bytes) {
  final quote = bytes.contains(0x27) && !bytes.contains(0x22) ? 0x22 : 0x27;
  final out = StringBuffer('b')..writeCharCode(quote);
  for (final byte in bytes) {
    if (byte == quote || byte == 0x5c) {
      out
        ..write(r'\')
        ..writeCharCode(byte);
    } else if (byte == 0x09) {
      out.write(r'\t');
    } else if (byte == 0x0a) {
      out.write(r'\n');
    } else if (byte == 0x0d) {
      out.write(r'\r');
    } else if (byte < 0x20 || byte >= 0x7f) {
      out.write('\\x${byte.toRadixString(16).padLeft(2, '0')}');
    } else {
      out.writeCharCode(byte);
    }
  }
  out.writeCharCode(quote);
  return out.toString();
}
