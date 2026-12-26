part of 'core.dart';

// Line-delimited JSON reading as Arrow C++ does it (arrow/json): blocks are
// cut at line breaks (or after whole documents), each block is parsed into
// untyped builders that keep numbers and strings as text, and chunked
// builders convert them, promoting inferred types across blocks
// (null -> inferred, int64 -> double, timestamp[s] -> string).

/// Options for reading JSON, as PyArrow's `json.ReadOptions`.
final class JsonReadOptions {
  JsonReadOptions({this.useThreads = true, this.blockSize = 1 << 20});

  /// Reading is always single-threaded here.
  bool useThreads;

  /// Bytes per block: the size of record batches.
  int blockSize;
}

/// Options for parsing JSON, as PyArrow's `json.ParseOptions`.
/// [unexpectedFieldBehavior] is `infer`, `ignore` or `error` and applies to
/// fields outside [explicitSchema].
final class JsonParseOptions {
  JsonParseOptions({
    this.explicitSchema,
    this.newlinesInValues = false,
    String unexpectedFieldBehavior = 'infer',
  }) : unexpectedFieldBehavior = _behavior(unexpectedFieldBehavior);

  static String _behavior(String value) {
    if (const ['infer', 'ignore', 'error'].contains(value)) return value;
    throw ArgumentError(
      'Unexpected value `$value` for `unexpected_field_behavior`, pass '
      'either `ignore`, `error` or `infer`.',
    );
  }

  Schema? explicitSchema;

  /// Whether a JSON document may span lines.
  bool newlinesInValues;
  String unexpectedFieldBehavior;
}

// ---------------------------------------------------------------- raw --

const _jNull = 0, _jBool = 1, _jNumber = 2, _jString = 3, _jArray = 4;
const _jObject = 5, _jNumberOrString = 6;
const _jKindNames = [
  'null',
  'boolean',
  'number',
  'string',
  'array',
  'object',
  'number_or_string',
];

/// Growable bytes.
final class _Grow {
  Uint8List bytes = Uint8List(64);
  int length = 0;

  void add(int b) {
    if (length == bytes.length) _grow(length + 1);
    bytes[length++] = b;
  }

  void addAll(Uint8List b, int s, int e) {
    if (length + e - s > bytes.length) _grow(length + e - s);
    bytes.setRange(length, length + e - s, b, s);
    length += e - s;
  }

  void _grow(int need) {
    var size = bytes.length * 2;
    while (size < need) {
      size *= 2;
    }
    bytes = Uint8List(size)..setRange(0, length, bytes);
  }
}

/// Growable int32 values.
final class _GrowInts {
  Int32List values = Int32List(16);
  int length = 0;

  void add(int v) {
    if (length == values.length) {
      values = Int32List(length * 2)..setRange(0, length, values);
    }
    values[length++] = v;
  }

  Int32List finish() => Int32List.sublistView(values, 0, length);
}

/// Growable validity: a bitmap, or null while every slot is valid.
final class _GrowBits {
  Uint8List? bits;
  int length = 0;

  void add(bool valid) {
    final i = length++;
    if (bits == null) {
      if (valid) return;
      bits = Uint8List(math.max(8, (length + 7) >> 3 << 1));
      for (var k = 0; k < i; k++) {
        bits![k >> 3] |= 1 << (k & 7);
      }
    }
    if ((i >> 3) >= bits!.length) {
      bits = Uint8List(bits!.length * 2)..setRange(0, bits!.length, bits!);
    }
    if (valid) bits![i >> 3] |= 1 << (i & 7);
  }

  void addNulls(int count) {
    for (var k = 0; k < count; k++) {
      add(false);
    }
  }

  bool valid(int i) => bits == null || _bitAt(bits!, i);

  Uint8List? finish() =>
      bits == null ? null : Uint8List.sublistView(bits!, 0, (length + 7) >> 3);
}

/// An untyped column of one block, as Arrow's raw array builders.
sealed class _JRaw {
  _JRaw(this.kind);
  final int kind;
  bool nullable = true;
  int get length;
  void appendNull();
}

final class _JNullRaw extends _JRaw {
  _JNullRaw(this.count) : super(_jNull);
  int count;
  @override
  int get length => count;
  @override
  void appendNull() => count++;
}

final class _JBoolRaw extends _JRaw {
  _JBoolRaw(int nulls) : super(_jBool) {
    for (var i = 0; i < nulls; i++) {
      appendNull();
    }
  }
  final values = _Grow();
  final valid = _GrowBits();
  @override
  int get length => valid.length;
  void append(bool v) {
    values.add(v ? 1 : 0);
    valid.add(true);
  }

  @override
  void appendNull() {
    values.add(0);
    valid.add(false);
  }
}

