part of 'core.dart';

// String and binary compute functions (`utf8_*`, `ascii_*`, `binary_*`,
// substring matching, regex extraction and splitting), working on the UTF-8
// bytes of each slot. Unicode classes, case mappings and normalization
// follow utf8proc's tables as PyArrow uses them (unicode_tables.dart).

/// PyArrow's `PadOptions`: pad to [width] with [padding], one code point
/// (one byte for the `ascii_` functions). A centered string gets the odd pad
/// on the right if [leanLeftOnOddPadding].
final class PadOptions extends FunctionOptions {
  const PadOptions(
    this.width, {
    this.padding = ' ',
    this.leanLeftOnOddPadding = true,
  });
  final int width;
  final String padding;
  final bool leanLeftOnOddPadding;
}

/// PyArrow's `TrimOptions`: the [characters] to trim.
final class TrimOptions extends FunctionOptions {
  const TrimOptions(this.characters);
  final String characters;
}

/// PyArrow's `SliceOptions`, a Python slice `[start:stop:step]`; a null
/// [stop] slices to the end.
final class SliceOptions extends FunctionOptions {
  const SliceOptions(this.start, {this.stop, this.step = 1});
  final int start;
  final int? stop;
  final int step;
}

/// PyArrow's `ReplaceSliceOptions`: replace `[start:stop]` by [replacement].
final class ReplaceSliceOptions extends FunctionOptions {
  const ReplaceSliceOptions(this.start, this.stop, this.replacement);
  final int start;
  final int stop;
  final String replacement;
}

/// PyArrow's `MatchSubstringOptions`: a substring, SQL LIKE or RE2
/// [pattern].
final class MatchSubstringOptions extends FunctionOptions {
  const MatchSubstringOptions(this.pattern, {this.ignoreCase = false});
  final String pattern;
  final bool ignoreCase;
}

/// PyArrow's `ReplaceSubstringOptions`; a null or negative
/// [maxReplacements] replaces every match.
final class ReplaceSubstringOptions extends FunctionOptions {
  const ReplaceSubstringOptions(
    this.pattern,
    this.replacement, {
    this.maxReplacements,
  });
  final String pattern;
  final String replacement;
  final int? maxReplacements;
}

/// PyArrow's `SplitOptions` of the whitespace splits; a null or negative
/// [maxSplits] splits everywhere, from the end if [reverse].
final class SplitOptions extends FunctionOptions {
  const SplitOptions({this.maxSplits, this.reverse = false});
  final int? maxSplits;
  final bool reverse;
}

/// PyArrow's `SplitPatternOptions`.
final class SplitPatternOptions extends FunctionOptions {
  const SplitPatternOptions(
    this.pattern, {
    this.maxSplits,
    this.reverse = false,
  });
  final String pattern;
  final int? maxSplits;
  final bool reverse;
}

/// PyArrow's `ExtractRegexOptions`: an RE2 [pattern] of named groups.
final class ExtractRegexOptions extends FunctionOptions {
  const ExtractRegexOptions(this.pattern);
  final String pattern;
}

/// PyArrow's `ExtractRegexSpanOptions`: an RE2 [pattern] of named groups.
final class ExtractRegexSpanOptions extends FunctionOptions {
  const ExtractRegexSpanOptions(this.pattern);
  final String pattern;
}

/// PyArrow's `Utf8NormalizeOptions`: [form] is `'NFC'`, `'NFKC'`, `'NFD'`
/// or `'NFKD'`.
final class Utf8NormalizeOptions extends FunctionOptions {
  const Utf8NormalizeOptions(this.form);
  final String form;
}

/// PyArrow's `ZeroFillOptions`: left-pad to [width] with [padding] after any
/// leading sign.
final class ZeroFillOptions extends FunctionOptions {
  const ZeroFillOptions(this.width, {this.padding = '0'});
  final int width;
  final String padding;
}

/// PyArrow's `JoinOptions`: [nullHandling] is `'emit_null'`, `'skip'` or
/// `'replace'` (by [nullReplacement]).
final class JoinOptions extends FunctionOptions {
  const JoinOptions({
    this.nullHandling = 'emit_null',
    this.nullReplacement = '',
  });
  final String nullHandling;
  final String nullReplacement;
}

// ------------------------------------------------------------ registry --

/// Which string-ish types a function accepts.
enum _Texts {
  /// string and large_string.
  utf8,

  /// binary and large_binary.
  binary,

  /// utf8 and binary.
  both,

  /// both and fixed_size_binary.
  fixed,

  /// binary and fixed_size_binary.
  binaryFixed,
}

bool _accepts(_Texts texts, DataType t) {
  final utf8 = t is Utf8Type && !_isView(t);
  final binary = t is BinaryType && !_isView(t);
  return switch (texts) {
    _Texts.utf8 => utf8,
    _Texts.binary => binary,
    _Texts.both => utf8 || binary,
    _Texts.fixed => utf8 || binary || t is FixedSizeBinaryType,
    _Texts.binaryFixed => binary || t is FixedSizeBinaryType,
  };
}

typedef _TextKernel = Array Function(Array input, FunctionOptions? options);

/// A unary function over [texts]: chunks map one by one (empty ones are
/// dropped, as in Arrow) and a scalar gives a scalar.
MapEntry<String, _ComputeFunction> _unary(
  String name,
  _Texts texts,
  _TextKernel kernel, {
  bool options = false,
}) => MapEntry(name, (args, given) {
  _checkArity(name, args, 1);
  if (options && given == null) {
    throw ArrowInvalid("Function '$name' cannot be called without options");
  }
  Array apply(Array array) {
    if (!_accepts(texts, array.type)) throw _noKernel(name, [array.type]);
    return kernel(array, given);
  }

  return _mapDatum(_datum(args[0]), apply);
});

Object _mapDatum(Object datum, Array Function(Array) apply) {
  switch (datum) {
    case Array():
      return apply(datum);
    case ChunkedArray(:final chunks, :final type):
      var out = [
        for (final chunk in chunks)
          if (chunk.length > 0) apply(chunk),
      ];
      // Arrow writes fixed-width results into one preallocated chunk.
      if (out.length > 1 && _isFixedWidth(out.first.type)) {
        out = [concatArrays(out)];
      }
      return ChunkedArray._(
        List.unmodifiable(out),
        out.isEmpty ? apply(_nullArray(type, 0)).type : out.first.type,
      );
    default:
      final scalar = datum as Scalar;
      return apply(_arrayOf([scalar], scalar.type))[0];
  }
}

bool _isFixedWidth(DataType t) => t is BooleanType || t is IntegerType;

/// [_elementwise] that keeps the chunks of chunked arguments, cut where any
/// of them has a chunk boundary, as Arrow does for variable-width results.
_ComputeFunction _chunkwise(
  String name,
  int arity,
  Array Function(List<_Operand> args, int length) kernel,
) {
  final plain = _elementwise(name, arity, kernel);
  return (args, options) {
    _checkArity(name, args, arity);
    final data = [for (final arg in args) _datum(arg)];
    if (!data.any((d) => d is ChunkedArray)) return plain(data, options);
    final lengths = {
      for (final d in data)
        if (d case Array(:final length) || ChunkedArray(:final length)) length,
    };
    if (lengths.length > 1) {
      throw ArrowInvalid('Array arguments must all be the same length');
    }
    final cuts = <int>{0, lengths.single};
    for (final d in data) {
      if (d is ChunkedArray) {
        var end = 0;
        for (final chunk in d.chunks) {
          cuts.add(end += chunk.length);
        }
      }
    }
    final bounds = cuts.toList()..sort();
    Object part(Object d, int start, int end) => switch (d) {
      Array() => d.slice(start, end - start),
      ChunkedArray() => _combine(d).slice(start, end - start),
      _ => d,
    };
    final out = [
      for (var k = 0; k + 1 < bounds.length; k++)
        plain([
          for (final d in data) part(d, bounds[k], bounds[k + 1]),
        ], options) as Array,
    ];
    final type = out.isEmpty
        ? (plain([for (final d in data) part(d, 0, 0)], options) as Array).type
        : out.first.type;
    return ChunkedArray._(List.unmodifiable(out), type);
  };
}

