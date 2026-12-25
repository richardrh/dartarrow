part of 'core.dart';

// RE2 patterns, as Arrow's regex string functions use them, translated to
// Dart RegExp. Text columns match code points (RE2's UTF-8 mode); binary
// columns match bytes, each byte read as a Latin-1 character as RE2's
// Latin-1 mode does.

/// A compiled RE2 pattern: the Dart [regex] and the RE2 group [names]
/// (index 0 for the whole match; null for unnamed groups).
final class _Re2 {
  _Re2(this.regex, this.names, this.groups, this.spans, this.contextual);
  final RegExp regex;
  final List<String?> names;

  /// The Dart group of each RE2 group, and of a capture of all the text
  /// before it (when compiled for spans).
  final List<int> groups;
  final List<int> spans;

  /// Whether a match depends on the text before it (`^`, `\A`, `\b`, `\B`),
  /// so that matching a suffix differs from matching inside the whole.
  final bool contextual;
  int get groupCount => names.length - 1;
}

final Map<(String, bool, bool, bool, bool), _Re2> _re2Cache = {};

/// Compiles [pattern] for text ([utf8]) or binary input; a [literal] pattern
/// matches itself. Invalid patterns are an [ArrowInvalid].
_Re2 _re2(
  String pattern, {
  required bool utf8,
  bool ignoreCase = false,
  bool literal = false,
  bool spans = false,
}) {
  final key = (pattern, utf8, ignoreCase, literal, spans);
  final cached = _re2Cache[key];
  if (cached != null) return cached;
  final source = utf8
      ? pattern
      : String.fromCharCodes(const Utf8Encoder().convert(pattern));
  final translator = _Re2Translator(source, utf8, ignoreCase, spans);
  if (literal) {
    for (final c in source.runes) {
      translator._literal(c);
    }
  } else {
    translator.translate();
  }
  final RegExp regex;
  try {
    regex = RegExp(
      translator.out.toString(),
      unicode: utf8,
      caseSensitive: !translator.globalIgnoreCase,
    );
  } on FormatException catch (error) {
    throw ArrowInvalid('Invalid regular expression: ${error.message}');
  }
  if (_re2Cache.length > 256) _re2Cache.clear();
  return _re2Cache[key] = _Re2(
    regex,
    translator.names,
    translator.groups,
    translator.spans,
    translator.contextual,
  );
}

Never _badRegex(String message) =>
    throw ArrowInvalid('Invalid regular expression: $message');

final class _Re2Translator {
  _Re2Translator(String pattern, this.utf8, bool ignoreCase, this.withSpans)
    : cps = pattern.runes.toList() {
    // A leading flag group that sets i applies to the whole pattern.
    globalIgnoreCase = ignoreCase || _leadingIgnoreCase();
    flags = _Re2Flags(globalIgnoreCase ? false : ignoreCase);
  }

  final List<int> cps;
  final bool utf8;
  late final bool globalIgnoreCase;
  late _Re2Flags flags;
  final out = StringBuffer();
  final bool withSpans;
  final names = <String?>[null];
  final groups = [0];
  final spans = [0];
  var _dartGroups = 0;
  var contextual = false;
  var i = 0;

  /// Whether a repetition may follow what was emitted last.
  var canRepeat = false;

  bool _leadingIgnoreCase() {
    if (cps.length < 4 || cps[0] != 0x28 || cps[1] != 0x3F) return false;
    var j = 2;
    var on = true;
    var ignore = false;
    while (j < cps.length) {
      final c = cps[j];
      if (c == 0x29) return ignore;
      if (c == 0x2D) {
        on = false;
      } else if (c == 0x69) {
        ignore = on;
      } else if (!(c == 0x6D || c == 0x73 || c == 0x55)) {
        return false;
      }
      j++;
    }
    return false;
  }

  String _show(int from) => String.fromCharCodes(cps.sublist(from, i));