/// Numbers or strings as indices into the block's [_JScalars].
final class _JScalarRaw extends _JRaw {
  _JScalarRaw(super.kind, int nulls) {
    for (var i = 0; i < nulls; i++) {
      appendNull();
    }
  }
  final indices = _GrowInts();
  final valid = _GrowBits();
  @override
  int get length => valid.length;
  @override
  void appendNull() {
    indices.add(0);
    valid.add(false);
  }
}

final class _JListRaw extends _JRaw {
  _JListRaw(int nulls, this.child) : super(_jArray) {
    offsets.add(0);
    for (var i = 0; i < nulls; i++) {
      appendNull();
    }
  }
  _JRaw child;
  final offsets = _GrowInts();
  final valid = _GrowBits();
  int _end = 0;
  @override
  int get length => valid.length;
  void append(int size) {
    _end += size;
    offsets.add(_end);
    valid.add(true);
  }

  @override
  void appendNull() {
    offsets.add(_end);
    valid.add(false);
  }
}

final class _JObjectRaw extends _JRaw {
  _JObjectRaw(int nulls) : super(_jObject) {
    valid.addNulls(nulls);
  }
  final names = <String>[];
  final children = <_JRaw>[];
  final _index = <String, int>{};
  final valid = _GrowBits();
  @override
  int get length => valid.length;
  @override
  void appendNull() => valid.add(false);

  int indexOf(String name) => _index[name] ?? -1;

  int add(String name, _JRaw child) => _index.putIfAbsent(name, () {
    names.add(name);
    children.add(child);
    return children.length - 1;
  });
}

/// The scalar text of a block: value `i` is bytes `ends[i-1]..ends[i]`.
final class _JScalars {
  final data = _Grow();
  final ends = _GrowInts();
  int start(int i) => i == 0 ? 0 : ends.values[i - 1];
}

/// A raw builder for values of [type], as `RawBuilderSet::MakeBuilder`.
_JRaw _jMakeRaw(DataType type, int nulls) {
  final t = type is DictionaryType ? type.valueType : type;
  final _JRaw raw = switch (t) {
    NullType() => _JNullRaw(nulls),
    BooleanType() => _JBoolRaw(nulls),
    IntegerType() ||
    FloatingType() ||
    TimeType() ||
    DateType() => _JScalarRaw(_jNumber, nulls),
    Utf8Type() ||
    BinaryType() ||
    TimestampType() => _JScalarRaw(_jString, nulls),
    DecimalType() => _JScalarRaw(_jNumberOrString, nulls),
    ListType(view: false, offsetWidth: OffsetWidth.normal) => _JListRaw(
      nulls,
      _jMakeRaw(t.valueField.type, 0)..nullable = t.valueField.nullable,
    ),
    StructType() => _JObjectRaw(nulls),
    _ => throw ArrowNotImplementedError('JSON parsing of $t'),
  };
  if (raw is _JObjectRaw) {
    for (final f in (t as StructType).fields) {
      raw.add(f.name, _jMakeRaw(f.type, nulls)..nullable = f.nullable);
    }
  }
  return raw;
}

// -------------------------------------------------------------- parser --

ArrowInvalid _jParseError(String message) =>
    ArrowInvalid('JSON parse error: $message');

/// Parses documents into raw builders, as Arrow's JSON BlockParser handler
/// for the given unexpected field behavior.
final class _JsonParser {
  _JsonParser(this._behavior, Schema? schema)
    : root =
          _jMakeRaw(StructType(schema?.fields ?? const []), 0) as _JObjectRaw {
    _builder = root;
  }

  final String _behavior;
  final _JObjectRaw root;
  final scalars = _JScalars();
  int rows = 0;
  late _JRaw _builder;
  final _stack = <_JRaw>[];
  final _fieldStack = <int>[];
  final _absent = <List<bool>>[];
  int _field = -1;
  int _depth = 0, _skipDepth = 0x7fffffff;
  late Uint8List _b;
  int _p = 0;

  bool get _skipping => _depth >= _skipDepth;

  /// Parses every document of [b].
  void parse(Uint8List b) {
    _b = b;
    _p = b.length >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf ? 3 : 0;
    while (true) {
      _ws();
      if (_p == b.length) return;
      if (b[_p] == 0) {
        throw _jParseError('The document is empty.');
      }
      _value();
      rows++;
    }
  }

  void _ws() {
    final b = _b;
    while (_p < b.length) {
      final c = b[_p];
      if (c != 0x20 && c != 0x0a && c != 0x0d && c != 0x09) return;
      _p++;
    }
  }

  ArrowInvalid _syntax(String message) => _jParseError('$message in row $rows');

  int _peek() => _p < _b.length ? _b[_p] : 0;