T _option<T extends FunctionOptions>(String name, FunctionOptions? options) {
  if (options is T) return options;
  throw ArrowTypeError(
    "Function '$name' expects $T, got ${options.runtimeType}",
  );
}

final Map<String, _ComputeFunction> _stringFunctions = Map.fromEntries([
  _unary('binary_length', _Texts.fixed, (a, _) => _lengths(a, false)),
  _unary('utf8_length', _Texts.utf8, (a, _) => _lengths(a, true)),
  _unary(
    'string_is_ascii',
    _Texts.utf8,
    (a, _) => _predicate(a, (s) => s.every((b) => b < 0x80)),
  ),
  for (final (name, bit) in _asciiClassNames)
    _unary(
      'ascii_is_$name',
      _Texts.utf8,
      (a, _) => _predicate(a, (s) => _asciiIs(s, bit)),
    ),
  for (final (name, bit) in _unicodeClassNames)
    _unary(
      'utf8_is_$name',
      _Texts.utf8,
      (a, _) => _predicate(a, (s) => _utf8Is(s, bit)),
    ),
  for (final mode in _CaseMode.values) ...[
    _unary(
      'ascii_${mode.name}',
      _Texts.utf8,
      (a, _) => _mapBytes(a, (s, out) => _asciiCase(s, mode, out)),
    ),
    _unary(
      'utf8_${mode.name}',
      _Texts.utf8,
      (a, _) => _mapBytes(a, (s, out) => _utf8Case(s, mode, out)),
    ),
  ],
  _unary('ascii_reverse', _Texts.utf8, (a, _) => _mapBytes(a, _asciiReverse)),
  _unary('utf8_reverse', _Texts.utf8, (a, _) => _mapBytes(a, _utf8Reverse)),
  _unary(
    'binary_reverse',
    _Texts.binary,
    (a, _) => _mapBytes(a, (s, out) {
      for (var i = s.length - 1; i >= 0; i--) {
        out.addByte(s[i]);
      }
    }),
  ),
  for (final utf8 in [false, true])
    for (final side in _Side.values) ...[
      _unary(
        '${utf8 ? 'utf8' : 'ascii'}_${side.prefix}trim',
        _Texts.utf8,
        options: true,
        (a, o) => _trim(
          a,
          side,
          utf8,
          _trimSet(_option<TrimOptions>('', o).characters, utf8),
        ),
      ),
      _unary(
        '${utf8 ? 'utf8' : 'ascii'}_${side.prefix}trim_whitespace',
        _Texts.utf8,
        (a, _) => _trim(a, side, utf8, null),
      ),
      _unary(
        '${utf8 ? 'utf8' : 'ascii'}_${side.pad}',
        _Texts.utf8,
        options: true,
        (a, o) => _padStrings(a, side, utf8, _option<PadOptions>('', o)),
      ),
    ],
  _unary(
    'utf8_zero_fill',
    _Texts.utf8,
    options: true,
    (a, o) => _zeroFill(a, _option<ZeroFillOptions>('utf8_zero_fill', o)),
  ),
  _unary(
    'utf8_slice_codeunits',
    _Texts.utf8,
    options: true,
    (a, o) => _slice(a, true, _option<SliceOptions>('utf8_slice_codeunits', o)),
  ),
  _unary(
    'binary_slice',
    _Texts.binaryFixed,
    options: true,
    (a, o) => _slice(a, false, _option<SliceOptions>('binary_slice', o)),
  ),
  _unary(
    'utf8_replace_slice',
    _Texts.utf8,
    options: true,
    (a, o) => _replaceSlice(a, true, _option<ReplaceSliceOptions>('', o)),
  ),
  _unary(
    'binary_replace_slice',
    _Texts.fixed,
    options: true,
    (a, o) => _replaceSlice(a, false, _option<ReplaceSliceOptions>('', o)),
  ),
  _unary(
    'utf8_normalize',
    _Texts.utf8,
    options: true,
    (a, o) => _normalizeArray(a, _option<Utf8NormalizeOptions>('', o).form),
  ),
  for (final split in ['ascii', 'utf8'])
    _unary(
      '${split}_split_whitespace',
      _Texts.utf8,
      (a, o) => _splitWhitespace(
        a,
        split == 'utf8',
        o == null ? const SplitOptions() : _option<SplitOptions>('', o),
      ),
    ),
  for (final name in [
    'match_substring',
    'match_substring_regex',
    'match_like',
    'starts_with',
    'ends_with',
    'find_substring',
    'find_substring_regex',
    'count_substring',
    'count_substring_regex',
  ])
    _unary(
      name,
      name.startsWith('find') || name.startsWith('count')
          ? _Texts.fixed
          : _Texts.both,
      options: true,
      (a, o) =>
          _matchFunction(name, a, _option<MatchSubstringOptions>(name, o)),
    ),
  for (final regex in [false, true])
    _unary(
      regex ? 'replace_substring_regex' : 'replace_substring',
      _Texts.both,
      options: true,
      (a, o) => _replaceSubstring(
        a,
        regex,
        _option<ReplaceSubstringOptions>('replace_substring', o),
      ),
    ),
  for (final regex in [false, true])
    _unary(
      regex ? 'split_pattern_regex' : 'split_pattern',
      _Texts.both,
      options: true,
      (a, o) => _splitPattern(
        a,
        regex,
        _option<SplitPatternOptions>('split_pattern', o),
      ),
    ),
  _unary(
    'extract_regex',
    _Texts.both,
    options: true,
    (a, o) => _extractRegex(
      a,
      _option<ExtractRegexOptions>('extract_regex', o).pattern,
      false,
    ),
  ),
  _unary(
    'extract_regex_span',
    _Texts.both,
    options: true,
    (a, o) => _extractRegex(
      a,
      _option<ExtractRegexSpanOptions>('extract_regex_span', o).pattern,
      true,
    ),
  ),
  MapEntry('binary_repeat', _binaryRepeat),
  MapEntry('binary_join', _binaryJoin),
  MapEntry('binary_join_element_wise', _binaryJoinElementWise),
]);

// ------------------------------------------------------------- buffers --

bool Function(int) _validReader(Array array) {
  final bits = array._physicalBuffers.isEmpty
      ? null
      : array._physicalBuffers[0];
  final offset = array.offset;
  return bits == null ? (_) => true : (i) => _bitAt(bits, offset + i);
}

/// Grows the values of a binary-like result row by row.
final class _BytesOut {
  _BytesOut(this.length) : ends = Int64List(length);
  final int length;
  final Int64List ends;
  Uint8List data = Uint8List(64);
  int size = 0;
  Uint8List? validity;

  void _reserve(int extra) {
    if (size + extra <= data.length) return;
    var capacity = data.length * 2;
    while (capacity < size + extra) {
      capacity *= 2;
    }
    data = Uint8List(capacity)..setRange(0, size, data);
  }

  void addByte(int b) {
    _reserve(1);
    data[size++] = b;
  }

  void add(List<int> bytes, [int start = 0, int? end]) {
    end ??= bytes.length;
    _reserve(end - start);
    data.setRange(size, size + end - start, bytes, start);
    size += end - start;
  }

  void addCodePoint(int c) {
    _reserve(4);
    if (c < 0x80) {
      data[size++] = c;
    } else if (c < 0x800) {
      data[size++] = 0xC0 | c >> 6;
      data[size++] = 0x80 | c & 0x3F;
    } else if (c < 0x10000) {
      data[size++] = 0xE0 | c >> 12;
      data[size++] = 0x80 | c >> 6 & 0x3F;
      data[size++] = 0x80 | c & 0x3F;
    } else {
      data[size++] = 0xF0 | c >> 18;
      data[size++] = 0x80 | c >> 12 & 0x3F;
      data[size++] = 0x80 | c >> 6 & 0x3F;
      data[size++] = 0x80 | c & 0x3F;
    }
  }

  void setNull(int row) {
    final bits = validity ??= _allValid(length);
    bits[row >> 3] &= ~(1 << (row & 7));
  }

