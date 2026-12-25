part of 'core.dart';

// Writing Parquet bytes: the Thrift compact protocol, the value and level
// encodings, checksums and split-block Bloom filters.

/// A growable byte buffer.
final class _PqSink {
  _PqSink([int capacity = 256]) : bytes = Uint8List(math.max(capacity, 16));

  Uint8List bytes;
  int length = 0;

  void _reserve(int extra) {
    if (length + extra <= bytes.length) return;
    var size = bytes.length * 2;
    while (size < length + extra) {
      size *= 2;
    }
    bytes = Uint8List(size)..setRange(0, length, bytes);
  }

  void byte(int value) {
    _reserve(1);
    bytes[length++] = value;
  }

  void add(Uint8List source, [int start = 0, int? end]) {
    end ??= source.length;
    _reserve(end - start);
    bytes.setRange(length, length + end - start, source, start);
    length += end - start;
  }

  void varint(int value) {
    _reserve(10);
    while (value & ~0x7f != 0) {
      bytes[length++] = (value & 0x7f) | 0x80;
      value >>>= 7;
    }
    bytes[length++] = value;
  }

  void zigzag(int value) => varint((value << 1) ^ (value >> 63));

  void int32(int value) {
    _reserve(4);
    for (var i = 0; i < 4; i++) {
      bytes[length++] = (value >> (8 * i)) & 0xff;
    }
  }

  void int64(int value) {
    _reserve(8);
    for (var i = 0; i < 8; i++) {
      bytes[length++] = (value >> (8 * i)) & 0xff;
    }
  }

  Uint8List take() => Uint8List.sublistView(bytes, 0, length);

  /// Writes a Thrift struct.
  void thrift(Map<int, _TValue?> fields) => _thriftWrite(this, fields);
}

// -------------------------------------------------------------- thrift --

/// Thrift compact protocol types.
const _tBool = 1, _tI8 = 3, _tI16 = 4, _tI32 = 5, _tI64 = 6, _tBinary = 8;
const _tList = 9, _tStruct = 12;

/// A value of a Thrift struct to write: a typed scalar, list or struct.
final class _TValue {
  const _TValue(this.type, this.value, [this.element = 0]);
  final int type;
  final Object value;

  /// The element type of a list.
  final int element;
}

_TValue _ti32(int v) => _TValue(_tI32, v);
_TValue _ti64(int v) => _TValue(_tI64, v);
_TValue _tbin(List<int> v) => _TValue(_tBinary, v);
_TValue _tstr(String v) => _TValue(_tBinary, utf8.encode(v));
_TValue _tbool(bool v) => _TValue(_tBool, v);
_TValue _tstruct(Map<int, _TValue?> fields) => _TValue(_tStruct, fields);
_TValue _tlist(int element, List<Object> values) =>
    _TValue(_tList, values, element);

/// Writes [fields] (ids ascending; null fields are skipped) as a struct.
void _thriftWrite(_PqSink sink, Map<int, _TValue?> fields) {
  var last = 0;
  final ids = fields.keys.toList()..sort();
  for (final id in ids) {
    final field = fields[id];
    if (field == null) continue;
    final type = field.type == _tBool
        ? (field.value as bool ? 1 : 2)
        : field.type;
    if (id > last && id - last <= 15) {
      sink.byte((id - last) << 4 | type);
    } else {
      sink
        ..byte(type)
        ..zigzag(id);
    }
    last = id;
    if (field.type != _tBool) {
      _thriftValue(
        sink,
        field.type,
        field.type == _tList ? field : field.value,
      );
    }
  }
  sink.byte(0);
}