  void _value() {
    switch (_peek()) {
      case 0x7b:
        _p++;
        _startObject();
        _ws();
        if (_peek() == 0x7d) {
          _p++;
          _endObject();
          return;
        }
        while (true) {
          if (_peek() != 0x22) {
            throw _syntax('Missing a name for object member.');
          }
          _p++;
          final key = _string();
          _key(utf8.decode(key, allowMalformed: true));
          _ws();
          if (_peek() != 0x3a) {
            throw _syntax('Missing a colon after a name of object member.');
          }
          _p++;
          _ws();
          _value();
          _ws();
          final c = _peek();
          _p++;
          if (c == 0x7d) break;
          if (c != 0x2c) {
            throw _syntax('Missing a comma or \'}\' after an object member.');
          }
          _ws();
        }
        _endObject();
      case 0x5b:
        _p++;
        _startArray();
        _ws();
        var size = 0;
        if (_peek() == 0x5d) {
          _p++;
        } else {
          while (true) {
            _value();
            size++;
            _ws();
            final c = _peek();
            _p++;
            if (c == 0x5d) break;
            if (c != 0x2c) {
              throw _syntax('Missing a comma or \']\' after an array element.');
            }
            _ws();
          }
        }
        _endArray(size);
      case 0x22:
        _p++;
        final s = _string();
        _scalar(_jString, s);
      case 0x74:
        _literal('true');
        _bool(true);
      case 0x66:
        _literal('false');
        _bool(false);
      case 0x6e:
        _literal('null');
        _null();
      default:
        _scalar(_jNumber, _number());
    }
  }

  void _literal(String word) {
    for (var i = 0; i < word.length; i++) {
      if (_peek() != word.codeUnitAt(i)) throw _syntax('Invalid value.');
      _p++;
    }
  }

  Uint8List _number() {
    final b = _b, s = _p;
    if (_peek() == _cMinus) _p++;
    final c = _peek();
    if (c == 0x4e) {
      _literal('NaN');
    } else if (c == 0x49) {
      _literal('Inf');
      if (_peek() == 0x69) _literal('inity');
    } else {
      if (c == _c0) {
        _p++;
      } else if (c > _c0 && c <= _c0 + 9) {
        while (_isDigit(_peek())) {
          _p++;
        }
      } else {
        throw _syntax('Invalid value.');
      }
      if (_peek() == _cDot) {
        _p++;
        if (!_isDigit(_peek())) {
          throw _syntax('Missing fraction part in number.');
        }
        while (_isDigit(_peek())) {
          _p++;
        }
      }
      if (_peek() | 0x20 == 0x65) {
        _p++;
        if (_peek() == _cPlus || _peek() == _cMinus) _p++;
        if (!_isDigit(_peek())) throw _syntax('Missing exponent in number.');
        while (_isDigit(_peek())) {
          _p++;
        }
      }
    }
    return Uint8List.sublistView(b, s, _p);
  }

  /// The unescaped bytes of a string whose opening quote was consumed.
  Uint8List _string() {
    final b = _b;
    final start = _p;
    while (_p < b.length) {
      final c = b[_p];
      if (c == 0x22) return Uint8List.sublistView(b, start, _p++);
      if (c == 0x5c) break;
      if (c < 0x20) throw _syntax('Invalid encoding in string.');
      _p++;
    }
    final out = _Grow()..addAll(b, start, _p);
    while (true) {
      if (_p >= b.length) {
        throw _syntax('Missing a closing quotation mark in string.');
      }
      final c = b[_p++];
      if (c == 0x22) return Uint8List.sublistView(out.bytes, 0, out.length);
      if (c < 0x20) throw _syntax('Invalid encoding in string.');
      if (c != 0x5c) {
        out.add(c);
        continue;
      }
      final e = _peek();
      _p++;
      switch (e) {
        case 0x22 || 0x5c || 0x2f:
          out.add(e);
        case 0x62:
          out.add(8);
        case 0x66:
          out.add(12);
        case 0x6e:
          out.add(10);
        case 0x72:
          out.add(13);
        case 0x74:
          out.add(9);
        case 0x75:
          var code = _hex4();
          if (code >= 0xd800 && code <= 0xdbff) {
            if (_peek() != 0x5c) {
              throw _syntax('The surrogate pair in string is invalid.');
            }
            _p++;
            if (_peek() != 0x75) {
              throw _syntax('The surrogate pair in string is invalid.');
            }
            _p++;
            final low = _hex4();
            if (low < 0xdc00 || low > 0xdfff) {
              throw _syntax('The surrogate pair in string is invalid.');
            }
            code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
          }
          for (final byte in utf8.encode(String.fromCharCode(code))) {
            out.add(byte);
          }
        default:
          throw _syntax('Invalid escape character in string.');
      }
    }
  }

  int _hex4() {
    var v = 0;
    for (var i = 0; i < 4; i++) {
      final c = _peek() | 0x20;
      final d = _isDigit(c)
          ? c - _c0
          : c >= 0x61 && c <= 0x66
          ? c - 0x61 + 10
          : -1;
      if (d < 0) {
        throw _syntax('Incorrect hex digit after \\u escape in string.');
      }
      v = v << 4 | d;
      _p++;
    }
    return v;
  }

  // --------------------------------------------------------- handler --