  /// The result of [type]: offsets for string and binary types, fixed slots
  /// (zeros for null rows, already written) otherwise.
  Array build(DataType type, {int start = 0}) {
    final values = Uint8List.sublistView(data, 0, size);
    if (type is FixedSizeBinaryType) {
      return _owned(type, length, [validity, values]);
    }
    final width = _offsetSize(type);
    final offsets = Uint8List((length + 1) * width);
    final view = ByteData.sublistView(offsets);
    for (var i = 0; i < length; i++) {
      final end = ends[i];
      if (width == 4 && end > 0x7fffffff) {
        throw ArrowInvalid('Result of string function exceeds 2^31 bytes');
      }
      _setOffset(view, i + 1, width, end);
    }
    return _owned(type, length, [validity, offsets, values]);
  }
}

Uint8List _allValid(int length) {
  final bits = Uint8List((length + 7) ~/ 8)
    ..fillRange(0, (length + 7) ~/ 8, 255);
  if (length % 8 != 0) bits[bits.length - 1] = (1 << (length % 8)) - 1;
  return bits;
}

Uint8List? _validityOf(Array array) =>
    _jointValidity([_Operand(array, 1)], array.length);

/// Maps each valid slot of [array] to bytes of its own type ([type]).
Array _mapBytes(
  Array array,
  void Function(Uint8List value, _BytesOut out) f, {
  DataType? type,
}) {
  final read = _byteReader(array);
  final valid = _validReader(array);
  final out = _BytesOut(array.length);
  final width = switch (type) {
    FixedSizeBinaryType(:final byteWidth) => byteWidth,
    _ => null,
  };
  for (var i = 0; i < array.length; i++) {
    if (valid(i)) {
      f(read(i), out);
    } else {
      out.setNull(i);
      if (width != null) out.add(Uint8List(width));
    }
    out.ends[i] = out.size;
  }
  return out.build(type ?? array.type);
}

Array _predicate(Array array, bool Function(Uint8List) test) {
  final read = _byteReader(array);
  return _booleans(array.length, _validityOf(array), (i) => test(read(i)));
}

DataType _countType(DataType t) => _offsetSize(t) == 8 ? int64() : int32();

Array _counts(Array array, int Function(Uint8List) count) {
  final read = _byteReader(array);
  final valid = _validReader(array);
  final values = Int64List(array.length);
  for (var i = 0; i < values.length; i++) {
    if (valid(i)) values[i] = count(read(i));
  }
  return _fromInt64s(_countType(array.type), values, _validityOf(array));
}

Array _lengths(Array array, bool codePoints) => _counts(array, (s) {
  if (!codePoints) return s.length;
  var n = 0;
  for (final b in s) {
    if (b & 0xC0 != 0x80) n++;
  }
  return n;
});

// ---------------------------------------------------------------- UTF-8 --

ArrowInvalid _invalidUtf8() => ArrowInvalid('Invalid UTF8 sequence in input');

/// The code point at byte [i] of [s] times 8 plus its byte length, or -1 if
/// the bytes there are not UTF-8.
int _decodeAt(Uint8List s, int i) {
  final b = s[i];
  if (b < 0x80) return b << 3 | 1;
  final int length;
  int c;
  if (b >= 0xC2 && b < 0xE0) {
    length = 2;
    c = b & 0x1F;
  } else if (b >= 0xE0 && b < 0xF0) {
    length = 3;
    c = b & 0x0F;
  } else if (b >= 0xF0 && b < 0xF5) {
    length = 4;
    c = b & 0x07;
  } else {
    return -1;
  }
  if (i + length > s.length) return -1;
  for (var k = 1; k < length; k++) {
    final next = s[i + k];
    if (next & 0xC0 != 0x80) return -1;
    c = c << 6 | next & 0x3F;
  }
  if (length == 3 && (c < 0x800 || c >= 0xD800 && c < 0xE000) ||
      length == 4 && (c < 0x10000 || c > 0x10FFFF)) {
    return -1;
  }
  return c << 3 | length;
}

/// The code points of [s]; invalid UTF-8 raises [error].
List<int> _codePoints(
  Uint8List s, [
  ArrowInvalid Function() error = _invalidUtf8,
]) {
  final out = <int>[];
  for (var i = 0; i < s.length;) {
    final d = _decodeAt(s, i);
    if (d < 0) throw error();
    out.add(d >> 3);
    i += d & 7;
  }
  return out;
}

// --------------------------------------------------------- Unicode data --

List<int> _varints(String encoded) {
  final bytes = base64Decode(encoded);
  final out = <int>[];
  var value = 0;
  var shift = 0;
  for (final b in bytes) {
    value |= (b & 0x7F) << shift;
    if (b < 0x80) {
      out.add(value);
      value = 0;
      shift = 0;
    } else {
      shift += 7;
    }
  }
  return out;
}

const int _alphaBit = 1,
    _alnumBit = 2,
    _decimalBit = 4,
    _digitBit = 8,
    _numericBit = 16,
    _printableBit = 32,
    _spaceBit = 64,
    _lowerBit = 128,
    _upperBit = 256,
    _casedBit = 512;

const _unicodeClassNames = [
  ('alpha', _alphaBit),
  ('alnum', _alnumBit),
  ('decimal', _decimalBit),
  ('digit', _digitBit),
  ('numeric', _numericBit),
  ('printable', _printableBit),
  ('space', _spaceBit),
  ('lower', _lowerBit),
  ('upper', _upperBit),
  ('title', _casedBit),
];

const _asciiClassNames = [
  ('alpha', _alphaBit),
  ('alnum', _alnumBit),
  ('decimal', _decimalBit),
  ('printable', _printableBit),
  ('space', _spaceBit),
  ('lower', _lowerBit),
  ('upper', _upperBit),
  ('title', _casedBit),
];

final (Int32List, Int32List) _classRuns = () {
  final values = _varints(_unicodeClassRuns);
  final starts = Int32List(values.length ~/ 2);
  final flags = Int32List(values.length ~/ 2);
  var cp = 0;
  for (var k = 0; k < starts.length; k++) {
    cp += values[2 * k];
    starts[k] = cp;
    flags[k] = values[2 * k + 1];
  }
  return (starts, flags);
}();

final Int32List _asciiUnicodeClasses = Int32List.fromList([
  for (var c = 0; c < 128; c++) _searchClass(c),
]);

int _searchClass(int c) {
  final (starts, flags) = _classRuns;
  var low = 0;
  var high = starts.length - 1;
  while (low < high) {
    final mid = (low + high + 1) >> 1;
    if (starts[mid] <= c) {
      low = mid;
    } else {
      high = mid - 1;
    }
  }
  return flags[low];
}

int _classOf(int c) => c < 128 ? _asciiUnicodeClasses[c] : _searchClass(c);

Map<int, int> _caseMap(String encoded) {
  final values = _varints(encoded);
  final out = <int, int>{};
  var cp = 0;
  for (var k = 0; k < values.length; k += 2) {
    cp += values[k];
    final z = values[k + 1];
    out[cp] = cp + (z.isEven ? z >> 1 : -(z + 1 >> 1));
  }
  return out;
}

final Map<int, int> _toUpper = _caseMap(_upperMap);
final Map<int, int> _toLower = _caseMap(_lowerMap);
final Map<int, int> _toSwapped = _caseMap(_swapcaseMap);

// ---------------------------------------------------- character classes --

/// The class bits of an ASCII byte, as Arrow's `ascii_is_*` see them.
int _asciiClass(int b) {
  if (b >= 0x80) return 0;
  final upper = b >= 0x41 && b <= 0x5A;
  final lower = b >= 0x61 && b <= 0x7A;
  final digit = b >= 0x30 && b <= 0x39;
  return (upper || lower ? _alphaBit | _casedBit : 0) |
      (upper || lower || digit ? _alnumBit : 0) |
      (digit ? _decimalBit : 0) |
      (b >= 0x20 && b <= 0x7E ? _printableBit : 0) |
      (b == 0x20 || b >= 9 && b <= 13 ? _spaceBit : 0) |
      (upper ? _upperBit : 0) |
      (lower ? _lowerBit : 0);
}