  void translate() {
    final stack = <_Re2Flags>[];
    while (i < cps.length) {
      final c = cps[i];
      switch (c) {
        case 0x5C: // backslash
          _escape();
        case 0x2E: // .
          i++;
          out.write(flags.dotAll ? r'[\s\S]' : r'[^\n]');
          canRepeat = true;
        case 0x5E: // ^
          i++;
          contextual = true;
          out.write(flags.multiLine ? r'(?:^|(?<=\n))' : '^');
          canRepeat = false;
        case 0x24: // $
          i++;
          out.write(flags.multiLine ? r'(?:$|(?=\n))' : r'$');
          canRepeat = false;
        case 0x7C: // |
          i++;
          out.write('|');
          canRepeat = false;
        case 0x28: // (
          final start = i;
          i++;
          stack.add(flags);
          if (i < cps.length && cps[i] == 0x3F) {
            i++;
            if (_groupName(start)) {
              _capture();
            } else if (_flagGroup(start, stack)) {
              continue;
            } else {
              out.write('(?:');
            }
          } else {
            names.add(null);
            _capture();
          }
          canRepeat = false;
        case 0x29: // )
          i++;
          if (stack.isEmpty) _badRegex('unexpected ): ${_whole()}');
          flags = stack.removeLast();
          out.write(')');
          canRepeat = true;
        case 0x5B: // [
          _class();
          canRepeat = true;
        case 0x2A || 0x2B || 0x3F: // * + ?
          _repeat(String.fromCharCode(c), i + 1);
        case 0x7B: // {
          final end = _counted();
          if (end == null) {
            i++;
            _literal(c);
          }
        default:
          i++;
          _literal(c);
      }
    }
    if (stack.isNotEmpty) _badRegex('missing ): ${_whole()}');
  }

  void _capture() {
    groups.add(++_dartGroups);
    if (withSpans) {
      out.write(r'((?<=^([\s\S]*))');
      spans.add(++_dartGroups);
    } else {
      out.write('(');
    }
  }

  String _whole() => String.fromCharCodes(cps);

  /// Parses `?P<name>` or `?<name>` after `(`; records the group.
  bool _groupName(int start) {
    var j = i;
    if (j < cps.length && cps[j] == 0x50) j++; // P
    if (j >= cps.length || cps[j] != 0x3C) {
      if (j > i) {
        i = j + 1;
        _badRegex('invalid named capture group: ${_show(start)}');
      }
      return false;
    }
    if (j + 1 < cps.length && (cps[j + 1] == 0x3D || cps[j + 1] == 0x21)) {
      i = j + 2;
      _badRegex('invalid perl operator: ${_show(start)}');
    }
    final close = cps.indexOf(0x3E, j);
    if (close < 0) {
      i = cps.length;
      _badRegex('invalid named capture group: ${_show(start)}');
    }
    final name = String.fromCharCodes(cps.sublist(j + 1, close));
    i = close + 1;
    if (name.isEmpty || !RegExp(r'^\w+$').hasMatch(name)) {
      _badRegex('invalid named capture group: ${_show(start)}');
    }
    names.add(name);
    return true;
  }

  /// Parses `?flags)` or `?flags:` after `(`; false for `?:` only.
  bool _flagGroup(int start, List<_Re2Flags> stack) {
    var on = true;
    var next = flags;
    var any = false;
    while (i < cps.length) {
      final c = cps[i++];
      switch (c) {
        case 0x69: // i
          next = next.copy(ignoreCase: on && !globalIgnoreCase);
        case 0x6D: // m
          next = next.copy(multiLine: on);
        case 0x73: // s
          next = next.copy(dotAll: on);
        case 0x55: // U
          next = next.copy(ungreedy: on);
        case 0x2D: // -
          if (!on) {
            _badRegex('invalid or unsupported Perl syntax: ${_show(start)}');
          }
          on = false;
          continue;
        case 0x3A: // :
          flags = next;
          return false;
        case 0x29: // )
          if (!any) _badRegex('missing argument to repetition operator: ?');
          stack.removeLast();
          flags = next;
          return true;
        default:
          if (c == 0x3D || c == 0x21 || c == 0x3C && i == start + 3) {
            _badRegex('invalid perl operator: ${_show(start)}');
          }
          _badRegex('invalid or unsupported Perl syntax: ${_show(start)}');
      }
      any = true;
    }
    _badRegex('missing ): ${_whole()}');
  }

  void _repeat(String op, int next) {
    final start = i;
    if (!canRepeat) {
      i = next;
      _badRegex('missing argument to repetition operator: ${_show(start)}');
    }
    i = next;
    var lazy = false;
    if (i < cps.length && cps[i] == 0x3F) {
      lazy = true;
      i++;
    }
    if (i < cps.length &&
        (cps[i] == 0x2A || cps[i] == 0x2B || cps[i] == 0x3F)) {
      i++;
      _badRegex('bad repetition operator: ${_show(start)}');
    }
    if (flags.ungreedy) lazy = !lazy;
    out.write(lazy ? '$op?' : op);
    canRepeat = false;
  }

