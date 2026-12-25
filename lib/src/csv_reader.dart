part of 'core.dart';

// CSV reading as Arrow C++'s serial reader does it (arrow/csv/reader.cc):
// the input is cut into blocks of `blockSize` bytes, a chunker finds the row
// boundaries, a block parser copies the unescaped values of whole rows into
// one byte buffer, and column converters turn them into arrays. Column types
// are inferred by trying ever looser types until every block converts.

// ------------------------------------------------------------- blocks --

/// The input blocks with a leading UTF-8 byte order mark removed and a line
/// feed dropped after a block ending in a carriage return.
final class _CsvBuffers {
  _CsvBuffers(this._source, this._size);
  final _TextSource _source;
  final int _size;
  bool _first = true, _trailingCr = false, _done = false;

  Uint8List? next() {
    if (_done) return null;
    final block = _source.next(_size);
    if (block == null) return _finish();
    var offset = 0;
    if (_first) {
      _first = false;
      offset = _bomLength(block);
    }
    if (_trailingCr && offset < block.length && block[offset] == 0x0a) {
      offset++;
    }
    _trailingCr = block[block.length - 1] == 0x0d;
    if (offset == block.length) return _finish();
    return Uint8List.sublistView(block, offset);
  }

  Null _finish() {
    _done = true;
    _source.close();
    return null;
  }

  void close() => _source.close();
}

int _bomLength(Uint8List b) {
  const bom = [0xef, 0xbb, 0xbf];
  for (var i = 0; i < 3; i++) {
    if (i == b.length) {
      throw ArrowInvalid('UTF8 string too short (truncated byte order mark?)');
    }
    if (b[i] != bom[i]) return 0;
  }
  return 3;
}

Uint8List _concatBytes(Uint8List a, Uint8List b) {
  if (a.isEmpty) return b;
  if (b.isEmpty) return a;
  return Uint8List(a.length + b.length)
    ..setRange(0, a.length, a)
    ..setRange(a.length, a.length + b.length, b);
}

final _noBytes = Uint8List(0);

/// Finds row boundaries: at line breaks, or by lexing quotes and escapes
/// when values may contain line breaks.
final class _CsvChunker {
  _CsvChunker(this._syntax);
  final _CsvSyntax _syntax;
  int _state = 0;

  static int _newline(Uint8List b, int from) {
    for (var i = from; i < b.length; i++) {
      if (b[i] == 0x0a || b[i] == 0x0d) return i;
    }
    return -1;
  }

  int findFirst(Uint8List partial, Uint8List block) {
    if (!_syntax.newlinesInValues) {
      var i = _newline(block, 0);
      if (i < 0) return -1;
      while (i < block.length && (block[i] == 0x0a || block[i] == 0x0d)) {
        i++;
      }
      return i;
    }
    _state = 0;
    if (partial.isNotEmpty) _readLine(partial, 0);
    return block.isEmpty ? -1 : _readLine(block, 0);
  }

  int findLast(Uint8List block) {
    if (!_syntax.newlinesInValues) {
      for (var i = block.length - 1; i >= 0; i--) {
        if (block[i] == 0x0a || block[i] == 0x0d) return i + 1;
      }
      return -1;
    }
    _state = 0;
    var at = 0;
    while (at < block.length) {
      final end = _readLine(block, at);
      if (end < 0) break;
      at = end;
    }
    return at == 0 ? -1 : at;
  }

  /// The end of the [count]th row of [block] and the rows found.
  (int, int) findNth(Uint8List partial, Uint8List block, int count) {
    var found = 0;
    if (!_syntax.newlinesInValues) {
      var pos = -1;
      var at = _newline(block, 0);
      while (at >= 0) {
        at +=
            block[at] == 0x0d && at + 1 < block.length && block[at + 1] == 0x0a
            ? 2
            : 1;
        pos = at;
        if (++found >= count) break;
        at = _newline(block, at);
      }
      return (pos, found);
    }
    _state = 0;
    if (partial.isNotEmpty) _readLine(partial, 0);
    var at = 0;
    for (; at < block.length && found < count; found++) {
      final end = _readLine(block, at);
      if (end < 0) break;
      at = end;
    }
    return (at == 0 ? -1 : at, found);
  }