/// Arrow's rules for `is_<class>` over the class bits of each character:
/// lower/upper need one cased character and no other case, title needs
/// words that start cased and continue lower, printable allows ''.
bool _classesHold(Iterable<int> classes, int bit) {
  switch (bit) {
    case _lowerBit || _upperBit:
      var any = false;
      for (final c in classes) {
        if (c & bit != 0) {
          any = true;
        } else if (c & _casedBit != 0) {
          return false;
        }
      }
      return any;
    case _casedBit:
      var previousCased = false;
      var any = false;
      for (final c in classes) {
        if (c & _lowerBit != 0) {
          if (!previousCased) return false;
          previousCased = true;
        } else if (c & _casedBit != 0) {
          if (previousCased) return false;
          previousCased = true;
          any = true;
        } else {
          previousCased = false;
        }
      }
      return any;
    default:
      var any = false;
      for (final c in classes) {
        if (c & bit == 0) return false;
        any = true;
      }
      return any || bit == _printableBit;
  }
}

bool _asciiIs(Uint8List s, int bit) => _classesHold(s.map(_asciiClass), bit);

bool _utf8Is(Uint8List s, int bit) =>
    _classesHold(_codePoints(s).map(_classOf), bit);

// ---------------------------------------------------------------- case --

enum _CaseMode { upper, lower, swapcase, capitalize, title }

int _asciiUpper(int b) => b >= 0x61 && b <= 0x7A ? b - 32 : b;
int _asciiLower(int b) => b >= 0x41 && b <= 0x5A ? b + 32 : b;
bool _isAsciiLetter(int b) => _asciiUpper(b) >= 0x41 && _asciiUpper(b) <= 0x5A;

void _asciiCase(Uint8List s, _CaseMode mode, _BytesOut out) {
  var nextUpper = true;
  for (var i = 0; i < s.length; i++) {
    final b = s[i];
    out.addByte(switch (mode) {
      _CaseMode.upper => _asciiUpper(b),
      _CaseMode.lower => _asciiLower(b),
      _CaseMode.swapcase =>
        _asciiUpper(b) != b ? _asciiUpper(b) : _asciiLower(b),
      _CaseMode.capitalize => i == 0 ? _asciiUpper(b) : _asciiLower(b),
      _CaseMode.title => () {
        if (!_isAsciiLetter(b)) {
          nextUpper = true;
          return b;
        }
        final mapped = nextUpper ? _asciiUpper(b) : _asciiLower(b);
        nextUpper = false;
        return mapped;
      }(),
    });
  }
}

void _utf8Case(Uint8List s, _CaseMode mode, _BytesOut out) {
  var nextUpper = true;
  var first = true;
  for (var i = 0; i < s.length;) {
    final d = _decodeAt(s, i);
    if (d < 0) throw _invalidUtf8();
    i += d & 7;
    final c = d >> 3;
    final upper = _toUpper[c] ?? c;
    final lower = _toLower[c] ?? c;
    out.addCodePoint(switch (mode) {
      _CaseMode.upper => upper,
      _CaseMode.lower => lower,
      _CaseMode.swapcase => _toSwapped[c] ?? c,
      _CaseMode.capitalize => first ? upper : lower,
      _CaseMode.title => () {
        if (_classOf(c) & _casedBit == 0) {
          nextUpper = true;
          return c;
        }
        final mapped = nextUpper ? upper : lower;
        nextUpper = false;
        return mapped;
      }(),
    });
    first = false;
  }
}

void _asciiReverse(Uint8List s, _BytesOut out) {
  for (var i = s.length - 1; i >= 0; i--) {
    if (s[i] >= 0x80) throw ArrowInvalid('Non-ASCII sequence in input');
    out.addByte(s[i]);
  }
}

void _utf8Reverse(Uint8List s, _BytesOut out) {
  var end = s.length;
  for (var i = s.length - 1; i >= 0; i--) {
    if (s[i] & 0xC0 != 0x80) {
      out.add(s, i, end);
      end = i;
    }
  }
}

// ------------------------------------------------------- trim and pad --

enum _Side {
  both('', 'center'),
  left('l', 'lpad'),
  right('r', 'rpad');

  const _Side(this.prefix, this.pad);
  final String prefix;
  final String pad;
}

Set<int> _trimSet(String characters, bool utf8) => utf8
    ? characters.runes.toSet()
    : const Utf8Encoder().convert(characters).toSet();

/// Trims [characters] (whitespace if null) from [side] of each value.
Array _trim(Array array, _Side side, bool utf8, Set<int>? characters) =>
    _mapBytes(array, (s, out) {
      bool trimmed(int c) => characters != null
          ? characters.contains(c)
          : (utf8
                ? _classOf(c) & _spaceBit != 0
                : _asciiClass(c) & _spaceBit != 0);
      if (!utf8) {
        var start = 0;
        var end = s.length;
        if (side != _Side.right) {
          while (start < end && trimmed(s[start])) {
            start++;
          }
        }
        if (side != _Side.left) {
          while (end > start && trimmed(s[end - 1])) {
            end--;
          }
        }
        out.add(s, start, end);
        return;
      }
      // Byte positions of each code point.
      final starts = <int>[];
      final cps = <int>[];
      for (var i = 0; i < s.length;) {
        final d = _decodeAt(s, i);
        if (d < 0) throw _invalidUtf8();
        starts.add(i);
        cps.add(d >> 3);
        i += d & 7;
      }
      var first = 0;
      var last = cps.length;
      if (side != _Side.right) {
        while (first < last && trimmed(cps[first])) {
          first++;
        }
      }
      if (side != _Side.left) {
        while (last > first && trimmed(cps[last - 1])) {
          last--;
        }
      }
      out.add(
        s,
        first < starts.length ? starts[first] : s.length,
        last < starts.length ? starts[last] : s.length,
      );
    });

Array _padStrings(Array array, _Side side, bool utf8, PadOptions options) {
  final padding = utf8
      ? options.padding.runes.toList()
      : const Utf8Encoder().convert(options.padding);
  if (padding.length != 1) {
    throw ArrowInvalid(
      'Padding must be one ${utf8 ? 'codepoint' : 'byte'}, '
      "got '${options.padding}'",
    );
  }
  _checkWidth(options.width);
  final pad = padding.single;
  return _mapBytes(array, (s, out) {
    final length = utf8 ? _lengthOf(s) : s.length;
    final total = math.max(0, options.width - length);
    final left = switch (side) {
      _Side.left => total,
      _Side.right => 0,
      _Side.both =>
        options.leanLeftOnOddPadding ? total ~/ 2 : total - total ~/ 2,
    };
    void fill(int n) {
      for (var k = 0; k < n; k++) {
        utf8 ? out.addCodePoint(pad) : out.addByte(pad);
      }
    }

    fill(left);
    out.add(s);
    fill(total - left);
  });
}

void _checkWidth(int width) {
  if (width < 0) {
    throw ArrowInvalid('Negative buffer resize: ${width * 2 - 5}');
  }
}

int _lengthOf(Uint8List s) {
  var n = 0;
  for (final b in s) {
    if (b & 0xC0 != 0x80) n++;
  }
  return n;
}

Array _zeroFill(Array array, ZeroFillOptions options) {
  final padding = options.padding.runes.toList();
  if (padding.length != 1) {
    throw ArrowInvalid(
      "Padding must be one codepoint, got '${options.padding}'",
    );
  }
  _checkWidth(options.width);
  return _mapBytes(array, (s, out) {
    final total = options.width - _lengthOf(s);
    if (total <= 0) {
      out.add(s);
      return;
    }
    final signed = s.isNotEmpty && (s[0] == 0x2B || s[0] == 0x2D);
    if (signed) out.addByte(s[0]);
    for (var k = 0; k < total; k++) {
      out.addCodePoint(padding.single);
    }
    out.add(s, signed ? 1 : 0);
  });
}

// --------------------------------------------------------------- slices --

/// Python's `slice(start, stop, step).indices(length)` as (first, count).
(int, int) _sliceRange(int length, int start, int? stop, int step) {
  int clamp(int index, int low, int high) =>
      index < 0 ? math.max(index + length, low) : math.min(index, high);
  if (step > 0) {
    final first = clamp(start, 0, length);
    final end = stop == null ? length : clamp(stop, 0, length);
    return (first, end <= first ? 0 : (end - first + step - 1) ~/ step);
  }
  final first = clamp(start, -1, length - 1);
  final end = stop == null ? -1 : clamp(stop, -1, length - 1);
  return (first, end >= first ? 0 : (first - end - step - 1) ~/ -step);
}