void _thriftValue(_PqSink sink, int type, Object value) {
  switch (type) {
    case _tBool:
      sink.byte(value as bool ? 1 : 2);
    case _tI8:
      sink.byte((value as int) & 0xff);
    case _tI16 || _tI32 || _tI64:
      sink.zigzag(value as int);
    case _tBinary:
      final bytes = value as List<int>;
      sink
        ..varint(bytes.length)
        ..add(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
    case _tStruct:
      _thriftWrite(sink, value as Map<int, _TValue?>);
    case _tList:
      final v = value as _TValue;
      final items = v.value as List<Object>;
      if (items.length < 15) {
        sink.byte(items.length << 4 | v.element);
      } else {
        sink
          ..byte(0xf0 | v.element)
          ..varint(items.length);
      }
      for (final item in items) {
        _thriftValue(sink, v.element, item);
      }
  }
}

// ------------------------------------------------------------ encodings --

/// Bit width of unsigned [maximum].
int _pqBitWidth(int maximum) => maximum == 0 ? 0 : maximum.bitLength;

/// Appends [count] values from [values] at [from], [width] bits each, LSB
/// first, padded to whole bytes.
void _pqPack(_PqSink sink, Int32List values, int from, int count, int width) {
  var buffer = 0;
  var bits = 0;
  sink._reserve((count * width + 7) >> 3);
  for (var i = from; i < from + count; i++) {
    buffer |= values[i] << bits;
    bits += width;
    while (bits >= 8) {
      sink.bytes[sink.length++] = buffer & 0xff;
      buffer >>>= 8;
      bits -= 8;
    }
  }
  if (bits > 0) sink.bytes[sink.length++] = buffer & 0xff;
}

/// The RLE/bit-packed hybrid encoding of [count] values at [from].
void _pqHybridEncode(
  _PqSink sink,
  Int32List values,
  int from,
  int count,
  int width,
) {
  if (width == 0 || count == 0) {
    if (count > 0) sink.varint(count << 1);
    return;
  }
  final valueBytes = (width + 7) >> 3;
  final end = from + count;
  var literal = from; // Start of pending literal values.
  void flushLiterals(int to) {
    var n = to - literal;
    if (n == 0) return;
    final groups = (n + 7) >> 3;
    sink.varint(groups << 1 | 1);
    final padded = groups * 8;
    if (padded == n) {
      _pqPack(sink, values, literal, n, width);
    } else {
      final tmp = Int32List(padded)..setRange(0, n, values, literal);
      _pqPack(sink, tmp, 0, padded, width);
    }
    n = 0;
    literal = to;
  }

  var i = from;
  while (i < end) {
    final value = values[i];
    var run = i + 1;
    while (run < end && values[run] == value) {
      run++;
    }
    final length = run - i;
    final pending = i - literal;
    if (length >= 8 && pending % 8 == 0) {
      flushLiterals(i);
      sink.varint(length << 1);
      for (var b = 0; b < valueBytes; b++) {
        sink.byte((value >> (8 * b)) & 0xff);
      }
      i = run;
      literal = i;
    } else if (length >= 8 + (8 - pending % 8)) {
      i += 8 - pending % 8;
    } else {
      i = run;
    }
  }
  flushLiterals(end);
}

/// Levels of a v1 page: the hybrid encoding prefixed by its length.
void _pqLevelsV1(
  _PqSink sink,
  Int32List levels,
  int from,
  int count,
  int maximum,
) {
  final at = sink.length;
  sink.int32(0);
  _pqHybridEncode(sink, levels, from, count, _pqBitWidth(maximum));
  final size = sink.length - at - 4;
  for (var i = 0; i < 4; i++) {
    sink.bytes[at + i] = (size >> (8 * i)) & 0xff;
  }
}

/// DELTA_BINARY_PACKED of [values], with Arrow's 128-value blocks of four
/// miniblocks. Arithmetic wraps.
void _pqDeltaEncode(
  _PqSink sink,
  Int64List values,
  int from,
  int count, {
  bool int32 = false,
}) {
  const block = 128, miniblocks = 4, per = 32;
  sink
    ..varint(block)
    ..varint(miniblocks)
    ..varint(count)
    ..zigzag(count == 0 ? 0 : values[from]);
  if (count <= 1) return;
  final deltas = Int64List(block);
  final widths = Uint8List(miniblocks);
  for (var start = from + 1; start < from + count; start += block) {
    final n = math.min(block, from + count - start);
    var minimum = 0;
    for (var i = 0; i < n; i++) {
      var delta = values[start + i] - values[start + i - 1];
      if (int32) delta = delta.toSigned(32);
      deltas[i] = delta;
      if (i == 0 || delta < minimum) minimum = delta;
    }
    for (var i = n; i < block; i++) {
      deltas[i] = minimum;
    }
    for (var m = 0; m < miniblocks; m++) {
      var bits = 0;
      if (m * per < n) {
        var all = 0;
        for (var i = m * per; i < (m + 1) * per; i++) {
          all |= int32
              ? (deltas[i] - minimum) & 0xffffffff
              : deltas[i] - minimum;
        }
        bits = all < 0 ? 64 : _pqBitWidth(all);
      }
      widths[m] = bits;
    }
    sink
      ..zigzag(minimum)
      ..add(widths);
    for (var m = 0; m < miniblocks && m * per < n; m++) {
      final width = widths[m];
      if (width == 0) continue;
      sink._reserve(width * 4 + 8);
      var buffer = 0;
      var bits = 0;
      for (var i = m * per; i < (m + 1) * per; i++) {
        final v = int32
            ? (deltas[i] - minimum) & 0xffffffff
            : deltas[i] - minimum;
        for (var got = 0; got < width; got += 32) {
          final take = math.min(width - got, 32);
          buffer |= ((v >>> got) & ((1 << take) - 1)) << bits;
          bits += take;
          while (bits >= 8) {
            sink.bytes[sink.length++] = buffer & 0xff;
            buffer >>>= 8;
            bits -= 8;
          }
        }
      }
    }
  }
}

/// The physical values of one column chunk, dense (no nulls).
final class _PqData {
  _PqData.fixed(this.physical, this.width, this.fixed, this.count)
    : bytes = null,
      starts = null,
      ends = null;

  _PqData.binary(this.bytes, this.starts, this.ends)
    : physical = _pqByteArray,
      width = 0,
      fixed = null,
      count = starts!.length;

  final int physical;

  /// Bytes per value; booleans take one byte holding 0 or 1.
  final int width;
  final int count;

  /// [count] values of [width] bytes, little-endian (FLBA as stored).
  final Uint8List? fixed;

  /// Byte arrays: value i is `bytes[starts[i], ends[i])`.
  final Uint8List? bytes;
  final Int64List? starts;
  final Int64List? ends;

  bool get isBinary => physical == _pqByteArray;

  int lengthOf(int i) => ends![i] - starts![i];

  /// Bytes of [from, to) when PLAIN encoded.
  int plainSize(int from, int to) {
    if (physical == _pqBoolean) return (to - from + 7) >> 3;
    if (!isBinary) return (to - from) * width;
    var size = 4 * (to - from);
    for (var i = from; i < to; i++) {
      size += ends![i] - starts![i];
    }
    return size;
  }

  void plain(_PqSink sink, int from, int to) {
    if (physical == _pqBoolean) {
      final data = fixed!;
      final n = to - from;
      sink._reserve((n + 7) >> 3);
      for (var i = 0; i < n; i += 8) {
        var byte = 0;
        for (var k = 0; k < 8 && i + k < n; k++) {
          byte |= data[from + i + k] << k;
        }
        sink.bytes[sink.length++] = byte;
      }
    } else if (isBinary) {
      for (var i = from; i < to; i++) {
        sink
          ..int32(ends![i] - starts![i])
          ..add(bytes!, starts![i], ends![i]);
      }
    } else {
      sink.add(fixed!, from * width, to * width);
    }
  }

  /// Values of an INT32 or INT64 column as 64-bit integers.
  Int64List integers(int from, int to) {
    final out = Int64List(to - from);
    final data = ByteData.sublistView(fixed!);
    for (var i = from; i < to; i++) {
      out[i - from] = width == 4
          ? data.getInt32(i * 4, Endian.little)
          : data.getInt64(i * 8, Endian.little);
    }
    return out;
  }

  void encode(_PqSink sink, int encoding, int from, int to) {
    final n = to - from;
    switch (encoding) {
      case 0:
        plain(sink, from, to);
      case 3: // Booleans.
        final levels = Int32List(n)..setRange(0, n, fixed!, from);
        _pqLevelsV1(sink, levels, 0, n, 1);
      case 5:
        _pqDeltaEncode(sink, integers(from, to), 0, n, int32: width == 4);
      case 6:
        final lengths = Int64List(n);
        for (var i = 0; i < n; i++) {
          lengths[i] = lengthOf(from + i);
        }
        _pqDeltaEncode(sink, lengths, 0, n);
        for (var i = from; i < to; i++) {
          sink.add(bytes!, starts![i], ends![i]);
        }
      case 7:
        final prefixes = Int64List(n);
        final suffixes = Int64List(n);
        Uint8List source(int i) => isBinary ? bytes! : fixed!;
        int start(int i) => isBinary ? starts![i] : i * width;
        int length(int i) => isBinary ? lengthOf(i) : width;
        for (var i = from; i < to; i++) {
          var prefix = 0;
          if (i > from) {
            final a = source(i), b = source(i - 1);
            final sa = start(i), sb = start(i - 1);
            final limit = math.min(length(i), length(i - 1));
            while (prefix < limit && a[sa + prefix] == b[sb + prefix]) {
              prefix++;
            }
          }
          prefixes[i - from] = prefix;
          suffixes[i - from] = length(i) - prefix;
        }
        _pqDeltaEncode(sink, prefixes, 0, n);
        _pqDeltaEncode(sink, suffixes, 0, n);
        for (var i = from; i < to; i++) {
          final s = start(i);
          sink.add(source(i), s + prefixes[i - from], s + length(i));
        }
      case 9:
        final data = fixed!;
        sink._reserve(n * width);
        for (var b = 0; b < width; b++) {
          for (var i = from; i < to; i++) {
            sink.bytes[sink.length++] = data[i * width + b];
          }
        }
    }
  }
}

// ------------------------------------------------------------ checksums --

final Uint32List _pqCrcTable = () {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = c & 1 != 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c;
  }
  return table;
}();