  /// Arrow's lexer: the end of the row starting at [p], or -1 with the
  /// state kept for the next block.
  int _readLine(Uint8List b, int p) {
    final s = _syntax;
    final e = b.length;
    var st = _state;
    while (true) {
      if (p == e) {
        _state = st;
        return -1;
      }
      switch (st) {
        case 0:
          if (s.quote >= 0 && b[p] == s.quote) {
            p++;
            st = 3;
          } else {
            st = 1;
          }
        case 1:
          final c = b[p++];
          if (c == s.escape) {
            if (p == e) {
              _state = 2;
              return -1;
            }
            p++;
          } else if (c == 0x0d || c == 0x0a) {
            if (c == 0x0d && p < e && b[p] == 0x0a) p++;
            _state = 0;
            return p;
          } else if (s.quote >= 0 && c == s.delimiter) {
            st = 0;
          }
        case 2:
          p++;
          st = 1;
        case 3:
          final c = b[p++];
          if (c == s.escape) {
            if (p == e) {
              _state = 5;
              return -1;
            }
            p++;
          } else if (c == s.quote) {
            if (p == e) {
              _state = 4;
              return -1;
            }
            if (s.doubleQuote && b[p] == s.quote) {
              p++;
            } else {
              st = 1;
            }
          }
        case 4:
          if (s.doubleQuote && b[p] == s.quote) {
            p++;
            st = 3;
          } else {
            st = 1;
          }
        default:
          p++;
          st = 3;
      }
    }
  }
}

/// The parse options as bytes.
final class _CsvSyntax {
  _CsvSyntax(CsvParseOptions o)
    : delimiter = o.delimiter.codeUnitAt(0),
      quote = o.quoteChar?.codeUnitAt(0) ?? -1,
      escape = o.escapeChar?.codeUnitAt(0) ?? -1,
      doubleQuote = o.doubleQuote,
      newlinesInValues = o.newlinesInValues,
      ignoreEmptyLines = o.ignoreEmptyLines,
      handler = o.invalidRowHandler;
  final int delimiter, quote, escape;
  final bool doubleQuote, newlinesInValues, ignoreEmptyLines;
  final String Function(InvalidRow)? handler;
}

/// A block handed to the parser: the bytes left over from the previous
/// block, the rest of their row, and the block itself.
typedef _CsvBlock = ({
  Uint8List partial,
  Uint8List completion,
  Uint8List buffer,
  bool isFinal,
  void Function(int parsed)? consume,
});

/// Arrow's SerialBlockReader.
final class _CsvBlockReader {
  _CsvBlockReader(this._buffers, this._chunker, this._buffer, this._skip);
  final _CsvBuffers _buffers;
  final _CsvChunker _chunker;
  Uint8List? _buffer;
  Uint8List _partial = _noBytes;
  int _skip;

  static ArrowInvalid _straddling() => ArrowInvalid(
    'straddling object straddles two block boundaries '
    '(try to increase block size?)',
  );

  _CsvBlock? next() {
    if (_buffer == null) return null;
    final next = _buffers.next();
    final isFinal = next == null;
    var buffer = _buffer!;
    if (_skip > 0) {
      final (pos, found) = _chunker.findNth(_partial, buffer, _skip);
      if (pos < 0) throw _straddling();
      var skipped = found;
      if (isFinal && _skip > found && buffer.length != pos) {
        skipped++;
        buffer = _noBytes;
      } else {
        buffer = Uint8List.sublistView(buffer, pos);
      }
      _skip -= skipped;
      if (_skip > 0) {
        _partial = buffer;
        _buffer = next;
        return (
          partial: _noBytes,
          completion: _noBytes,
          buffer: _noBytes,
          isFinal: isFinal,
          consume: null,
        );
      }
      _partial = _noBytes;
    }
    var completion = _noBytes;
    if (_partial.isNotEmpty) {
      final first = _chunker.findFirst(_partial, buffer);
      if (first < 0) {
        if (!isFinal) throw _straddling();
        completion = buffer;
        buffer = _noBytes;
      } else {
        completion = Uint8List.sublistView(buffer, 0, first);
        buffer = Uint8List.sublistView(buffer, first);
      }
    }
    final partial = _partial;
    final before = partial.length + completion.length;
    return (
      partial: partial,
      completion: completion,
      buffer: buffer,
      isFinal: isFinal,
      consume: (parsed) {
        _partial = Uint8List.sublistView(buffer, parsed - before);
        _buffer = next;
      },
    );
  }
}

// ------------------------------------------------------------- parser --

/// Arrow's BlockParser: the unescaped values of whole rows, back to back in
/// [data]; value `i` ends at `ends[i]` and was quoted when `quoted[i]` is 1.
final class _CsvParser {
  _CsvParser(this._s, this.cols, this._firstRow, this._maxRows, int capacity)
    : data = Uint8List(capacity);
  final _CsvSyntax _s;
  final int _firstRow, _maxRows;
  int cols;
  final Uint8List data;
  int size = 0;
  Int32List ends = Int32List(64);
  Uint8List quoted = Uint8List(64);
  int values = 0, rows = 0, skipped = 0;
  bool _q = false;

  int start(int i) => i == 0 ? 0 : ends[i - 1];