Array _slice(Array array, bool utf8, SliceOptions options) {
  final step = options.step;
  if (step == 0) throw ArrowInvalid('Slice step cannot be zero');
  final type = array.type;
  final fixed = switch (type) {
    FixedSizeBinaryType(:final byteWidth) => FixedSizeBinaryType(
      _sliceRange(byteWidth, options.start, options.stop, step).$2,
    ),
    _ => null,
  };
  return _mapBytes(array, type: fixed, (s, out) {
    if (!utf8) {
      final (first, count) = _sliceRange(
        s.length,
        options.start,
        options.stop,
        step,
      );
      if (step == 1) {
        out.add(s, first, first + count);
      } else {
        for (var k = 0; k < count; k++) {
          out.addByte(s[first + k * step]);
        }
      }
      return;
    }
    final starts = <int>[];
    for (var i = 0; i < s.length;) {
      final d = _decodeAt(s, i);
      if (d < 0) throw _invalidUtf8();
      starts.add(i);
      i += d & 7;
    }
    starts.add(s.length);
    final (first, count) = _sliceRange(
      starts.length - 1,
      options.start,
      options.stop,
      step,
    );
    if (step == 1) {
      out.add(s, starts[first], starts[first + count]);
      return;
    }
    for (var k = 0; k < count; k++) {
      final c = first + k * step;
      out.add(s, starts[c], starts[c + 1]);
    }
  });
}

Array _replaceSlice(Array array, bool utf8, ReplaceSliceOptions options) {
  final replacement = const Utf8Encoder().convert(options.replacement);
  (int, int) bounds(int length) {
    int at(int index) =>
        index >= 0 ? math.min(index, length) : math.max(length + index, 0);
    final begin = at(options.start);
    return (begin, math.max(begin, at(options.stop)));
  }

  final type = array.type;
  final fixed = switch (type) {
    FixedSizeBinaryType(:final byteWidth) => () {
      final (begin, end) = bounds(byteWidth);
      return FixedSizeBinaryType(
        byteWidth - (end - begin) + replacement.length,
      );
    }(),
    _ => null,
  };
  return _mapBytes(array, type: fixed, (s, out) {
    var (begin, end) = bounds(utf8 ? _lengthOf(s) : s.length);
    if (utf8) {
      // Code point indices to byte offsets.
      var index = 0;
      var byteBegin = s.length;
      var byteEnd = s.length;
      for (var i = 0; i < s.length;) {
        final d = _decodeAt(s, i);
        if (d < 0) throw _invalidUtf8();
        if (index == begin) byteBegin = i;
        if (index == end) byteEnd = i;
        index++;
        i += d & 7;
      }
      begin = byteBegin;
      end = byteEnd;
    }
    out
      ..add(s, 0, begin)
      ..add(replacement)
      ..add(s, end);
  });
}

// -------------------------------------------------------- normalization --

final Map<int, int> _combiningClassOf = () {
  final values = _varints(_combiningClasses);
  final out = <int, int>{};
  var cp = 0;
  for (var k = 0; k < values.length; k += 2) {
    cp += values[k];
    out[cp] = values[k + 1];
  }
  return out;
}();

/// Code point to (canonical, compatibility) full decompositions.
final Map<int, (List<int>, List<int>)> _decompositionOf = () {
  final values = _varints(_decompositions);
  final out = <int, (List<int>, List<int>)>{};
  var cp = 0;
  for (var k = 0; k < values.length;) {
    cp += values[k++];
    final header = values[k++];
    final canonical = values.sublist(k, k + (header >> 1));
    k += header >> 1;
    var compatibility = canonical;
    if (header & 1 != 0) {
      final n = values[k++];
      compatibility = values.sublist(k, k + n);
      k += n;
    }
    out[cp] = (canonical, compatibility);
  }
  return out;
}();

final Map<int, int> _compositionOf = () {
  final values = _varints(_compositions);
  final out = <int, int>{};
  var cp = 0;
  for (var k = 0; k < values.length; k += 3) {
    cp += values[k];
    out[values[k + 1] << 21 | values[k + 2]] = cp;
  }
  return out;
}();

const int _hangulBase = 0xAC00,
    _hangulL = 0x1100,
    _hangulV = 0x1161,
    _hangulT = 0x11A7,
    _hangulCount = 11172;

List<int> _normalize(List<int> input, bool compose, bool compatibility) {
  final out = <int>[];
  for (final c in input) {
    if (c >= _hangulBase && c < _hangulBase + _hangulCount) {
      final s = c - _hangulBase;
      out
        ..add(_hangulL + s ~/ 588)
        ..add(_hangulV + s % 588 ~/ 28);
      if (s % 28 != 0) out.add(_hangulT + s % 28);
      continue;
    }
    final d = _decompositionOf[c];
    if (d == null) {
      out.add(c);
    } else {
      out.addAll(compatibility ? d.$2 : d.$1);
    }
  }
  // Canonical ordering: stable sort of each run of non-starters.
  for (var i = 1; i < out.length; i++) {
    final c = out[i];
    final k = _combiningClassOf[c] ?? 0;
    if (k == 0) continue;
    var j = i;
    while (j > 0 && (_combiningClassOf[out[j - 1]] ?? 0) > k) {
      out[j] = out[j - 1];
      j--;
    }
    out[j] = c;
  }
  if (!compose || out.isEmpty) return out;
  var starter = 0;
  var lastClass = (_combiningClassOf[out[0]] ?? 0) == 0 ? 0 : 256;
  var length = 1;
  for (var i = 1; i < out.length; i++) {
    final c = out[i];
    final k = _combiningClassOf[c] ?? 0;
    final s = out[starter];
    int? composite;
    if (lastClass < k || lastClass == 0) {
      if (s >= _hangulL &&
          s < _hangulL + 19 &&
          c >= _hangulV &&
          c < _hangulV + 21) {
        composite = _hangulBase + ((s - _hangulL) * 21 + c - _hangulV) * 28;
      } else if (s >= _hangulBase &&
          s < _hangulBase + _hangulCount &&
          (s - _hangulBase) % 28 == 0 &&
          c > _hangulT &&
          c < _hangulT + 28) {
        composite = s + c - _hangulT;
      } else {
        composite = _compositionOf[s << 21 | c];
      }
    }
    if (composite != null) {
      out[starter] = composite;
      continue;
    }
    if (k == 0) starter = length;
    lastClass = k;
    out[length++] = c;
  }
  return out.sublist(0, length);
}

Array _normalizeArray(Array array, String form) {
  final (compose, compatibility) = switch (form) {
    'NFC' => (true, false),
    'NFKC' => (true, true),
    'NFD' => (false, false),
    'NFKD' => (false, true),
    _ => throw ArgumentError(
      '"$form" is not a valid Unicode normalization form',
    ),
  };
  return _mapBytes(array, (s, out) {
    if (s.every((b) => b < 0x80)) {
      out.add(s);
      return;
    }
    final cps = _codePoints(
      s,
      () => ArrowInvalid('Cannot normalize utf8 string: Invalid UTF-8 string'),
    );
    _normalize(cps, compose, compatibility).forEach(out.addCodePoint);
  });
}

// ---------------------------------------------------------------- lists --

/// A list array of [valueType] from per-row pieces built in [child].
Array _listOf(
  DataType valueType,
  int length,
  Uint8List? validity,
  Int64List ends,
  _BytesOut child,
) {
  final offsets = Uint8List((length + 1) * 4);
  final view = ByteData.sublistView(offsets);
  for (var i = 0; i < length; i++) {
    _setOffset(view, i + 1, 4, ends[i]);
  }
  return _owned(
    listType(valueType),
    length,
    [validity, offsets],
    [child.build(valueType)],
  );
}