  String _path() {
    final parts = <String>[];
    for (var i = 0; i < _stack.length; i++) {
      final b = _stack[i];
      if (b is _JObjectRaw) {
        final index = i + 1 < _fieldStack.length ? _fieldStack[i + 1] : _field;
        parts.add(index < 0 ? '' : b.names[index]);
      } else {
        parts.add('[]');
      }
    }
    return parts.map((p) => '/$p').join();
  }

  ArrowInvalid _changed(int to) => _jParseError(
    'Column(${_path()}) changed from ${_jKindNames[_builder.kind]} to '
    '${_jKindNames[to]} in row $rows',
  );

  /// Replaces a null builder by one of [kind] in its parent (infer only).
  void _promote(int kind) {
    if (_behavior != 'infer' || _builder is! _JNullRaw) return;
    final nulls = _builder.length;
    final _JRaw next = switch (kind) {
      _jBool => _JBoolRaw(nulls),
      _jArray => _JListRaw(nulls, _JNullRaw(0)),
      _jObject => _JObjectRaw(nulls),
      _ => _JScalarRaw(kind, nulls),
    };
    final parent = _stack.last;
    if (parent is _JListRaw) {
      parent.child = next;
    } else {
      (parent as _JObjectRaw).children[_field] = next;
    }
    _builder = next;
  }

  void _appendNull(_JRaw builder) {
    if (!builder.nullable) {
      throw _jParseError('a required field was null');
    }
    builder.appendNull();
    if (builder is _JObjectRaw) {
      for (final child in builder.children) {
        _appendNull(child);
      }
    }
  }

  void _null() {
    if (_skipping) return;
    _appendNull(_builder);
  }

  void _bool(bool value) {
    if (_skipping) return;
    _promote(_jBool);
    final builder = _builder;
    if (builder is! _JBoolRaw) throw _changed(_jBool);
    builder.append(value);
  }

  void _scalar(int kind, Uint8List text) {
    if (_skipping) return;
    _promote(kind);
    final builder = _builder;
    if (builder is! _JScalarRaw ||
        builder.kind != kind && builder.kind != _jNumberOrString) {
      throw _changed(kind);
    }
    builder.indices.add(scalars.ends.length);
    builder.valid.add(true);
    scalars.data.addAll(text, 0, text.length);
    scalars.ends.add(scalars.data.length);
  }

  void _startObject() {
    _depth++;
    if (_skipping) return;
    _promote(_jObject);
    final builder = _builder;
    if (builder is! _JObjectRaw) throw _changed(_jObject);
    _absent.add(List.filled(builder.children.length, true));
    _nested();
    builder.valid.add(true);
  }

  void _key(String name) {
    if (_skipDepth == _depth) _skipDepth = 0x7fffffff;
    if (_skipping) return;
    final parent = _stack.last as _JObjectRaw;
    _field = parent.indexOf(name);
    if (_field >= 0) {
      final absent = _absent.last;
      if (_field >= absent.length || !absent[_field]) {
        throw _jParseError(
          'Column(${_path()}) was specified twice in row $rows',
        );
      }
      absent[_field] = false;
      _builder = parent.children[_field];
      return;
    }
    switch (_behavior) {
      case 'error':
        throw _jParseError('unexpected field');
      case 'ignore':
        _skipDepth = _depth;
      default:
        _builder = _JNullRaw(parent.length - 1);
        _field = parent.add(name, _builder);
    }
  }

  void _endObject() {
    if (_skipDepth == _depth) _skipDepth = 0x7fffffff;
    _depth--;
    if (_skipping) return;
    final parent = _stack.last as _JObjectRaw;
    final absent = _absent.removeLast();
    for (var i = 0; i < absent.length; i++) {
      if (!absent[i]) continue;
      if (!parent.children[i].nullable) {
        throw _jParseError('a required field was absent');
      }
      _appendNull(parent.children[i]);
    }
    _unnest();
  }

  void _startArray() {
    if (_skipping) return;
    _promote(_jArray);
    final builder = _builder;
    if (builder is! _JListRaw) throw _changed(_jArray);
    _nested();
    _builder = builder.child;
  }

  void _endArray(int size) {
    if (_skipping) return;
    _unnest();
    (_builder as _JListRaw).append(size);
  }

  void _nested() {
    _fieldStack.add(_field);
    _field = -1;
    _stack.add(_builder);
  }

  void _unnest() {
    _field = _fieldStack.removeLast();
    _builder = _stack.removeLast();
  }
}

/// The end of the first whole JSON document at [p] of [b], with following
/// whitespace, or -1 when it is cut off or invalid.
int _jDocumentEnd(Uint8List b, int p) {
  final parser = _JsonParser('infer', null);
  parser._b = b;
  parser._p = p;
  parser._ws();
  if (parser._p == b.length) return -1;
  try {
    parser._value();
  } on ArrowInvalid {
    return -1;
  }
  parser._ws();
  return parser._p;
}