/// CRC-32 (as zlib) of [bytes], as a signed 32-bit integer like Thrift's.
int _pqCrc32(Uint8List bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc = _pqCrcTable[(crc ^ byte) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff).toSigned(32);
}

// --------------------------------------------------------- bloom filter --

const _xxP1 = -7046029288634856825; // 0x9E3779B185EBCA87
const _xxP2 = -4417276706812531889; // 0xC2B2AE3D27D4EB4F
const _xxP3 = 1609587929392839161; // 0x165667B19E3779F9
const _xxP4 = -8796714831421723037; // 0x85EBCA77C2B2AE63
const _xxP5 = 2870177450012600261; // 0x27D4EB2F165667C5

int _rotl(int x, int r) => (x << r) | (x >>> (64 - r));

int _xxRound(int acc, int input) => _rotl(acc + input * _xxP2, 31) * _xxP1;

int _xxMerge(int acc, int value) => (acc ^ _xxRound(0, value)) * _xxP1 + _xxP4;

/// XXH64 with seed 0 of `bytes[start, end)`.
int _xxHash64(Uint8List bytes, int start, int end) {
  final data = ByteData.sublistView(bytes);
  final length = end - start;
  var p = start;
  int hash;
  if (length >= 32) {
    var v1 = _xxP1 + _xxP2, v2 = _xxP2, v3 = 0, v4 = -_xxP1;
    for (; p + 32 <= end; p += 32) {
      v1 = _xxRound(v1, data.getInt64(p, Endian.little));
      v2 = _xxRound(v2, data.getInt64(p + 8, Endian.little));
      v3 = _xxRound(v3, data.getInt64(p + 16, Endian.little));
      v4 = _xxRound(v4, data.getInt64(p + 24, Endian.little));
    }
    hash = _rotl(v1, 1) + _rotl(v2, 7) + _rotl(v3, 12) + _rotl(v4, 18);
    hash = _xxMerge(hash, v1);
    hash = _xxMerge(hash, v2);
    hash = _xxMerge(hash, v3);
    hash = _xxMerge(hash, v4);
  } else {
    hash = _xxP5;
  }
  hash += length;
  for (; p + 8 <= end; p += 8) {
    hash ^= _xxRound(0, data.getInt64(p, Endian.little));
    hash = _rotl(hash, 27) * _xxP1 + _xxP4;
  }
  if (p + 4 <= end) {
    hash ^= data.getUint32(p, Endian.little) * _xxP1;
    hash = _rotl(hash, 23) * _xxP2 + _xxP3;
    p += 4;
  }
  for (; p < end; p++) {
    hash ^= bytes[p] * _xxP5;
    hash = _rotl(hash, 11) * _xxP1;
  }
  hash ^= hash >>> 33;
  hash *= _xxP2;
  hash ^= hash >>> 29;
  hash *= _xxP3;
  hash ^= hash >>> 32;
  return hash;
}