/// Splits each value into pieces with [split], which adds each piece to the
/// child builder.
Array _splitArray(
  Array array,
  void Function(Uint8List s, void Function(int start, int end) piece) split,
) {
  final read = _byteReader(array);
  final valid = _validReader(array);
  final child = _BytesOut(0);
  final pieces = <int>[];
  final ends = Int64List(array.length);
  for (var i = 0; i < array.length; i++) {
    if (valid(i)) {
      final s = read(i);
      split(s, (start, end) {
        child.add(s, start, end);
        pieces.add(child.size);
      });
    }
    ends[i] = pieces.length;
  }
  final values = _BytesOut(pieces.length)..data = child.data;
  values.size = child.size;
  values.ends.setRange(0, pieces.length, pieces);
  return _listOf(array.type, array.length, _validityOf(array), ends, values);
}

/// Emits [pieces] (start, end) pairs found left to right, joining the last
/// ones beyond [maxSplits] (from the end if [reverse]).
void _emitSplits(
  List<int> separators,
  int length,
  int? maxSplits,
  bool reverse,
  void Function(int, int) piece,
) {
  final count = separators.length ~/ 2;
  final limit = maxSplits == null || maxSplits < 0
      ? count
      : math.min(maxSplits, count);
  final used = reverse
      ? separators.sublist(2 * (count - limit))
      : separators.sublist(0, 2 * limit);
  var start = 0;
  for (var k = 0; k < used.length; k += 2) {
    piece(start, used[k]);
    start = used[k + 1];
  }
  piece(start, length);
}

/// Arrow's UTF-8 whitespace search stops one character short of the end of
/// the text: a run of two or more spaces at the end (at the start when
/// searching in [reverse]) splits as two separators.
void _splitEdgeRun(Uint8List s, List<int> separators, bool reverse) {
  if (separators.isEmpty) return;
  if (!reverse) {
    final start = separators[separators.length - 2];
    if (separators.last != s.length) return;
    var last = s.length - 1;
    while (s[last] & 0xC0 == 0x80) {
      last--;
    }
    if (last > start) separators.insertAll(separators.length - 1, [last, last]);
  } else {
    if (separators[0] != 0) return;
    final width = _decodeAt(s, 0) & 7;
    if (separators[1] > width) separators.insertAll(1, [width, width]);
  }
}

Array _splitWhitespace(Array array, bool utf8, SplitOptions options) =>
    _splitArray(array, (s, piece) {
      final separators = <int>[];
      var runStart = -1;
      for (var i = 0; i < s.length;) {
        var width = 1;
        bool space;
        if (utf8) {
          final d = _decodeAt(s, i);
          if (d < 0) throw _invalidUtf8();
          width = d & 7;
          space = _classOf(d >> 3) & _spaceBit != 0;
        } else {
          space = _asciiClass(s[i]) & _spaceBit != 0;
        }
        if (space && runStart < 0) runStart = i;
        if (!space && runStart >= 0) {
          separators.addAll([runStart, i]);
          runStart = -1;
        }
        i += width;
      }
      if (runStart >= 0) separators.addAll([runStart, s.length]);
      if (utf8) _splitEdgeRun(s, separators, options.reverse);
      _emitSplits(
        separators,
        s.length,
        options.maxSplits,
        options.reverse,
        piece,
      );
    });

// ------------------------------------------------------------ substrings --

/// Start of the first [pattern] in [s] at or after [from], or -1.
int _indexOfBytes(Uint8List s, Uint8List pattern, [int from = 0]) {
  final n = pattern.length;
  if (n == 0) return from <= s.length ? from : -1;
  final first = pattern[0];
  outer:
  for (var i = from; i + n <= s.length; i++) {
    if (s[i] != first) continue;
    for (var k = 1; k < n; k++) {
      if (s[i + k] != pattern[k]) continue outer;
    }
    return i;
  }
  return -1;
}

/// The text of a binary-like value for regex matching, with the byte offset
/// of each UTF-16 position.
final class _Subject {
  factory _Subject(Uint8List bytes, bool utf8) {
    if (!utf8 || bytes.every((b) => b < 0x80)) {
      return _Subject._(String.fromCharCodes(bytes), null);
    }
    final text = StringBuffer();
    final offsets = <int>[];
    for (var i = 0; i < bytes.length;) {
      final d = _decodeAt(bytes, i);
      final c = d < 0 ? 0xFFFD : d >> 3;
      offsets.add(i);
      if (c > 0xFFFF) offsets.add(i);
      text.writeCharCode(c);
      i += d < 0 ? 1 : d & 7;
    }
    offsets.add(bytes.length);
    return _Subject._(text.toString(), Int32List.fromList(offsets));
  }
  _Subject._(this.text, this._offsets);
  final String text;
  final Int32List? _offsets;

  int byteAt(int index) => _offsets == null ? index : _offsets[index];

  /// The first match at or after UTF-16 position [start], keeping the text
  /// before it as context.
  RegExpMatch? search(RegExp regex, [int start = 0]) {
    final matches = regex.allMatches(text, start).iterator;
    return matches.moveNext() ? matches.current : null;
  }

  /// The UTF-16 position after the character at [index].
  int next(int index) =>
      index +
      (index < text.length &&
              text.codeUnitAt(index) >= 0xD800 &&
              text.codeUnitAt(index) < 0xDC00
          ? 2
          : 1);
}

bool _isUtf8Type(DataType t) => t is Utf8Type;

final _likeShortcuts = [
  (RegExp(r'^%+([^%_]*[^\\%_])?%+$'), 'match_substring'),
  (RegExp(r'^([^%_]*[^\\%_])?%+$'), 'starts_with'),
  (RegExp(r'^%+([^%_]*)$'), 'ends_with'),
];

