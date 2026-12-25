part of 'core.dart';

// CSV writing as Arrow C++ does it (arrow/csv/writer.cc): every column is
// cast to strings, then rows are assembled with the delimiter, quotes and
// the end of line.

/// Writes CSV to a sink, as PyArrow's `csv.CSVWriter`.
///
/// The sink is a path or `File` (created or truncated), a [BytesBuilder],
/// or any `Sink<List<int>>` such as an `IOSink`. The header is written at
/// once when [CsvWriteOptions.includeHeader] is set.
final class CsvWriter {
  CsvWriter(Object sink, this.schema, {CsvWriteOptions? writeOptions})
    : _options = writeOptions ?? CsvWriteOptions() {
    _options.validate();
    if (_options.nullString.contains('"')) {
      throw ArrowInvalid('Null string cannot contain quotes.');
    }
    _quoted = [for (final f in schema.fields) _csvQuoting(f.type)];
    _sink = _csvSink(sink);
    if (_options.includeHeader && schema.length > 0) _header();
  }

  /// The schema of the data written.
  final Schema schema;
  final CsvWriteOptions _options;
  late final List<bool> _quoted;
  late final void Function(Uint8List bytes) _sink;
  late final _delimiter = _options.delimiter.codeUnitAt(0);
  late final _eol = utf8.encode(_options.eol);
  late final _null = utf8.encode(_options.nullString);
  final _out = _Grow();
  bool _closed = false;

  /// Whether values of [type] are quoted by the `needed` style, or throws
  /// for types Arrow does not write.
  bool _csvQuoting(DataType type) => switch (_physicalType(type)) {
    DictionaryType(:final valueType) => _csvQuoting(valueType),
    Utf8Type(:final offsetWidth) ||
    BinaryType(:final offsetWidth) when offsetWidth != OffsetWidth.view => true,
    FixedSizeBinaryType() => true,
    NullType() ||
    BooleanType() ||
    IntegerType() ||
    FloatingType() ||
    DecimalType() ||
    DateType() ||
    TimeType() ||
    TimestampType() ||
    DurationType() ||
    IntervalType() => false,
    _ => throw ArrowInvalid('Unsupported Type:$type'),
  };

  void _header() {
    final none = _options.quotingHeader == 'none';
    for (var i = 0; i < schema.length; i++) {
      final name = utf8.encode(schema.fields[i].name);
      if (none) {
        if (_structural(name, 0, name.length)) {
          throw ArrowInvalid(
            'CSV header may not contain structural characters if quoting '
            'style is "None". See RFC4180. Invalid value: '
            '${schema.fields[i].name}',
          );
        }
        _out.addAll(name, 0, name.length);
      } else {
        _quote(name, 0, name.length);
      }
      if (i < schema.length - 1) _out.add(_delimiter);
    }
    _out.addAll(_eol, 0, _eol.length);
    _flush();
  }

  bool _structural(Uint8List b, int s, int e) {
    for (var i = s; i < e; i++) {
      final c = b[i];
      if (c == 0x0a || c == 0x0d || c == 0x22 || c == _delimiter) return true;
    }
    return false;
  }

  void _quote(Uint8List b, int s, int e) {
    _out.add(0x22);
    var from = s;
    for (var i = s; i < e; i++) {
      if (b[i] == 0x22) {
        _out.addAll(b, from, i + 1);
        from = i;
      }
    }
    _out.addAll(b, from, e);
    _out.add(0x22);
  }

  void _flush() {
    _sink(
      Uint8List.fromList(Uint8List.sublistView(_out.bytes, 0, _out.length)),
    );
    _out.length = 0;
  }

  /// Writes a [RecordBatch] or a [Table].
  void write(Object data) => switch (data) {
    RecordBatch() => writeBatch(data),
    Table() => writeTable(data),
    _ => throw ArrowTypeError(
      "Expected Table or RecordBatch, got '${data.runtimeType}'",
    ),
  };

  /// Writes [batch] in slices of [CsvWriteOptions.batchSize] rows.
  void writeBatch(RecordBatch batch) {
    _check(batch.schema);
    for (var at = 0; at < batch.numRows; at += _options.batchSize) {
      _rows(batch.slice(at, _options.batchSize).columns);
    }
  }