// ---------------------------------------------------------- converters --

ArrowInvalid _jConvertError(DataType type, String detail) =>
    ArrowInvalid('Failed to convert JSON to $type$detail');

/// Converts a non-nested raw column to [type], as Arrow's JSON converters.
Array _jConvert(DataType type, _JRaw raw, _JScalars scalars) {
  final n = raw.length;
  if (type is NullType) {
    if (raw is! _JNullRaw) {
      throw _jConvertError(type, ' from ${_jKindNames[raw.kind]}');
    }
    return _owned(type, n, const []);
  }
  if (raw is _JNullRaw) return _nullArray(type, n);
  if (type is BooleanType) {
    if (raw is! _JBoolRaw) {
      throw _jConvertError(type, ' from ${_jKindNames[raw.kind]}');
    }
    final bits = Uint8List((n + 7) >> 3);
    for (var i = 0; i < n; i++) {
      if (raw.values.bytes[i] != 0) bits[i >> 3] |= 1 << (i & 7);
    }
    return _owned(type, n, [raw.valid.finish(), bits]);
  }
  if (raw is! _JScalarRaw) {
    throw _jConvertError(type, ' from ${_jKindNames[raw.kind]}');
  }
  final b = scalars.data.bytes;
  final ends = scalars.ends.values;
  final indices = raw.indices.values;
  final validity = raw.valid.finish();
  ArrowInvalid bad(int s, int e) => _jConvertError(
    type,
    ", couldn't parse:${utf8.decode(Uint8List.sublistView(b, s, e), allowMalformed: true)}",
  );
  switch (type) {
    case Utf8Type(:final offsetWidth) || BinaryType(:final offsetWidth):
      final large = offsetWidth == OffsetWidth.large;
      final offsets = large ? Int64List(n + 1) : Int32List(n + 1);
      final out = _Grow();
      for (var i = 0; i < n; i++) {
        if (raw.valid.valid(i)) {
          final k = indices[i];
          out.addAll(b, k == 0 ? 0 : ends[k - 1], ends[k]);
        }
        offsets[i + 1] = out.length;
      }
      final plain = _owned(
        offsetWidth == OffsetWidth.view
            ? (type is Utf8Type ? const Utf8Type() : const BinaryType())
            : type,
        n,
        [
          validity,
          Uint8List.sublistView(offsets),
          Uint8List.sublistView(out.bytes, 0, out.length),
        ],
      );
      return offsetWidth == OffsetWidth.view ? _castArray(plain, type) : plain;
    case DecimalType():
      final width = type.bitWidth ~/ 8;
      final out = Uint8List(n * width);
      final view = ByteData.sublistView(out);
      for (var i = 0; i < n; i++) {
        if (!raw.valid.valid(i)) continue;
        final k = indices[i];
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        try {
          _writeInteger(
            view,
            i * width,
            width,
            _parseDecimalValue(b, s, e, type),
          );
        } on ArrowInvalid catch (error) {
          throw _jConvertError(type, ': ${error.message}');
        }
      }
      return _owned(type, n, [validity, out]);
    case FloatingType(:final bitWidth) when bitWidth >= 32:
      final out = Float64List(n);
      for (var i = 0; i < n; i++) {
        if (!raw.valid.valid(i)) continue;
        final k = indices[i];
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        out[i] = _parseDouble(b, s, e);
        if (!_tvOk) throw bad(s, e);
      }
      return _fromFloat64s(type, out, validity);
    case IntegerType(:final bitWidth) when bitWidth <= 64:
    case TimestampType() || DateType() || TimeType():
      final out = Int64List(n);
      for (var i = 0; i < n; i++) {
        if (!raw.valid.valid(i)) continue;
        final k = indices[i];
        final s = k == 0 ? 0 : ends[k - 1], e = ends[k];
        out[i] = switch (type) {
          IntegerType(:final bitWidth, :final signed) => _parseInt(
            b,
            s,
            e,
            bitWidth,
            signed,
          ),
          TimestampType(:final unit) => _parseIso8601(b, s, e, unit),
          _ => _parseInt(b, s, e, _byteWidth(type) * 8, true),
        };
        if (!_tvOk) throw bad(s, e);
      }
      return _fromInt64s(type, out, validity);
    default:
      throw ArrowNotImplementedError(
        'JSON conversion to $type is not supported',
      );
  }
}

/// Throws unless Arrow's JSON converters produce [type].
void _jCheckConvertible(DataType type) {
  final ok = switch (type) {
    NullType() || BooleanType() || TimestampType() || TimeType() => true,
    DateType() || Utf8Type() || BinaryType() || DecimalType() => true,
    IntegerType(:final bitWidth) => bitWidth <= 64,
    FloatingType(:final bitWidth) => bitWidth >= 32,
    _ => false,
  };
  if (!ok) {
    throw ArrowNotImplementedError('JSON conversion to $type is not supported');
  }
}