  void _finish() {
    if (values == ends.length) {
      ends = Int32List(values * 2)..setRange(0, values, ends);
      quoted = Uint8List(values * 2)..setRange(0, values, quoted);
    }
    ends[values] = size;
    quoted[values++] = _q ? 1 : 0;
  }

  /// Parses whole rows of [b] from [p]; returns the end of the last one.
  int parse(Uint8List b, int p, bool isFinal) {
    final e = b.length;
    while (p < e && rows < _maxRows) {
      final end = _line(b, p, e, isFinal);
      if (end < 0) break;
      p = end;
    }
    return p;
  }

  int _line(Uint8List b, int p, int e, bool isFinal) {
    final s = _s;
    final start = p, values0 = values, size0 = size;
    var n = 0;
    var c = b[p];
    if (c == 0x0d || c == 0x0a) {
      p++;
      if (c == 0x0d && p < e && b[p] == 0x0a) p++;
      if (!s.ignoreEmptyLines) {
        if (cols == -1) cols = 1;
        _q = false;
        for (; n < cols; n++) {
          _finish();
        }
        rows++;
      }
      return p;
    }
    var complete = false;
    fields:
    while (true) {
      if (b[p] == s.delimiter) {
        _q = false;
        _finish();
        n++;
        if (++p == e) break;
        continue;
      }
      var inQuote = false;
      if (s.quote >= 0 && b[p] == s.quote) {
        p++;
        _q = inQuote = true;
      } else {
        _q = false;
      }
      while (p < e) {
        c = b[p++];
        if (c == s.escape) {
          if (p == e) break fields;
          data[size++] = b[p++];
        } else if (inQuote) {
          if (c == s.quote) {
            if (s.doubleQuote && p < e && b[p] == s.quote) {
              p++;
              data[size++] = c;
            } else {
              inQuote = false;
            }
          } else {
            data[size++] = c;
          }
        } else if (c == s.delimiter) {
          _finish();
          n++;
          if (p == e) break fields;
          continue fields;
        } else if (c == 0x0d || c == 0x0a) {
          if (c == 0x0d && p < e && b[p] == 0x0a) p++;
          complete = true;
          break fields;
        } else {
          data[size++] = c;
        }
      }
      break;
    }
    if (!complete && !isFinal) {
      values = values0;
      size = size0;
      return -1;
    }
    _finish();
    n++;
    if (n != cols) {
      if (cols != -1) return _invalid(b, start, p, n, values0, size0);
      cols = n;
    }
    rows++;
    return p;
  }

  int _invalid(Uint8List b, int start, int p, int n, int values0, int size0) {
    var end = p;
    if (end > start && b[end - 1] == 0x0a) end--;
    if (end > start && b[end - 1] == 0x0d) end--;
    final row = InvalidRow(
      cols,
      n,
      _firstRow < 0 ? null : _firstRow + rows + skipped,
      utf8.decode(Uint8List.sublistView(b, start, end), allowMalformed: true),
    );
    final handler = _s.handler;
    if (handler != null) {
      final result = handler(row);
      if (result == 'skip') {
        values = values0;
        size = size0;
        skipped++;
        return p;
      }
    }
    var text = row.text;
    var ellipsis = '';
    if (text.length > 100) {
      text = text.substring(0, 96);
      ellipsis = ' ...';
    }
    throw ArrowInvalid(
      'CSV parse error: ${row.number == null ? '' : 'Row #${row.number}: '}'
      'Expected $cols columns, got $n: $text$ellipsis',
    );
  }
}

// ---------------------------------------------------------- converters --

/// A set of byte strings, matched by length first.
final class _ByteSet {
  _ByteSet(List<String> values) {
    for (final v in values) {
      final bytes = utf8.encode(v);
      while (_byLength.length <= bytes.length) {
        _byLength.add([]);
      }
      _byLength[bytes.length].add(bytes);
    }
  }
  final _byLength = <List<Uint8List>>[];

  bool contains(Uint8List b, int s, int e) {
    final n = e - s;
    if (n >= _byLength.length) return false;
    for (final candidate in _byLength[n]) {
      if (_bytesEqual(b, s, e, candidate)) return true;
    }
    return false;
  }
}

/// The dictionary of an auto-encoded column grew past its limit.
final class _CsvCardinality implements Exception {
  const _CsvCardinality();
}