  /// Writes [table] in batches of at most [maxChunkSize] rows.
  void writeTable(Table table, {int? maxChunkSize}) {
    _check(table.schema);
    final size = maxChunkSize != null && maxChunkSize > 0
        ? maxChunkSize
        : _options.batchSize;
    for (final batch in table.toBatches(maxChunkSize: size)) {
      _rows(batch.columns);
    }
  }

  void _check(Schema other) {
    if (_closed) throw ArrowInvalid('Cannot write to a closed CSVWriter');
    if (!other.equals(schema)) {
      throw ArrowInvalid('Table schema does not match writer schema');
    }
  }

  void _rows(List<Array> columns) {
    if (columns.isEmpty || columns.first.length == 0) return;
    final rows = columns.first.length;
    final none = _options.quotingStyle == 'none';
    final all = _options.quotingStyle == 'all_valid';
    final cells = [
      for (var c = 0; c < columns.length; c++)
        _cell(
          columns[c],
          quote: all || _quoted[c] && !none,
          check: none && _quoted[c],
        ),
    ];
    final out = _out;
    for (var i = 0; i < rows; i++) {
      for (var c = 0; c < cells.length; c++) {
        final column = columns[c];
        if (!column._isValid(i)) {
          out.addAll(_null, 0, _null.length);
        } else {
          cells[c](i);
        }
        if (c < cells.length - 1) {
          out.add(_delimiter);
        } else {
          out.addAll(_eol, 0, _eol.length);
        }
      }
    }
    _flush();
  }

  /// Appends the text of valid row `i` of [column], as Arrow's cast to
  /// string gives it; common types are formatted directly.
  void Function(int) _cell(
    Array column, {
    required bool quote,
    required bool check,
  }) {
    final out = _out;
    final type = _physicalType(column.type);
    final at = column.offset;
    void Function(int) quoted(void Function(int) write) => quote
        ? (i) {
            out.add(0x22);
            write(i);
            out.add(0x22);
          }
        : write;
    switch (type) {
      case IntegerType(:final bitWidth, :final signed)
          when bitWidth < 64 || signed:
        final data = column._data;
        final width = bitWidth ~/ 8;
        return quoted(
          (i) => _writeDecimal(out, _intAt(data, at + i, width, signed)),
        );
      case BooleanType():
        final bits = column._physicalBuffers[1]!;
        return quoted((i) {
          final word = _bitAt(bits, at + i) ? _true : _false;
          out.addAll(word, 0, word.length);
        });
      case FloatingType(bitWidth: 64):
        final data = column._data;
        return quoted((i) {
          final v = data.getFloat64((at + i) * 8, Endian.little);
          final a = v.abs();
          final text = a >= 1e-6 && a < 1e10
              ? _trimPointZero(v.toString())
              : _formatFloat(
                  _FloatingValue(
                    64,
                    BigInt.from(data.getUint64((at + i) * 8, Endian.little))
                        .toUnsigned(64),
                  ),
                );
          for (var k = 0; k < text.length; k++) {
            out.add(text.codeUnitAt(k));
          }
        });
      case DateType(unit: DateUnit.day):
        final data = column._data;
        return quoted((i) {
          final days = data.getInt32((at + i) * 4, Endian.little);
          if (!_writeDay(out, days)) _castCell(column, i, false, false);
        });
      case TimestampType(:final unit, :final timeZone)
          when timeZone == null || timeZone.isEmpty:
        final data = column._data;
        final per = _unitFactor[unit]!;
        final digits = per.toString().length - 1;
        return quoted((i) {
          final v = data.getInt64((at + i) * 8, Endian.little);
          final seconds = v >= 0 ? v ~/ per : -((-v - 1) ~/ per) - 1;
          final fraction = v - seconds * per;
          final days = seconds >= 0
              ? seconds ~/ 86400
              : -((-seconds - 1) ~/ 86400) - 1;
          final clock = seconds - days * 86400;
          if (!_writeDay(out, days)) {
            _castCell(column, i, false, false);
            return;
          }
          out.add(0x20);
          _writePadded(out, clock ~/ 3600, 2);
          out.add(_cColon);
          _writePadded(out, clock ~/ 60 % 60, 2);
          out.add(_cColon);
          _writePadded(out, clock % 60, 2);
          if (digits > 0) {
            out.add(_cDot);
            _writePadded(out, fraction, digits);
          }
        });
      case Utf8Type(offsetWidth: OffsetWidth.normal || OffsetWidth.large):
        return (i) => _textCell(column, i, quote, check);
      default:
        return (i) => _castCell(column, i, quote, check);
    }
  }