  /// A `{n}`, `{n,}` or `{n,m}` repetition, or null if `{` is a literal.
  int? _counted() {
    final match = RegExp(r'^\{(\d+)(,(\d*))?\}').firstMatch(
      String.fromCharCodes(cps.sublist(i, math.min(cps.length, i + 24))),
    );
    if (match == null) return null;
    final start = i;
    final low = int.parse(match[1]!);
    final high = match[2] == null
        ? low
        : (match[3]!.isEmpty ? null : int.parse(match[3]!));
    final end = i + match[0]!.length;
    if (low > 1000 || (high != null && (high > 1000 || high < low))) {
      i = end;
      _badRegex('bad repetition operator: ${_show(start)}');
    }
    final text = match[2] == null ? '{$low}' : '{$low,${high ?? ''}}';
    _repeat(text, end);
    return end;
  }

  void _write(int c) => out.write(_esc(c));

  String _esc(int c) {
    if (c < 0x80 && _plainChar.hasMatch(String.fromCharCode(c))) {
      return String.fromCharCode(c);
    }
    if (c <= 0xFF) return '\\x${c.toRadixString(16).padLeft(2, '0')}';
    if (c <= 0xFFFF) return '\\u${c.toRadixString(16).padLeft(4, '0')}';
    return utf8 ? '\\u{${c.toRadixString(16)}}' : '\\uffff';
  }

  /// The case variants of [c] under a scoped `(?i)`.
  Set<int> _variants(int c) {
    final s = String.fromCharCode(c);
    return {
      c,
      for (final v in [s.toUpperCase(), s.toLowerCase()])
        if (v.runes.length == 1 && (utf8 || v.runes.single < 256))
          v.runes.single,
    };
  }

  void _literal(int c) {
    if (flags.ignoreCase) {
      final variants = _variants(c);
      if (variants.length > 1) {
        out.write('[');
        variants.forEach(_write);
        out.write(']');
        canRepeat = true;
        return;
      }
    }
    _write(c);
    canRepeat = true;
  }

  int _hex(int from, int to) {
    final text = String.fromCharCodes(cps.sublist(from, to));
    final value = int.tryParse(text, radix: 16);
    if (value == null || text.isEmpty) {
      _badRegex('invalid escape sequence: ${_show(from - 2)}');
    }
    return value;
  }

  /// One escaped code point, or a class as code point ranges.
  Object _escapeAtom({required bool inClass}) {
    final start = i;
    i++;
    if (i >= cps.length) _badRegex('trailing \\');
    final c = cps[i++];
    switch (c) {
      case >= 0x30 && <= 0x37:
        if (c != 0x30 && (i >= cps.length || cps[i] < 0x30 || cps[i] > 0x37)) {
          _badRegex('invalid escape sequence: ${_show(start)}');
        }
        var value = c - 0x30;
        for (var k = 0; k < 2 && i < cps.length; k++) {
          if (cps[i] < 0x30 || cps[i] > 0x37) break;
          value = value * 8 + cps[i++] - 0x30;
        }
        return value;
      case 0x78: // x
        if (i < cps.length && cps[i] == 0x7B) {
          final close = cps.indexOf(0x7D, i);
          if (close < 0) {
            i = cps.length;
            _badRegex('invalid escape sequence: ${_show(start)}');
          }
          final value = _hex(i + 1, close);
          i = close + 1;
          if (value > 0x10FFFF) {
            _badRegex('invalid escape sequence: ${_show(start)}');
          }
          return value;
        }
        if (i + 2 > cps.length) {
          i = cps.length;
          _badRegex('invalid escape sequence: ${_show(start)}');
        }
        i += 2;
        return _hex(i - 2, i);
      case 0x61:
        return 7;
      case 0x66:
        return 0x0C;
      case 0x74:
        return 9;
      case 0x6E:
        return 0x0A;
      case 0x72:
        return 0x0D;
      case 0x76:
        return 0x0B;
      case 0x64 || 0x44:
        return _Ranges.perl('d', negated: c == 0x44);
      case 0x73 || 0x53:
        return _Ranges.perl('s', negated: c == 0x53);
      case 0x77 || 0x57:
        return _Ranges.perl('w', negated: c == 0x57);
      case 0x70 || 0x50: // p P
        return _property(start, negated: c == 0x50);
      case 0x43: // C
        return _Ranges([0, utf8 ? 0x10FFFF : 0xFF]);
      default:
        if (c < 0x80 &&
            !RegExp('[0-9A-Za-z]').hasMatch(String.fromCharCode(c))) {
          return c;
        }
        if (!inClass) i = start;
        _badRegex('invalid escape sequence: ${_show(start)}');
    }
  }