/// The convert options in the form the converters use.
final class _CsvConvert {
  _CsvConvert(CsvConvertOptions o)
    : nulls = _ByteSet(o.nullValues),
      trues = _ByteSet(o.trueValues),
      falses = _ByteSet(o.falseValues),
      point = o.decimalPoint.codeUnitAt(0),
      checkUtf8 = o.checkUtf8,
      stringsCanBeNull = o.stringsCanBeNull,
      quotedCanBeNull = o.quotedStringsCanBeNull,
      parsers = [
        for (final p in o.timestampParsers)
          p is String
              ? (utf8.encode(p), _strptimeZone(p) != null)
              : (null, false),
      ];
  final _ByteSet nulls, trues, falses;
  final int point;
  final bool checkUtf8, stringsCanBeNull, quotedCanBeNull;

  /// strptime formats (null for ISO-8601) and whether they read a zone.
  final List<(Uint8List?, bool)> parsers;
}

ArrowInvalid _csvBadValue(DataType type, Uint8List b, int s, int e) =>
    ArrowInvalid(
      "CSV conversion error to $type: invalid value "
      "'${utf8.decode(Uint8List.sublistView(b, s, e), allowMalformed: true)}'",
    );

/// Whether [type] is a type the CSV converters produce.
void _csvCheckType(DataType type) {
  bool plain(DataType t) => switch (t) {
    NullType() || BooleanType() || DateType() || TimeType() => true,
    IntegerType(:final bitWidth) => bitWidth <= 64,
    FloatingType(:final bitWidth) => bitWidth >= 32,
    DecimalType(:final bitWidth) => bitWidth == 128,
    DurationType() || TimestampType() || FixedSizeBinaryType() => true,
    Utf8Type(:final offsetWidth) ||
    BinaryType(:final offsetWidth) => offsetWidth != OffsetWidth.view,
    _ => false,
  };
  if (type is DictionaryType) {
    if (type.indexType != int32()) {
      throw ArrowNotImplementedError(
        'CSV conversion to dictionary only supported for int32 indices, '
        'got $type',
      );
    }
    final v = type.valueType;
    final ok = switch (v) {
      IntegerType(:final bitWidth) => bitWidth >= 32 && bitWidth <= 64,
      FloatingType(:final bitWidth) => bitWidth >= 32,
      DecimalType(:final bitWidth) => bitWidth == 128,
      DurationType() || FixedSizeBinaryType() => true,
      Utf8Type(:final offsetWidth) ||
      BinaryType(:final offsetWidth) => offsetWidth != OffsetWidth.view,
      _ => false,
    };
    if (!ok) {
      throw ArrowNotImplementedError(
        'CSV dictionary conversion to $v is not supported',
      );
    }
    return;
  }
  if (!plain(type)) {
    throw ArrowNotImplementedError('CSV conversion to $type is not supported');
  }
}