  late final _strings = Expando<Array>();

  /// Row [i] through Arrow's cast to string, cast once per column.
  void _castCell(Array column, int i, bool quote, bool check) {
    if (_physicalType(column.type) is IntervalType) {
      throw ArrowNotImplementedError(
        'Unsupported cast from ${column.type} to utf8 using function '
        'cast_string',
      );
    }
    final strings = _strings[column] ??= _castArray(
      column,
      switch (_physicalType(column.type)) {
        BinaryType(offsetWidth: OffsetWidth.large) => largeString(),
        _ => string(),
      },
    );
    _textCell(strings, i, quote, check);
  }

  void _textCell(Array strings, int i, bool quote, bool check) {
    final s = strings._offsetAt(strings.offset + i);
    final e = strings._offsetAt(strings.offset + i + 1);
    final data = strings._physicalBuffers[2]!;
    if (check && _structural(data, s, e)) {
      throw ArrowInvalid(
        'CSV values may not contain structural characters if quoting '
        'style is "None". See RFC4180. Invalid value: '
        '${utf8.decode(Uint8List.sublistView(data, s, e))}',
      );
    }
    if (quote) {
      _quote(data, s, e);
    } else {
      _out.addAll(data, s, e);
    }
  }

  /// Finishes writing; a path sink is closed.
  void close() => _closed = true;
}

void Function(Uint8List) _csvSink(Object sink) {
  switch (sink) {
    case String() || File():
      final file = sink is File ? sink : File(sink as String);
      file.writeAsBytesSync(const []);
      return (bytes) => file.writeAsBytesSync(bytes, mode: FileMode.append);
    case BytesBuilder():
      return sink.add;
    case Sink<List<int>>():
      return sink.add;
    default:
      throw ArrowTypeError(
        'Expected a path, File, BytesBuilder or Sink<List<int>>, not '
        '${sink.runtimeType}',
      );
  }
}

/// Writes [data], a [Table] or [RecordBatch], as CSV to [sink], as
/// `pyarrow.csv.write_csv`; see [CsvWriter] for the sinks.
void writeCsv(Object data, Object sink, {CsvWriteOptions? writeOptions}) {
  final schema = switch (data) {
    RecordBatch(:final schema) || Table(:final schema) => schema,
    _ => throw ArrowTypeError(
      "Expected Table or RecordBatch, got '${data.runtimeType}'",
    ),
  };
  (CsvWriter(sink, schema, writeOptions: writeOptions)..write(data)).close();
}

final _true = Uint8List.fromList('true'.codeUnits);
final _false = Uint8List.fromList('false'.codeUnits);

String _trimPointZero(String text) =>
    text.endsWith('.0') ? text.substring(0, text.length - 2) : text;

void _writeDecimal(_Grow out, int v) {
  if (v < 0) {
    out.add(_cMinus);
    if (v == -0x8000000000000000) {
      for (final c in '9223372036854775808'.codeUnits) {
        out.add(c);
      }
      return;
    }
    v = -v;
  }
  if (v < 10) {
    out.add(_c0 + v);
    return;
  }
  var n = 0;
  for (var x = v; x > 0; x ~/= 10) {
    n++;
  }
  _writePadded(out, v, n);
}

/// Appends non-negative [v] as exactly [width] digits.
void _writePadded(_Grow out, int v, int width) {
  if (out.length + width > out.bytes.length) out._grow(out.length + width);
  final b = out.bytes;
  for (var k = out.length + width - 1; k >= out.length; k--) {
    b[k] = _c0 + v % 10;
    v ~/= 10;
  }
  out.length += width;
}

/// Appends `YYYY-MM-DD`, or returns false for years outside 0..9999.
bool _writeDay(_Grow out, int days) {
  final (year, month, day) = _civilFromDays(days);
  if (year < 0 || year > 9999) return false;
  _writePadded(out, year, 4);
  out.add(_cMinus);
  _writePadded(out, month, 2);
  out.add(_cMinus);
  _writePadded(out, day, 2);
  return true;
}