/// The RE2 pattern of a SQL LIKE [pattern]: `%` and `_` are wildcards,
/// a backslash escapes the next character and a final one is dropped.
String _likeToRegex(String pattern) {
  final out = StringBuffer(r'(?s:^');
  var escaped = false;
  for (final c in pattern.runes) {
    if (!escaped && c == 0x5C) {
      escaped = true;
      continue;
    }
    if (!escaped && (c == 0x25 || c == 0x5F)) {
      out.write(c == 0x25 ? '.*' : '.');
    } else {
      if (c < 0x80 && !_plainChar.hasMatch(String.fromCharCode(c))) {
        out.write(r'\');
      }
      out.writeCharCode(c);
    }
    escaped = false;
  }
  out.write(r'$)');
  return out.toString();
}

Array _matchFunction(String name, Array array, MatchSubstringOptions options) {
  final utf8 = _isUtf8Type(array.type);
  final pattern = options.pattern;
  if (name == 'match_like' && !options.ignoreCase) {
    // Arrow runs simple patterns as plain substring tests, taking the
    // text between the wildcards as it is (backslashes included).
    for (final (shape, function) in _likeShortcuts) {
      final m = shape.firstMatch(pattern);
      if (m != null) {
        return _matchFunction(
          function,
          array,
          MatchSubstringOptions(m[1] ?? '', ignoreCase: options.ignoreCase),
        );
      }
    }
  }
  final regex = name.endsWith('_regex') || name == 'match_like';
  if (!regex && !options.ignoreCase) {
    final p = const Utf8Encoder().convert(pattern);
    bool at(Uint8List s, int start) {
      if (start < 0 || start + p.length > s.length) return false;
      for (var k = 0; k < p.length; k++) {
        if (s[start + k] != p[k]) return false;
      }
      return true;
    }

    switch (name) {
      case 'match_substring':
        return _predicate(array, (s) => _indexOfBytes(s, p) >= 0);
      case 'starts_with':
        return _predicate(array, (s) => at(s, 0));
      case 'ends_with':
        return _predicate(array, (s) => at(s, s.length - p.length));
      case 'find_substring':
        return _counts(array, (s) => _indexOfBytes(s, p));
      default:
        return _counts(array, (s) {
          if (p.isEmpty) return s.length + 1;
          var count = 0;
          for (
            var i = _indexOfBytes(s, p);
            i >= 0;
            i = _indexOfBytes(s, p, i + p.length)
          ) {
            count++;
          }
          return count;
        });
    }
  }
  final re = name == 'match_like'
      ? _re2(_likeToRegex(pattern), utf8: utf8, ignoreCase: options.ignoreCase)
      : _re2(
          switch (name) {
            'starts_with' => _re2Quote(pattern, prefix: r'\A'),
            'ends_with' => _re2Quote(pattern, suffix: r'\z'),
            _ => regex ? pattern : _re2Quote(pattern),
          },
          utf8: utf8,
          ignoreCase: options.ignoreCase,
        );
  final r = re.regex;
  if (name.startsWith('find')) {
    return _counts(array, (s) {
      final subject = _Subject(s, utf8);
      final m = subject.search(r);
      return m == null ? -1 : subject.byteAt(m.start);
    });
  }
  if (name.startsWith('count')) {
    return _counts(array, (s) => _countMatches(re, s, utf8));
  }
  return _predicate(array, (s) => r.hasMatch(_Subject(s, utf8).text));
}

/// [pattern] as an RE2 pattern matching itself.
String _re2Quote(String pattern, {String prefix = '', String suffix = ''}) =>
    '$prefix${pattern.isEmpty ? '' : '\\Q${pattern.replaceAll(r'\E', r'\E\\E\Q')}\\E'}$suffix';

/// Counts matches as Arrow does: each search starts afresh on the rest of
/// the bytes, one byte past an empty match.
int _countMatches(_Re2 re, Uint8List s, bool utf8) {
  var count = 0;
  var start = 0;
  final whole = _Subject(s, utf8);
  while (true) {
    // Searching the whole text from a code point start is the same as
    // searching the rest when no match looks behind it.
    final boundary = !utf8 || start == s.length || s[start] & 0xC0 != 0x80;
    int matchStart;
    int matchEnd;
    if (start == 0 || (!re.contextual && boundary)) {
      final index = start == 0 ? 0 : _utf16Index(whole, start);
      final m = whole.search(re.regex, index);
      if (m == null) break;
      matchStart = whole.byteAt(m.start);
      matchEnd = whole.byteAt(m.end);
    } else {
      final rest = _Subject(Uint8List.sublistView(s, start), utf8);
      final m = rest.search(re.regex);
      if (m == null) break;
      matchStart = start + rest.byteAt(m.start);
      matchEnd = start + rest.byteAt(m.end);
    }
    count++;
    if (matchEnd == start && matchStart == start) {
      if (start == s.length) break;
      start++;
    } else {
      start = matchEnd;
    }
  }
  return count;
}

int _utf16Index(_Subject subject, int byte) {
  final offsets = subject._offsets;
  if (offsets == null) return byte;
  var low = 0;
  var high = offsets.length - 1;
  while (low < high) {
    final mid = (low + high) >> 1;
    if (offsets[mid] < byte) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  return low;
}

/// RE2's rewrite string as literal pieces and group numbers.
List<Object> _parseRewrite(String rewrite, int groups) {
  final out = <Object>[];
  final literal = StringBuffer();
  for (var i = 0; i < rewrite.length; i++) {
    final c = rewrite[i];
    if (c != r'\') {
      literal.write(c);
      continue;
    }
    if (++i == rewrite.length) {
      throw ArrowInvalid(
        r"Invalid replacement string: Rewrite schema error: '\' not allowed at end.",
      );
    }
    final next = rewrite.codeUnitAt(i);
    if (next == 0x5C) {
      literal.write(r'\');
    } else if (next >= 0x30 && next <= 0x39) {
      final group = next - 0x30;
      if (group > groups) {
        throw ArrowInvalid(
          'Invalid replacement string: Rewrite schema requests $group '
          'matches, but the regexp only has $groups parenthesized '
          'subexpressions.',
        );
      }
      if (literal.isNotEmpty) out.add(literal.toString());
      literal.clear();
      out.add(group);
    } else {
      throw ArrowInvalid(
        r"Invalid replacement string: Rewrite schema error: '\' must be "
        r"followed by a digit or '\'.",
      );
    }
  }
  if (literal.isNotEmpty) out.add(literal.toString());
  return out;
}

Array _replaceSubstring(
  Array array,
  bool regex,
  ReplaceSubstringOptions options,
) {
  final utf8 = _isUtf8Type(array.type);
  final max = options.maxReplacements;
  final limited = max != null && max >= 0;
  if (!regex) {
    final p = const Utf8Encoder().convert(options.pattern);
    final r = const Utf8Encoder().convert(options.replacement);
    if (p.isNotEmpty) {
      return _mapBytes(array, (s, out) {
        var start = 0;
        var done = 0;
        while (!limited || done < max) {
          final i = _indexOfBytes(s, p, start);
          if (i < 0) break;
          out
            ..add(s, start, i)
            ..add(r);
          start = i + p.length;
          done++;
        }
        out.add(s, start);
      });
    }
  }
  final re = _re2(
    regex ? options.pattern : _re2Quote(options.pattern),
    utf8: utf8,
  );
  final rewrite = regex
      ? _parseRewrite(options.replacement, re.groupCount)
      : [options.replacement];
  final encode = utf8
      ? const Utf8Encoder().convert
      : (String text) => Uint8List.fromList(text.codeUnits);
  void write(RegExpMatch m, _BytesOut out) {
    for (final part in rewrite) {
      out.add(encode(part is int ? m.group(part) ?? '' : part as String));
    }
  }

  return _mapBytes(array, (s, out) {
    final subject = _Subject(s, utf8);
    final text = subject.text;
    if (max != null && max != -1 && s.isNotEmpty) {
      // Arrow finds each match in the rest of the text, then rewrites it by
      // matching the regex again within the matched text alone.
      var rest = subject;
      var base = 0;
      for (var left = max; left != 0 && base < s.length; left--) {
        final m = rest.search(re.regex);
        if (m == null) break;
        final found = rest.text.substring(m.start, m.end);
        final again = re.regex.firstMatch(found);
        if (again == null) {
          throw ArrowInvalid('Regex found, but replacement failed');
        }
        final start = base + rest.byteAt(m.start);
        final end = base + rest.byteAt(m.end);
        out.add(s, base, start);
        out.add(encode(found.substring(0, again.start)));
        write(again, out);
        out.add(encode(found.substring(again.end)));
        base = end;
        rest = _Subject(Uint8List.sublistView(s, base), utf8);
      }
      out.add(s, base);
      return;
    }
    // RE2::GlobalReplace: no empty match right after the previous match.
    var position = 0;
    int? lastEnd;
    var count = 0;
    while (position <= text.length) {
      final m = subject.search(re.regex, position);
      if (m == null) break;
      out.add(s, subject.byteAt(position), subject.byteAt(m.start));
      if (m.start == m.end && m.start == lastEnd) {
        if (position >= text.length) break;
        final next = subject.next(m.start);
        out.add(s, subject.byteAt(m.start), subject.byteAt(next));
        position = next;
        continue;
      }
      write(m, out);
      position = m.end;
      lastEnd = m.end;
      count++;
    }
    if (count == 0) {
      out.add(s);
      return;
    }
    if (position < text.length) out.add(s, subject.byteAt(position));
  });
}

Array _splitPattern(Array array, bool regex, SplitPatternOptions options) {
  final utf8 = _isUtf8Type(array.type);
  if (!regex) {
    final p = const Utf8Encoder().convert(options.pattern);
    if (p.isEmpty) throw ArrowInvalid('Empty separator');
    return _splitArray(array, (s, piece) {
      final separators = <int>[];
      for (
        var i = _indexOfBytes(s, p);
        i >= 0;
        i = _indexOfBytes(s, p, i + p.length)
      ) {
        separators.addAll([i, i + p.length]);
      }
      if (options.reverse && options.maxSplits != null) {
        // Arrow matches from the end when splitting in reverse.
        separators.clear();
        var end = s.length;
        while (end >= p.length) {
          var i = end - p.length;
          while (i >= 0 && !_matchesAt(s, p, i)) {
            i--;
          }
          if (i < 0) break;
          separators.insertAll(0, [i, i + p.length]);
          end = i;
        }
      }
      _emitSplits(
        separators,
        s.length,
        options.maxSplits,
        options.reverse,
        piece,
      );
    });
  }
  if (options.reverse) {
    throw ArrowNotImplementedError('Cannot split in reverse with regex');
  }
  final re = _re2(options.pattern, utf8: utf8);
  final max = options.maxSplits;
  return _splitArray(array, (s, piece) {
    // Each search starts afresh on the rest of the text, as in Arrow.
    var base = 0;
    var rest = _Subject(s, utf8);
    var skip = 0;
    for (var done = 0; max == null || max < 0 || done < max; done++) {
      final m = rest.search(re.regex, skip);
      if (m == null) break;
      final start = base + rest.byteAt(m.start);
      final end = base + rest.byteAt(m.end);
      if (start == end) {
        // Arrow loops forever on an empty match: split after one character.
        if (m.start >= rest.text.length) break;
        skip = rest.next(m.start);
        piece(base, base + rest.byteAt(skip));
        base += rest.byteAt(skip);
        rest = _Subject(Uint8List.sublistView(s, base), utf8);
        skip = 0;
        continue;
      }
      piece(base, start);
      base = end;
      rest = _Subject(Uint8List.sublistView(s, base), utf8);
    }
    piece(base, s.length);
  });
}

bool _matchesAt(Uint8List s, Uint8List p, int i) {
  for (var k = 0; k < p.length; k++) {
    if (s[i + k] != p[k]) return false;
  }
  return true;
}

Array _extractRegex(Array array, String pattern, bool spans) {
  final utf8 = _isUtf8Type(array.type);
  final re = _re2(pattern, utf8: utf8, spans: spans);
  final names = re.names.sublist(1);
  if (names.contains(null)) {
    throw ArrowInvalid('Regular expression contains unnamed groups');
  }
  final n = array.length;
  final read = _byteReader(array);
  final valid = _validReader(array);
  final validity = _allValid(n);
  var nulls = false;
  final columns = [for (final _ in names) _BytesOut(n)];
  final spanValues = [for (final _ in names) Int64List(2 * n)];
  final spanValid = [for (final _ in names) _allValid(n)];
  for (var i = 0; i < n; i++) {
    RegExpMatch? m;
    _Subject? subject;
    if (valid(i)) {
      subject = _Subject(read(i), utf8);
      m = subject.search(re.regex);
    }
    if (m == null) {
      nulls = true;
      validity[i >> 3] &= ~(1 << (i & 7));
    }
    for (var g = 0; g < names.length; g++) {
      final group = m?.group(re.groups[g + 1]);
      if (spans) {
        if (group == null) {
          spanValid[g][i >> 3] &= ~(1 << (i & 7));
        } else {
          final start = m!.group(re.spans[g + 1])!.length;
          spanValues[g][2 * i] = subject!.byteAt(start);
          spanValues[g][2 * i + 1] =
              subject.byteAt(start + group.length) - subject.byteAt(start);
        }
      } else if (group != null) {
        columns[g].add(
          utf8 ? const Utf8Encoder().convert(group) : group.codeUnits,
        );
      }
      columns[g].ends[i] = columns[g].size;
    }
  }
  final offsetType = _countType(array.type);
  final spanType = listType(offsetType, listSize: 2);
  final fields = [
    for (final name in names) Field(name!, spans ? spanType : array.type),
  ];
  final children = [
    for (var g = 0; g < names.length; g++)
      spans
          ? _owned(
              spanType,
              n,
              [_bitsOrNull(spanValid[g], n)],
              [_fromInt64s(offsetType, spanValues[g], null)],
            )
          : columns[g].build(array.type),
  ];
  return _owned(StructType(fields), n, [nulls ? validity : null], children);
}

Uint8List? _bitsOrNull(Uint8List bits, int length) {
  for (var i = 0; i < length; i++) {
    if (!_bitAt(bits, i)) return bits;
  }
  return null;
}

// ------------------------------------------------------- binary_* misc --

Object _binaryRepeat(List<Object?> args, FunctionOptions? _) {
  const name = 'binary_repeat';
  _checkArity(name, args, 2);
  return _chunkwise(name, 2, (operands, length) {
    var strings = operands[0];
    final counts = operands[1];
    if (strings.type is DictionaryType) strings = strings.decoded();
    if (!_accepts(_Texts.both, strings.type) || !_isInteger(counts.type)) {
      throw _noKernel(name, [operands[0].type, counts.type]);
    }
    final read = _byteReader(strings.array);
    final times = _int64s(counts.array);
    final validity = _jointValidity([strings, counts], length);
    final out = _BytesOut(length)..validity = validity;
    for (var i = 0; i < length; i++) {
      if (validity == null || _bitAt(validity, i)) {
        final k = times[i * counts.stride];
        if (k < 0) {
          throw ArrowInvalid('Repeat count must be a non-negative integer');
        }
        final s = read(i * strings.stride);
        for (var r = 0; r < k; r++) {
          out.add(s);
        }
      }
      out.ends[i] = out.size;
    }
    return out.build(strings.type);
  })(args, null);
}

Object _binaryJoin(List<Object?> args, FunctionOptions? _) {
  const name = 'binary_join';
  _checkArity(name, args, 2);
  return _chunkwise(name, 2, (operands, length) {
    final lists = operands[0];
    final separators = operands[1];
    final listType = lists.type;
    if (listType is! ListType ||
        listType.view ||
        !_accepts(_Texts.both, listType.valueField.type) ||
        listType.valueField.type != separators.type) {
      throw _noKernel(name, [lists.type, separators.type]);
    }
    final valueType = separators.type;
    final values = lists.array;
    final child = values.children[0];
    final readChild = _byteReader(child);
    final childValid = _validReader(child);
    final readSeparator = _byteReader(separators.array);
    final base = _jointValidity([lists, separators], length);
    final out = _BytesOut(length)..validity = base;
    for (var i = 0; i < length; i++) {
      if (base == null || _bitAt(base, i)) {
        final (start, count) = _listRange(
          values,
          values.offset + i * lists.stride,
        );
        final separator = readSeparator(i * separators.stride);
        final rowStart = out.size;
        for (var k = 0; k < count; k++) {
          if (!childValid(start + k)) {
            out
              ..size = rowStart
              ..setNull(i);
            break;
          }
          if (k > 0) out.add(separator);
          out.add(readChild(start + k));
        }
      }
      out.ends[i] = out.size;
    }
    return out.build(valueType);
  })(args, null);
}

Object _binaryJoinElementWise(List<Object?> args, FunctionOptions? options) {
  const name = 'binary_join_element_wise';
  if (args.isEmpty) {
    throw ArrowInvalid(
      "VarArgs function '$name' needs at least 1 arguments but only 0 passed",
    );
  }
  final join = options == null
      ? const JoinOptions()
      : _option<JoinOptions>(name, options);
  final handling = join.nullHandling;
  if (!const ['emit_null', 'skip', 'replace'].contains(handling)) {
    throw ArgumentError('"$handling" is not a valid null handling');
  }
  return _chunkwise(name, args.length, (operands, length) {
    final type = operands.last.type;
    if (!_accepts(_Texts.both, type) || operands.any((o) => o.type != type)) {
      throw _noKernel(name, [for (final o in operands) o.type]);
    }
    final readers = [for (final o in operands) _byteReader(o.array)];
    final valid = [for (final o in operands) _validReader(o.array)];
    final replacement = _isUtf8Type(type)
        ? const Utf8Encoder().convert(join.nullReplacement)
        : Uint8List.fromList(join.nullReplacement.codeUnits);
    final out = _BytesOut(length);
    final last = operands.length - 1;
    for (var i = 0; i < length; i++) {
      final separatorRow = i * operands[last].stride;
      bool isValid(int k) => valid[k](i * operands[k].stride);
      if (!isValid(last) ||
          handling == 'emit_null' &&
              Iterable.generate(last).any((k) => !isValid(k))) {
        out.setNull(i);
        out.ends[i] = out.size;
        continue;
      }
      var first = true;
      for (var k = 0; k < last; k++) {
        final present = isValid(k);
        if (!present && handling == 'skip') continue;
        if (!first) out.add(readers[last](separatorRow));
        first = false;
        out.add(present ? readers[k](i * operands[k].stride) : replacement);
      }
      out.ends[i] = out.size;
    }
    return out.build(type);
  })(args, null);
}