/// Converts column [col] of [p] to [type] as Arrow's CSV converters do.
/// Dictionary columns throw [_CsvCardinality] past [maxCardinality].
Array _csvConvert(
  _CsvParser p,
  int col,
  DataType type,
  _CsvConvert o, [
  int maxCardinality = 0x7fffffff,
]) {
  final n = p.rows;
  final cols = p.cols;
  final b = p.data;
  final ends = p.ends;
  final quoted = p.quoted;
  if (type is DictionaryType) {
    final values = _csvConvert(p, col, type.valueType, o);
    final encoded = _dictionaryEncode(values, 'mask');
    final indices = _int64s(encoded.indices);
    var distinct = 0;
    for (var i = 0; i < n; i++) {
      if (!values._isValid(i)) continue;
      if (distinct > maxCardinality) throw const _CsvCardinality();
      if (indices[i] >= distinct) distinct = indices[i] + 1;
    }
    return encoded;
  }
  final binaryNulls = type is Utf8Type || type is BinaryType;
  Uint8List? validity;
  bool isNull(int s, int e, int q) {
    if (binaryNulls) {
      return o.stringsCanBeNull &&
          (q == 0 || o.quotedCanBeNull) &&
          o.nulls.contains(b, s, e);
    }
    if (q != 0 && !o.quotedCanBeNull) return false;
    return o.nulls.contains(b, s, e);
  }

  void setNull(int i) {
    validity ??= Uint8List((n + 7) >> 3)..fillRange(0, (n + 7) >> 3, 0xff);
    validity![i >> 3] &= ~(1 << (i & 7));
  }

  Array wrap(Array array) => array;

  switch (type) {
    case NullType():
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        if (!isNull(s, e, quoted[k])) throw _csvBadValue(type, b, s, e);
      }
      return _owned(type, n, const []);
    case BooleanType():
      final bits = Uint8List((n + 7) >> 3);
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        if (isNull(s, e, quoted[k])) {
          setNull(i);
        } else if (o.falses.contains(b, s, e)) {
        } else if (o.trues.contains(b, s, e)) {
          bits[i >> 3] |= 1 << (i & 7);
        } else {
          throw _csvBadValue(type, b, s, e);
        }
      }
      return wrap(_owned(type, n, [validity, bits]));
    case FloatingType():
      final out = Float64List(n);
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s0 = k == 0 ? 0 : ends[k - 1], e0 = ends[k];
        if (isNull(s0, e0, quoted[k])) {
          setNull(i);
          continue;
        }
        final (s, e) = _trimBlanks(b, s0, e0);
        out[i] = _parseDouble(b, s, e, o.point);
        if (!_tvOk) throw _csvBadValue(type, b, s0, e0);
      }
      return _fromFloat64s(type, out, validity);
    case DecimalType():
      final out = Uint8List(n * 16);
      final view = ByteData.sublistView(out);
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s0 = k == 0 ? 0 : ends[k - 1], e0 = ends[k];
        if (isNull(s0, e0, quoted[k])) {
          setNull(i);
          continue;
        }
        var src = b;
        var (s, e) = (s0, e0);
        if (o.point != _cDot) {
          src = Uint8List(e - s);
          for (var j = s; j < e; j++) {
            final c = b[j];
            src[j - s] = c == o.point
                ? _cDot
                : c == _cDot
                ? o.point
                : c;
          }
          (s, e) = (0, src.length);
        }
        (s, e) = _trimBlanks(src, s, e);
        try {
          _writeInteger(view, i * 16, 16, _parseDecimalValue(src, s, e, type));
        } on ArrowInvalid {
          if (o.point != _cDot) throw _csvBadValue(type, b, s0, e0);
          rethrow;
        }
      }
      return _owned(type, n, [validity, out]);
    case Utf8Type() || BinaryType():
      final large =
          (type is Utf8Type
              ? type.offsetWidth
              : (type as BinaryType).offsetWidth) ==
          OffsetWidth.large;
      final check = type is Utf8Type && o.checkUtf8;
      var total = 0;
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        total += ends[k] - (k == 0 ? 0 : ends[k - 1]);
      }
      final out = Uint8List(total);
      final offsets = large ? Int64List(n + 1) : Int32List(n + 1);
      var at = 0;
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        if (isNull(s, e, quoted[k])) {
          setNull(i);
        } else {
          if (check && !_validUtf8(b, s, e)) {
            throw ArrowInvalid(
              'CSV conversion error to $type: invalid UTF8 data',
            );
          }
          out.setRange(at, at + e - s, b, s);
          at += e - s;
        }
        offsets[i + 1] = at;
      }
      return _owned(type, n, [
        validity,
        Uint8List.sublistView(offsets),
        Uint8List.sublistView(out, 0, at),
      ]);
    case FixedSizeBinaryType(:final byteWidth):
      final out = Uint8List(n * byteWidth);
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        if (isNull(s, e, quoted[k])) {
          setNull(i);
        } else if (e - s != byteWidth) {
          throw ArrowInvalid(
            'CSV conversion error to $type: got a ${e - s}-byte long string',
          );
        } else {
          out.setRange(i * byteWidth, (i + 1) * byteWidth, b, s);
        }
      }
      return _owned(type, n, [validity, out]);
    case TimestampType(:final unit):
      final out = Int64List(n);
      final zoned = type.timeZone != null && type.timeZone!.isNotEmpty;
      final parsers = o.parsers;
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        if (isNull(s, e, quoted[k])) {
          setNull(i);
          continue;
        }
        if (parsers.length > 1) {
          var ok = false;
          for (final (format, zone) in parsers) {
            final v = format == null
                ? _parseIso8601(b, s, e, unit)
                : _parseStrptime(b, s, e, format, unit);
            if (_tvOk && (format == null ? _tvZone : zone) == zoned) {
              out[i] = v;
              ok = true;
              break;
            }
          }
          if (!ok) throw _csvBadValue(type, b, s, e);
          continue;
        }
        final format = parsers.isEmpty ? null : parsers.single.$1;
        out[i] = format == null
            ? _parseIso8601(b, s, e, unit)
            : _parseStrptime(b, s, e, format, unit);
        if (!_tvOk) throw _csvBadValue(type, b, s, e);
        final zone = format == null ? _tvZone : parsers.single.$2;
        if (zone != zoned) {
          final text = utf8.decode(
            Uint8List.sublistView(b, s, e),
            allowMalformed: true,
          );
          throw ArrowInvalid(
            zoned
                ? "CSV conversion error to $type: expected a zone offset in "
                      "'$text'. If these timestamps are in local time, parse "
                      'them as timestamps without timezone, then call '
                      'assume_timezone.'
                : "CSV conversion error to $type: expected no zone offset in "
                      "'$text'",
          );
        }
      }
      return _fromInt64s(type, out, validity);
    case IntegerType() || DateType() || TimeType() || DurationType():
      final out = Int64List(n);
      for (var i = 0; i < n; i++) {
        final k = i * cols + col;
        final s0 = k == 0 ? 0 : ends[k - 1], e0 = ends[k];
        if (isNull(s0, e0, quoted[k])) {
          setNull(i);
          continue;
        }
        final (s, e) = _trimBlanks(b, s0, e0);
        out[i] = switch (type) {
          IntegerType(:final bitWidth, :final signed) => _parseInt(
            b,
            s,
            e,
            bitWidth,
            signed,
          ),
          DateType(:final unit) => _parseDateValue(
            b,
            s,
            e,
            unit == DateUnit.millisecond,
          ),
          TimeType(:final unit) => _parseTimeValue(b, s, e, unit),
          _ => _parseInt(b, s, e, 64, true),
        };
        if (!_tvOk) throw _csvBadValue(type, b, s, e);
      }
      return _fromInt64s(type, out, validity);
    default:
      throw ArrowNotImplementedError(
        'CSV conversion to $type is not supported',
      );
  }
}