/// The type Arrow infers for a new field from its raw values.
DataType _jInfer(_JRaw raw) => switch (raw) {
  _JNullRaw() => const NullType(),
  _JBoolRaw() => const BooleanType(),
  _JScalarRaw(kind: _jNumber) => int64(),
  _JScalarRaw() => const TimestampType(TimeUnit.second),
  _JListRaw(:final child) => ListType(
    Field('item', _jInfer(child), nullable: child.nullable),
  ),
  _JObjectRaw(:final names, :final children) => StructType([
    for (var i = 0; i < names.length; i++)
      Field(names[i], _jInfer(children[i]), nullable: children[i].nullable),
  ]),
};

// -------------------------------------------------------- chunked build --

/// Converts the raw columns of successive blocks into chunks of one type.
sealed class _JChunked {
  void insert(int block, _JRaw field, _JRaw raw, _JScalars scalars);
  (List<Array>, DataType) finish();
}

_JChunked _jChunked(DataType type, bool promotion, bool allowPromotion) {
  if (type is StructType) {
    return _JStructChunked(promotion, [
      for (final f in type.fields)
        (f.name, _jChunked(f.type, promotion, allowPromotion)),
    ]);
  }
  if (type is ListType &&
      !type.view &&
      type.offsetWidth == OffsetWidth.normal) {
    return _JListChunked(
      _jChunked(type.valueField.type, promotion, allowPromotion),
      type.valueField,
    );
  }
  _jCheckConvertible(type);
  return _JScalarChunked(type, promotion && allowPromotion);
}

final class _JScalarChunked extends _JChunked {
  _JScalarChunked(this.type, this.promotion);
  DataType type;
  final bool promotion;
  final _raws = <(_JRaw, _JRaw, _JScalars)?>[];
  final _chunks = <Array?>[];

  @override
  void insert(int block, _JRaw field, _JRaw raw, _JScalars scalars) {
    while (_raws.length <= block) {
      _raws.add(null);
      _chunks.add(null);
    }
    _raws[block] = (field, raw, scalars);
    _convert(block);
  }

  void _convert(int block) {
    final (field, raw, scalars) = _raws[block]!;
    try {
      _chunks[block] = _jConvert(type, raw, scalars);
    } on ArrowInvalid {
      if (!promotion) rethrow;
      final promoted = switch (type) {
        NullType() => _jInfer(field),
        TimestampType() => const Utf8Type(),
        IntegerType() => float64(),
        _ => null,
      };
      if (promoted == null) rethrow;
      _jCheckConvertible(promoted);
      type = promoted;
      for (var i = 0; i < _chunks.length; i++) {
        if (i != block && _chunks[i] != null) {
          _chunks[i] = null;
          _convert(i);
        }
      }
      _convert(block);
    }
  }

  @override
  (List<Array>, DataType) finish() => ([for (final c in _chunks) c!], type);
}

final class _JListChunked extends _JChunked {
  _JListChunked(this._values, this._valueField);
  final _JChunked _values;
  final Field _valueField;
  final _offsets = <Uint8List>[];
  final _validity = <Uint8List?>[];
  final _lengths = <int>[];

  @override
  void insert(int block, _JRaw field, _JRaw raw, _JScalars scalars) {
    while (_lengths.length <= block) {
      _offsets.add(_noBytes);
      _validity.add(null);
      _lengths.add(0);
    }
    _lengths[block] = raw.length;
    if (raw is _JListRaw) {
      _offsets[block] = Uint8List.sublistView(raw.offsets.finish());
      _validity[block] = raw.valid.finish();
      _values.insert(block, raw.child, raw.child, scalars);
      return;
    }
    if (raw is! _JNullRaw) {
      throw _jConvertError(
        ListType(_valueField),
        ' from ${_jKindNames[raw.kind]}',
      );
    }
    _offsets[block] = Uint8List(4 * (raw.length + 1));
    _validity[block] = Uint8List((raw.length + 7) >> 3);
    final empty = _JNullRaw(0);
    _values.insert(block, empty, empty, scalars);
  }

  @override
  (List<Array>, DataType) finish() {
    final (values, valueType) = _values.finish();
    final type = ListType(
      Field(_valueField.name, valueType, nullable: _valueField.nullable),
    );
    return (
      [
        for (var i = 0; i < _lengths.length; i++)
          _owned(type, _lengths[i], [_validity[i], _offsets[i]], [values[i]]),
      ],
      type,
    );
  }
}

final class _JStructChunked extends _JChunked {
  _JStructChunked(this._promotion, List<(String, _JChunked)> children) {
    for (final (name, child) in children) {
      _index[name] = _children.length;
      _names.add(name);
      _children.add(child);
    }
  }

  final bool _promotion;
  final _names = <String>[];
  final _children = <_JChunked>[];
  final _index = <String, int>{};
  final _validity = <Uint8List?>[];
  final _lengths = <int>[];
  final _present = <List<bool>>[];