  _Ranges _property(int start, {required bool negated}) {
    if (i >= cps.length) {
      _badRegex('invalid character class range: ${_show(start)}');
    }
    String name;
    if (cps[i] == 0x7B) {
      final close = cps.indexOf(0x7D, i);
      if (close < 0) {
        i = cps.length;
        _badRegex('missing closing ]: ${_show(start)}');
      }
      name = String.fromCharCodes(cps.sublist(i + 1, close));
      i = close + 1;
    } else {
      name = String.fromCharCode(cps[i++]);
    }
    if (name.startsWith('^')) {
      negated = !negated;
      name = name.substring(1);
    }
    if (name == 'Any') {
      return _Ranges([0, 0x10FFFF], negated: negated);
    }
    final property = RegExp(r'^[A-Z][a-z]?$').hasMatch(name)
        ? name
        : 'Script=$name';
    final RegExp test;
    try {
      test = RegExp('\\p{$property}', unicode: true);
    } on FormatException {
      _badRegex('invalid character class range: ${_show(start)}');
    }
    if (utf8) return _Ranges.property(property, negated: negated);
    // Latin-1 has no \p: list the bytes in the class.
    final bounds = <int>[];
    for (var c = 0; c < 256; c++) {
      if (test.hasMatch(String.fromCharCode(c))) bounds.addAll([c, c]);
    }
    return _Ranges(bounds, negated: negated);
  }

  void _escape() {
    if (i + 1 < cps.length) {
      switch (cps[i + 1]) {
        case 0x41: // \A
          i += 2;
          contextual = true;
          out.write('^');
          canRepeat = false;
          return;
        case 0x7A: // \z
          i += 2;
          out.write(r'$');
          canRepeat = false;
          return;
        case 0x62 || 0x42: // \b \B
          contextual = true;
          out.write(cps[i + 1] == 0x62 ? r'\b' : r'\B');
          i += 2;
          canRepeat = false;
          return;
        case 0x51: // \Q...\E
          i += 2;
          while (i < cps.length) {
            if (cps[i] == 0x5C && i + 1 < cps.length && cps[i + 1] == 0x45) {
              i += 2;
              return;
            }
            _literal(cps[i++]);
          }
          return;
        case 0x45: // a stray \E
          i += 2;
          return;
      }
    }
    final atom = _escapeAtom(inClass: false);
    if (atom is int) {
      _literal(atom);
    } else {
      out.write('[${(atom as _Ranges).toClassBody(_esc)}]');
      canRepeat = true;
    }
  }

  void _class() {
    final start = i;
    i++;
    var negated = false;
    if (i < cps.length && cps[i] == 0x5E) {
      negated = true;
      i++;
    }
    final items = <_Ranges>[];
    final ranges = <int>[];
    var first = true;
    while (true) {
      if (i >= cps.length) _badRegex('missing closing ]: ${_show(start)}');
      final c = cps[i];
      if (c == 0x5D && !first) {
        i++;
        break;
      }
      first = false;
      if (c == 0x5B && i + 1 < cps.length && cps[i + 1] == 0x3A) {
        final close = cps.indexOf(0x5D, i);
        final text = close < 0
            ? ''
            : String.fromCharCodes(cps.sublist(i + 2, close));
        if (text.endsWith(':')) {
          final name = text.substring(0, text.length - 1);
          final posix = _Ranges.posix(
            name.startsWith('^') ? name.substring(1) : name,
            negated: name.startsWith('^'),
          );
          if (posix == null) {
            i = close + 1;
            _badRegex('invalid character class range: [:$name:]');
          }
          items.add(posix);
          i = close + 1;
          continue;
        }
      }
      final low = _classAtom();
      if (low is _Ranges) {
        items.add(low);
        continue;
      }
      var high = low as int;
      if (i + 1 < cps.length && cps[i] == 0x2D && cps[i + 1] != 0x5D) {
        final dash = i;
        i++;
        final end = _classAtom();
        if (end is! int || end < low) {
          _badRegex(
            'invalid character class range: '
            '${String.fromCharCodes(cps.sublist(dash - 1, i))}',
          );
        }
        high = end;
      }
      ranges.addAll([low, high]);
      if (flags.ignoreCase && high - low < 2000) {
        for (var c = low; c <= high; c++) {
          for (final v in _variants(c)) {
            if (v != c) ranges.addAll([v, v]);
          }
        }
      }
    }
    final buffer = StringBuffer(negated ? '[^' : '[');
    for (var k = 0; k < ranges.length; k += 2) {
      buffer.write(_esc(ranges[k]));
      if (ranges[k + 1] != ranges[k]) buffer.write('-${_esc(ranges[k + 1])}');
    }
    for (final item in items) {
      buffer.write(item.toClassBody(_esc));
    }
    out.write(buffer..write(']'));
  }