// ------------------------------------------------------------ inference --

/// Arrow's inferred kinds, from tightest to loosest.
enum _CsvKind {
  nul,
  integer,
  boolean,
  date,
  time,
  timestamp,
  timestampNs,
  timestampTz,
  timestampTzNs,
  real,
  textDict,
  binaryDict,
  text,
  binary;

  DataType get type => switch (this) {
    nul => const NullType(),
    integer => int64(),
    boolean => const BooleanType(),
    date => const DateType(),
    time => const TimeType(TimeUnit.second),
    timestamp => const TimestampType(TimeUnit.second),
    timestampNs => const TimestampType(TimeUnit.nanosecond),
    timestampTz => const TimestampType(TimeUnit.second, timeZone: 'UTC'),
    timestampTzNs => const TimestampType(TimeUnit.nanosecond, timeZone: 'UTC'),
    real => float64(),
    textDict => dictionary(int32(), const Utf8Type()),
    binaryDict => dictionary(int32(), const BinaryType()),
    text => const Utf8Type(),
    binary => const BinaryType(),
  };

  _CsvKind loosen(Object error, bool autoDict) => switch (this) {
    real => autoDict ? textDict : text,
    textDict => error is _CsvCardinality ? text : binaryDict,
    binaryDict || text => binary,
    _ => values[index + 1],
  };
}

/// One output column: a CSV column of a given or inferred type, or a
/// missing column of nulls.
final class _CsvColumn {
  _CsvColumn(this.name, this.index, this.type);
  final String name;

  /// The CSV column, or -1 for a missing column.
  final int index;
  DataType? type;
  _CsvKind kind = _CsvKind.nul;
}

// --------------------------------------------------------------- reader --

/// The shared part of [readCsv] and [openCsv]: options, header, blocks.
final class _CsvReader {
  _CsvReader(
    Object source,
    CsvReadOptions? readOptions,
    CsvParseOptions? parseOptions,
    CsvConvertOptions? convertOptions,
  ) : read = readOptions ?? CsvReadOptions(),
      parse = parseOptions ?? CsvParseOptions(),
      convertOptions = convertOptions ?? CsvConvertOptions(),
      convert = _CsvConvert(convertOptions ?? CsvConvertOptions()) {
    parse.validate();
    read.validate();
    syntax = _CsvSyntax(parse);
    _buffers = _CsvBuffers(
      _openText(source, readOptions == null ? 'utf8' : read.encoding),
      read.blockSize,
    );
    try {
      final first = _buffers.next();
      if (first == null) throw ArrowInvalid('Empty CSV file');
      _header(first);
    } on Object {
      _buffers.close();
      rethrow;
    }
  }

  final CsvReadOptions read;
  final CsvParseOptions parse;
  final CsvConvertOptions convertOptions;
  final _CsvConvert convert;
  late final _CsvSyntax syntax;
  late final _CsvBuffers _buffers;
  late final _CsvBlockReader _blocks;
  late final List<String> names;
  final columns = <_CsvColumn>[];
  late final bool _countRows = !read.useThreads;
  var _rowsSeen = 1;