const _pqBloomSalts = [
  0x47b6137b,
  0x44974d91,
  0x8824ad5b,
  0xa2b7289d,
  0x705495c7,
  0x2df1424b,
  0x9efc4947,
  0x5c6bfb31,
];

/// The hashes of the distinct values `[from, to)` of [data], in their
/// PLAIN form.
Set<int> _pqHashes(_PqData data, int from, int to) {
  final hashes = <int>{};
  if (data.isBinary) {
    for (var i = from; i < to; i++) {
      hashes.add(_xxHash64(data.bytes!, data.starts![i], data.ends![i]));
    }
  } else {
    final w = data.width;
    for (var i = from; i < to; i++) {
      hashes.add(_xxHash64(data.fixed!, i * w, (i + 1) * w));
    }
  }
  return hashes;
}

/// A split-block Bloom filter, as Arrow C++'s `BlockSplitBloomFilter`, sized
/// for at most `ndv` distinct values.
final class _PqBloom {
  factory _PqBloom(int ndv, double fpp) {
    const minimum = 32, maximum = 128 * 1024 * 1024;
    final m = -8.0 * ndv / math.log(1 - math.pow(fpp, 1.0 / 8));
    var bits = m < 0 || m > maximum * 8 ? maximum * 8 : m.toInt();
    if (bits < minimum * 8) bits = minimum * 8;
    if (bits & (bits - 1) != 0) bits = 1 << bits.bitLength;
    return _PqBloom._(Uint32List(bits >> 5));
  }

  _PqBloom._(this.words);
  final Uint32List words;

  void insert(int hash) {
    final blocks = words.length >> 3;
    final block = (((hash >>> 32) * blocks) >>> 32) * 8;
    final key = hash & 0xffffffff;
    for (var i = 0; i < 8; i++) {
      final bit = ((key * _pqBloomSalts[i]) & 0xffffffff) >>> 27;
      words[block + i] |= 1 << bit;
    }
  }

  bool check(int hash) {
    final blocks = words.length >> 3;
    final block = (((hash >>> 32) * blocks) >>> 32) * 8;
    final key = hash & 0xffffffff;
    for (var i = 0; i < 8; i++) {
      final bit = ((key * _pqBloomSalts[i]) & 0xffffffff) >>> 27;
      if (words[block + i] & (1 << bit) == 0) return false;
    }
    return true;
  }

  Uint8List get bytes => words.buffer.asUint8List(0, words.length * 4);
}