  Object _classAtom() {
    final c = cps[i];
    if (c == 0x5C) return _escapeAtom(inClass: true);
    i++;
    return c;
  }
}

/// RE2 flags in scope.
final class _Re2Flags {
  const _Re2Flags(
    this.ignoreCase, {
    this.multiLine = false,
    this.dotAll = false,
    this.ungreedy = false,
  });
  final bool ignoreCase;
  final bool multiLine;
  final bool dotAll;
  final bool ungreedy;

  _Re2Flags copy({
    bool? ignoreCase,
    bool? multiLine,
    bool? dotAll,
    bool? ungreedy,
  }) => _Re2Flags(
    ignoreCase ?? this.ignoreCase,
    multiLine: multiLine ?? this.multiLine,
    dotAll: dotAll ?? this.dotAll,
    ungreedy: ungreedy ?? this.ungreedy,
  );
}

/// A set of code points: inclusive [bounds] pairs, or a Unicode property.
final class _Ranges {
  _Ranges(this.bounds, {this.negated = false}) : property = null;
  _Ranges.property(String this.property, {this.negated = false})
    : bounds = const [];

  factory _Ranges.perl(String name, {bool negated = false}) =>
      _Ranges(switch (name) {
        'd' => const [0x30, 0x39],
        's' => const [9, 10, 12, 13, 32, 32],
        _ => const [0x30, 0x39, 0x41, 0x5A, 0x5F, 0x5F, 0x61, 0x7A],
      }, negated: negated);

  static _Ranges? posix(String name, {bool negated = false}) {
    final bounds = switch (name) {
      'alnum' => const [0x30, 0x39, 0x41, 0x5A, 0x61, 0x7A],
      'alpha' => const [0x41, 0x5A, 0x61, 0x7A],
      'ascii' => const [0, 0x7F],
      'blank' => const [9, 9, 32, 32],
      'cntrl' => const [0, 0x1F, 0x7F, 0x7F],
      'digit' => const [0x30, 0x39],
      'graph' => const [0x21, 0x7E],
      'lower' => const [0x61, 0x7A],
      'print' => const [0x20, 0x7E],
      'punct' => const [0x21, 0x2F, 0x3A, 0x40, 0x5B, 0x60, 0x7B, 0x7E],
      'space' => const [9, 13, 32, 32],
      'upper' => const [0x41, 0x5A],
      'word' => const [0x30, 0x39, 0x41, 0x5A, 0x5F, 0x5F, 0x61, 0x7A],
      'xdigit' => const [0x30, 0x39, 0x41, 0x46, 0x61, 0x66],
      _ => null,
    };
    return bounds == null ? null : _Ranges(bounds, negated: negated);
  }

  final List<int> bounds;
  final String? property;
  final bool negated;

  List<int> get _effective {
    if (!negated) return bounds;
    final out = <int>[];
    var next = 0;
    for (var k = 0; k < bounds.length; k += 2) {
      if (bounds[k] > next) out.addAll([next, bounds[k] - 1]);
      next = bounds[k + 1] + 1;
    }
    if (next <= 0x10FFFF) out.addAll([next, 0x10FFFF]);
    return out;
  }

  String toClassBody(String Function(int) escape) {
    if (property != null) {
      return negated ? '\\P{$property}' : '\\p{$property}';
    }
    final b = _effective;
    return [
      for (var k = 0; k < b.length; k += 2)
        b[k] == b[k + 1] ? escape(b[k]) : '${escape(b[k])}-${escape(b[k + 1])}',
    ].join();
  }
}

final RegExp _plainChar = RegExp('[0-9A-Za-z_ ]');