  void _header(Uint8List buffer) {
    var p = 0;
    if (read.skipRows > 0) {
      var skipped = 0;
      rows:
      for (; skipped < read.skipRows; skipped++) {
        var at = p;
        int c;
        do {
          while (at < buffer.length && buffer[at] >= 0x20) {
            at++;
          }
          if (at == buffer.length) break rows;
          c = buffer[at++];
        } while (c != 0x0d && c != 0x0a);
        if (c == 0x0d && at < buffer.length && buffer[at] == 0x0a) at++;
        p = at;
      }
      if (skipped < read.skipRows) {
        throw ArrowInvalid(
          'Could not skip initial ${read.skipRows} rows from CSV file, either '
          'file is too short or header is larger than block size',
        );
      }
      _rowsSeen += skipped;
    }
    if (read.columnNames.isEmpty) {
      final parser = _CsvParser(syntax, -1, _rowsSeen, 1, buffer.length - p);
      final end = parser.parse(buffer, p, false);
      if (parser.cols == -1) {
        throw ArrowInvalid(
          'CSV parse error: Empty CSV file or block: cannot infer number of '
          'columns',
        );
      }
      if (parser.rows != 1) {
        throw ArrowInvalid(
          'Could not read first row from CSV file, either file is too short '
          'or header is larger than block size',
        );
      }
      if (read.autogenerateColumnNames) {
        names = [for (var i = 0; i < parser.cols; i++) 'f$i'];
      } else {
        names = [
          for (var i = 0; i < parser.cols; i++)
            utf8.decode(
              Uint8List.sublistView(
                parser.data,
                parser.start(i),
                parser.ends[i],
              ),
              allowMalformed: true,
            ),
        ];
        p = end;
        _rowsSeen++;
      }
    } else {
      names = read.columnNames;
    }
    _rowsSeen += read.skipRowsAfterNames;
    _blocks = _CsvBlockReader(
      _buffers,
      _CsvChunker(syntax),
      Uint8List.sublistView(buffer, p),
      read.skipRowsAfterNames,
    );
    _schema();
  }

  void _schema() {
    final o = convertOptions;
    void add(String name, int index) {
      final type = o.columnTypes[name] ?? o.defaultColumnType;
      if (type != null) _csvCheckType(type);
      columns.add(_CsvColumn(name, index, type));
    }

    if (o.includeColumns.isEmpty) {
      for (var i = 0; i < names.length; i++) {
        add(names[i], i);
      }
      return;
    }
    final indices = <String, int>{};
    for (var i = 0; i < names.length; i++) {
      indices.putIfAbsent(names[i], () => i);
    }
    for (final name in o.includeColumns) {
      final index = indices[name];
      if (index != null) {
        add(name, index);
      } else if (o.includeMissingColumns) {
        columns.add(_CsvColumn(name, -1, o.columnTypes[name] ?? nullType()));
      } else {
        throw ArgumentError(
          "Column '$name' in include_columns does not exist in CSV file",
        );
      }
    }
  }

  /// Parses the next block, or returns null at the end.
  _CsvParser? nextBlock() {
    final block = _blocks.next();
    if (block == null) return null;
    final straddle = _concatBytes(block.partial, block.completion);
    final parser = _CsvParser(
      syntax,
      names.length,
      _countRows ? _rowsSeen : -1,
      0x7fffffff,
      straddle.length + block.buffer.length,
    );
    var parsed = 0;
    if (straddle.isNotEmpty) parsed = parser.parse(straddle, 0, block.isFinal);
    if (parsed == straddle.length && block.buffer.isNotEmpty) {
      parsed += parser.parse(block.buffer, 0, block.isFinal);
    }
    if (parsed < straddle.length) {
      throw ArrowInvalid(
        'CSV parser got out of sync with chunker. This can mean the data file '
        'contains cell values spanning multiple lines; please consider '
        "enabling the option 'newlines_in_values'.",
      );
    }
    if (_countRows) _rowsSeen += parser.rows + parser.skipped;
    block.consume?.call(parsed);
    return parser;
  }

  /// Column [c] of [parser] in its given type, as [ArrowInvalid] errors name
  /// the column.
  Array typed(_CsvColumn c, _CsvParser parser, DataType type) {
    if (c.index < 0) return _nullArray(type, parser.rows);
    try {
      return _csvConvert(parser, c.index, type, convert);
    } on ArrowInvalid catch (e) {
      throw ArrowInvalid('In CSV column #${c.index}: ${e.message}');
    }
  }

  /// Infers the kind of [c] from [blocks]: the first kind, from the current
  /// one on, that converts all of them.
  List<Array> infer(_CsvColumn c, List<_CsvParser> blocks) {
    final out = <Array>[];
    while (true) {
      final kind = c.kind;
      final dict = kind == _CsvKind.textDict || kind == _CsvKind.binaryDict;
      try {
        out.clear();
        for (final block in blocks) {
          out.add(
            _csvConvert(
              block,
              c.index,
              kind.type,
              convert,
              dict ? convertOptions.autoDictMaxCardinality : 0x7fffffff,
            ),
          );
        }
        return out;
      } on Object catch (e) {
        if (e is! ArrowInvalid && e is! _CsvCardinality) rethrow;
        if (kind == _CsvKind.binary) {
          throw ArrowInvalid(
            'In CSV column #${c.index}: ${(e as ArrowInvalid).message}',
          );
        }
        c.kind = kind.loosen(e, convertOptions.autoDictEncode);
      }
    }
  }