  @override
  void insert(int block, _JRaw field, _JRaw raw, _JScalars scalars) {
    while (_lengths.length <= block) {
      _validity.add(null);
      _lengths.add(0);
      _present.add([]);
    }
    _lengths[block] = raw.length;
    if (raw is _JNullRaw) {
      _validity[block] = Uint8List((raw.length + 7) >> 3);
      return;
    }
    if (raw is! _JObjectRaw) {
      throw _jConvertError(
        StructType(const []),
        ' from ${_jKindNames[raw.kind]}',
      );
    }
    _validity[block] = raw.valid.finish();
    if (!_promotion) {
      for (var i = 0; i < raw.children.length; i++) {
        _children[i].insert(block, raw.children[i], raw.children[i], scalars);
      }
      return;
    }
    for (var i = 0; i < raw.names.length; i++) {
      final name = raw.names[i];
      var index = _index[name];
      if (index == null) {
        index = _children.length;
        _index[name] = index;
        _names.add(name);
        _children.add(_jChunked(_jInfer(raw.children[i]), true, true));
      }
      _children[index].insert(block, raw.children[i], raw.children[i], scalars);
      final present = _present[block];
      while (present.length < _children.length) {
        present.add(false);
      }
      present[index] = true;
    }
  }

  @override
  (List<Array>, DataType) finish() {
    if (_promotion) {
      for (var c = 0; c < _children.length; c++) {
        for (var i = 0; i < _lengths.length; i++) {
          final present = _present[i];
          if (c < present.length && present[c]) continue;
          final nulls = _JNullRaw(_lengths[i]);
          _children[c].insert(i, nulls, nulls, _JScalars());
        }
      }
    }
    final results = [for (final child in _children) child.finish()];
    final type = StructType([
      for (var c = 0; c < _children.length; c++)
        Field(_names[c], results[c].$2),
    ]);
    return (
      [
        for (var i = 0; i < _lengths.length; i++)
          _owned(
            type,
            _lengths[i],
            [_validity[i]],
            [for (final r in results) r.$1[i]],
          ),
      ],
      type,
    );
  }
}

// ------------------------------------------------------------- reading --

/// Line-delimited JSON blocks: the rest of a document cut by the previous
/// block, its completion, and the whole documents of this block.
final class _JsonBlocks {
  _JsonBlocks(this._source, this._size, this._newlinesInValues) {
    _buffer = _source.next(_size);
  }
  final _TextSource _source;
  final int _size;
  final bool _newlinesInValues;
  Uint8List? _buffer;
  Uint8List _partial = _noBytes;

  int _findFirst(Uint8List partial, Uint8List block) {
    if (!_newlinesInValues) {
      var i = _CsvChunker._newline(block, 0);
      if (i < 0) return -1;
      while (i < block.length && (block[i] == 0x0a || block[i] == 0x0d)) {
        i++;
      }
      return i;
    }
    final joined = _concatBytes(partial, block);
    final end = _jDocumentEnd(joined, 0);
    if (end <= 0) return -1;
    if (end <= partial.length) {
      throw _jParseError('invalid data at end of document');
    }
    return end - partial.length;
  }

  int _findLast(Uint8List block) {
    if (!_newlinesInValues) {
      for (var i = block.length - 1; i >= 0; i--) {
        if (block[i] == 0x0a || block[i] == 0x0d) return i + 1;
      }
      return -1;
    }
    var at = 0;
    while (true) {
      final end = _jDocumentEnd(block, at);
      if (end < 0) break;
      at = end;
    }
    return at == 0 ? -1 : at;
  }

  /// The bytes to parse for the next block, or null at the end.
  List<Uint8List>? next() {
    final buffer = _buffer;
    if (buffer == null) return null;
    final following = _source.next(_size);
    var completion = _noBytes;
    var rest = buffer;
    if (_partial.isNotEmpty) {
      final first = _findFirst(_partial, buffer);
      if (first < 0) {
        if (following != null) throw _CsvBlockReader._straddling();
        completion = buffer;
        rest = _noBytes;
      } else {
        completion = Uint8List.sublistView(buffer, 0, first);
        rest = Uint8List.sublistView(buffer, first);
      }
    }
    var whole = rest;
    var nextPartial = _noBytes;
    if (following != null) {
      final last = _findLast(rest);
      if (last < 0) {
        whole = _noBytes;
        nextPartial = rest;
      } else {
        whole = Uint8List.sublistView(rest, 0, last);
        nextPartial = Uint8List.sublistView(rest, last);
      }
    }
    final straddle = _concatBytes(_partial, completion);
    _partial = nextPartial;
    _buffer = following;
    return [if (straddle.isNotEmpty) straddle, if (whole.isNotEmpty) whole];
  }

  void close() => _source.close();
}