  void close() => _buffers.close();
}

/// Reads a CSV file into a [Table], as `pyarrow.csv.read_csv`.
///
/// [source] is a path, `File`, `Uint8List` or [Buffer]; paths ending in
/// `.gz`, `.lz4` or `.zst` are decompressed. Each block of
/// [CsvReadOptions.blockSize] bytes becomes one chunk.
Table readCsv(
  Object source, {
  CsvReadOptions? readOptions,
  CsvParseOptions? parseOptions,
  CsvConvertOptions? convertOptions,
}) {
  final reader = _CsvReader(source, readOptions, parseOptions, convertOptions);
  try {
    final blocks = <_CsvParser>[];
    final chunks = [for (final _ in reader.columns) <Array>[]];
    var rows = 0;
    for (
      var parser = reader.nextBlock();
      parser != null;
      parser = reader.nextBlock()
    ) {
      rows += parser.rows;
      blocks.add(parser);
      for (var i = 0; i < reader.columns.length; i++) {
        final c = reader.columns[i];
        if (c.type != null) chunks[i].add(reader.typed(c, parser, c.type!));
      }
    }
    final fields = <Field>[];
    final columns = <ChunkedArray>[];
    for (var i = 0; i < reader.columns.length; i++) {
      final c = reader.columns[i];
      if (c.type == null) chunks[i] = reader.infer(c, blocks);
      final type = c.type ?? c.kind.type;
      fields.add(Field(c.name, type));
      columns.add(ChunkedArray._(List.unmodifiable(chunks[i]), type));
    }
    return Table._(Schema(fields), columns, rows);
  } finally {
    reader.close();
  }
}

/// Opens a CSV file for reading one record batch per block, as
/// `pyarrow.csv.open_csv`. Inferred column types come from the first block
/// with rows; a later value of another type is an error.
CsvStreamingReader openCsv(
  Object source, {
  CsvReadOptions? readOptions,
  CsvParseOptions? parseOptions,
  CsvConvertOptions? convertOptions,
}) => CsvStreamingReader._(
  _CsvReader(source, readOptions, parseOptions, convertOptions),
);

/// Record batches read incrementally from CSV, as PyArrow's
/// `CSVStreamingReader`. Iterating yields the remaining batches once.
final class CsvStreamingReader extends Iterable<RecordBatch> {
  CsvStreamingReader._(this._reader) {
    try {
      while (true) {
        final batch = _decode();
        if (batch == null) break;
        schema = batch.schema;
        if (batch.numRows > 0) {
          _pending = batch;
          break;
        }
      }
    } on Object {
      _reader.close();
      rethrow;
    }
  }

  final _CsvReader _reader;
  RecordBatch? _pending;
  bool _frozen = false;

  /// The schema of the batches.
  late Schema schema;

  RecordBatch? _decode() {
    final parser = _reader.nextBlock();
    if (parser == null) return null;
    final arrays = <Array>[];
    for (final c in _reader.columns) {
      if (c.type != null) {
        arrays.add(_reader.typed(c, parser, c.type!));
      } else if (parser.rows == 0) {
        arrays.add(_nullArray(c.kind.type, 0));
      } else if (!_frozen) {
        arrays.add(_reader.infer(c, [parser]).single);
      } else {
        arrays.add(_reader.typed(c, parser, c.kind.type));
      }
    }
    if (parser.rows > 0) _frozen = true;
    if (_frozen && _pendingSchema != null) {
      return RecordBatch._(_pendingSchema!, arrays, parser.rows);
    }
    final batch = _textBatch(
      [for (final c in _reader.columns) c.name],
      arrays,
      parser.rows,
    );
    if (_frozen) _pendingSchema = batch.schema;
    return batch;
  }

  Schema? _pendingSchema;

  /// The next batch, or null at the end.
  RecordBatch? readNextBatch() {
    final pending = _pending;
    if (pending != null) {
      _pending = null;
      return pending;
    }
    if (!_frozen) return null;
    final batch = _decode();
    if (batch == null) _reader.close();
    return batch;
  }

  /// The remaining batches as a [Table].
  Table readAll() => Table.fromBatches(List.of(this), schema: schema);

  /// Closes the input.
  void close() => _reader.close();

  @override
  Iterator<RecordBatch> get iterator => _CsvBatchIterator(this);
}

final class _CsvBatchIterator implements Iterator<RecordBatch> {
  _CsvBatchIterator(this._reader);
  final CsvStreamingReader _reader;
  RecordBatch? _current;

  @override
  RecordBatch get current => _current!;

  @override
  bool moveNext() => (_current = _reader.readNextBatch()) != null;
}