/// Parses one block's bytes into a struct of raw columns.
_JsonParser _jParseBlock(List<Uint8List> parts, String behavior, Schema? s) {
  final parser = _JsonParser(behavior, s);
  for (final part in parts) {
    parser.parse(part);
  }
  return parser;
}

/// Reads line-delimited JSON into a [Table], as `pyarrow.json.read_json`.
///
/// [source] is a path, `File`, `Uint8List` or [Buffer]; paths ending in
/// `.gz`, `.lz4` or `.zst` are decompressed. Each block of
/// [JsonReadOptions.blockSize] bytes becomes one chunk.
Table readJson(
  Object source, {
  JsonReadOptions? readOptions,
  JsonParseOptions? parseOptions,
}) {
  final read = readOptions ?? JsonReadOptions();
  final parse = parseOptions ?? JsonParseOptions();
  final schema = parse.explicitSchema;
  final behavior = schema == null ? 'infer' : parse.unexpectedFieldBehavior;
  final blocks = _JsonBlocks(
    _openText(source),
    read.blockSize,
    parse.newlinesInValues,
  );
  try {
    _JChunked? builder;
    var block = 0;
    var rows = 0;
    for (var parts = blocks.next(); parts != null; parts = blocks.next()) {
      builder ??= _jChunked(
        StructType(schema?.fields ?? const []),
        behavior == 'infer',
        false,
      );
      final parser = _jParseBlock(parts, behavior, schema);
      rows += parser.rows;
      builder.insert(block++, parser.root, parser.root, parser.scalars);
    }
    if (builder == null) throw ArrowInvalid('Empty JSON file');
    final (chunks, type) = builder.finish();
    final fields = (type as StructType).fields;
    return Table._(Schema(fields), [
      for (var i = 0; i < fields.length; i++)
        ChunkedArray._(
          List.unmodifiable([for (final chunk in chunks) chunk.children[i]]),
          fields[i].type,
        ),
    ], rows);
  } finally {
    blocks.close();
  }
}

/// Opens line-delimited JSON for reading one record batch per block, as
/// `pyarrow.json.open_json`. The schema comes from the first block with
/// rows; later blocks must match it.
JsonStreamingReader openJson(
  Object source, {
  JsonReadOptions? readOptions,
  JsonParseOptions? parseOptions,
}) {
  final read = readOptions ?? JsonReadOptions();
  final parse = parseOptions ?? JsonParseOptions();
  return JsonStreamingReader._(
    _JsonBlocks(_openText(source), read.blockSize, parse.newlinesInValues),
    parse,
  );
}

/// Record batches read incrementally from line-delimited JSON, as
/// PyArrow's `JSONStreamingReader`. Iterating yields the remaining batches
/// once.
final class JsonStreamingReader extends Iterable<RecordBatch> {
  JsonStreamingReader._(this._blocks, JsonParseOptions parse)
    : _schema = parse.explicitSchema,
      _behavior = parse.explicitSchema == null
          ? 'infer'
          : parse.unexpectedFieldBehavior {
    try {
      while (true) {
        final batch = _decode();
        if (batch == null) throw ArrowInvalid('Empty JSON stream');
        if (batch.numRows > 0) {
          _pending = batch;
          break;
        }
      }
      schema = _pending!.schema;
      _schema = schema;
      if (_behavior == 'infer') _behavior = 'error';
    } on Object {
      _blocks.close();
      rethrow;
    }
  }

  final _JsonBlocks _blocks;
  Schema? _schema;
  String _behavior;
  RecordBatch? _pending;

  /// The schema of the batches.
  late final Schema schema;

  RecordBatch? _decode() {
    final parts = _blocks.next();
    if (parts == null) return null;
    final parser = _jParseBlock(parts, _behavior, _schema);
    final builder = _jChunked(
      StructType(_schema?.fields ?? const []),
      _behavior == 'infer',
      false,
    );
    builder.insert(0, parser.root, parser.root, parser.scalars);
    final (chunks, type) = builder.finish();
    final fields = (type as StructType).fields;
    return RecordBatch._(Schema(fields), chunks.single.children, parser.rows);
  }

  /// The next batch, or null at the end.
  RecordBatch? readNextBatch() {
    final pending = _pending;
    if (pending != null) {
      _pending = null;
      return pending;
    }
    final batch = _decode();
    if (batch == null) _blocks.close();
    return batch;
  }

  /// The remaining batches as a [Table].
  Table readAll() => Table.fromBatches(List.of(this), schema: schema);

  /// Closes the input.
  void close() => _blocks.close();

  @override
  Iterator<RecordBatch> get iterator => _JsonBatchIterator(this);
}

final class _JsonBatchIterator implements Iterator<RecordBatch> {
  _JsonBatchIterator(this._reader);
  final JsonStreamingReader _reader;
  RecordBatch? _current;

  @override
  RecordBatch get current => _current!;

  @override
  bool moveNext() => (_current = _reader.readNextBatch()) != null;
}
