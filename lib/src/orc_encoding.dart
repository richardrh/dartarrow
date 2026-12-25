part of 'core.dart';

// ORC's run-length encodings: byte RLE, boolean RLE, and integer RLE
// versions 1 and 2, decoded into typed lists and encoded from them.

/// [count] bytes of byte RLE.
Uint8List _orcByteRle(Uint8List bytes, int count) {
  final out = Uint8List(count);
  final reader = _OrcBytes(bytes);
  var n = 0;
  while (n < count) {
    final control = reader.byte();
    if (control < 128) {
      final length = math.min(control + 3, count - n);
      out.fillRange(n, n + length, reader.byte());
      n += length;
    } else {
      final length = math.min(256 - control, count - n);
      out.setRange(n, n + length, reader.take(length));
      n += length;
    }
  }
  return out;
}

/// [count] booleans of boolean RLE as an LSB-first Arrow bitmap.
Uint8List _orcBits(Uint8List bytes, int count) {
  final packed = _orcByteRle(bytes, (count + 7) >> 3);
  for (var i = 0; i < packed.length; i++) {
    var b = packed[i];
    // ORC packs bits most significant first.
    b = (b & 0xf0) >> 4 | (b & 0x0f) << 4;
    b = (b & 0xcc) >> 2 | (b & 0x33) << 2;
    packed[i] = (b & 0xaa) >> 1 | (b & 0x55) << 1;
  }
  if (count & 7 != 0) packed[packed.length - 1] &= (1 << (count & 7)) - 1;
  return packed;
}

int _orcUnzigzag(int v) => (v >>> 1) ^ -(v & 1);

const _orcWidths = [
  1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, //
  21, 22, 23, 24, 26, 28, 30, 32, 40, 48, 56, 64,
];

/// [count] integers of integer RLE [version] 1 or 2.
Int64List _orcInts(Uint8List bytes, int count, bool signed, int version) {
  final out = Int64List(count);
  final reader = _OrcBytes(bytes);
  var n = 0;
  int value(int v) => signed ? _orcUnzigzag(v) : v;
  if (version == 1) {
    while (n < count) {
      final control = reader.byte();
      if (control < 128) {
        final length = control + 3;
        final delta = reader.byte().toSigned(8);
        var v = value(reader.varint());
        for (var i = 0; i < length && n < count; i++, v += delta) {
          out[n++] = v;
        }
      } else {
        for (var i = 256 - control; i > 0 && n < count; i--) {
          out[n++] = value(reader.varint());
        }
      }
    }
    return out;
  }
  while (n < count) {
    final head = reader.byte();
    switch (head >> 6) {
      case 0:
        final width = (head >> 3 & 7) + 1;
        final repeat = (head & 7) + 3;
        var v = 0;
        for (var i = 0; i < width; i++) {
          v = v << 8 | reader.byte();
        }
        v = value(v);
        for (var i = 0; i < repeat && n < count; i++) {
          out[n++] = v;
        }
      case 1:
        final width = _orcWidths[head >> 1 & 31];
        final length = ((head & 1) << 8 | reader.byte()) + 1;
        final start = n;
        n = _orcUnpack(reader, out, n, length, width, count);
        if (signed) {
          for (var i = start; i < n; i++) {
            out[i] = _orcUnzigzag(out[i]);
          }
        }
      case 2:
        final width = _orcWidths[head >> 1 & 31];
        final length = ((head & 1) << 8 | reader.byte()) + 1;
        final third = reader.byte();
        final baseWidth = (third >> 5) + 1;
        final patchWidth = _orcWidths[third & 31];
        final fourth = reader.byte();
        final gapWidth = (fourth >> 5) + 1;
        final patches = fourth & 31;
        var base = 0;
        for (var i = 0; i < baseWidth; i++) {
          base = base << 8 | reader.byte();
        }
        final sign = 1 << (baseWidth * 8 - 1);
        if (base & sign != 0) base = -(base & ~sign);
        final values = Int64List(length);
        _orcUnpack(reader, values, 0, length, width, length);
        if (gapWidth + patchWidth > 64) {
          throw const FormatException('Invalid ORC patched base widths');
        }
        final list = Int64List(patches);
        final entryWidth = _orcWidths[_orcWidthCode(gapWidth + patchWidth)];
        _orcUnpack(reader, list, 0, patches, entryWidth, patches);
        var index = 0;
        for (final entry in list) {
          index += entry >>> patchWidth;
          final patch = patchWidth == 64
              ? entry
              : entry & ((1 << patchWidth) - 1);
          if (patch == 0) continue;
          if (index >= length) {
            throw const FormatException('ORC patch past its run');
          }
          values[index] |= width >= 64 ? 0 : patch << width;
        }
        for (var i = 0; i < length && n < count; i++) {
          out[n++] = values[i] + base;
        }
      default:
        final code = head >> 1 & 31;
        final width = code == 0 ? 0 : _orcWidths[code];
        final length = ((head & 1) << 8 | reader.byte()) + 1;
        var v = value(reader.varint());
        final delta = _orcUnzigzag(reader.varint());
        if (n < count) out[n++] = v;
        if (width == 0) {
          for (var i = 1; i < length && n < count; i++) {
            out[n++] = v += delta;
          }
        } else if (length > 1) {
          if (n < count) out[n++] = v += delta;
          final deltas = Int64List(math.max(0, length - 2));
          _orcUnpack(reader, deltas, 0, length - 2, width, length - 2);
          for (var i = 0; i < deltas.length && n < count; i++) {
            out[n++] = v = delta < 0 ? v - deltas[i] : v + deltas[i];
          }
        }
    }
  }
  return out;
}

/// The closest width code of at least [bits] bits.
int _orcWidthCode(int bits) {
  for (var i = 0; i < _orcWidths.length; i++) {
    if (_orcWidths[i] >= bits) return i;
  }
  return _orcWidths.length - 1;
}

/// Unpacks [length] big-endian values of [width] bits into [out] from [n],
/// keeping at most [count] values; returns the new end.
int _orcUnpack(
  _OrcBytes reader,
  Int64List out,
  int n,
  int length,
  int width,
  int count,
) {
  final bytes = reader.take((length * width + 7) >> 3);
  var bit = 0;
  for (var i = 0; i < length; i++) {
    var v = 0;
    var left = width;
    while (left > 0) {
      final byte = bytes[bit >> 3];
      final free = 8 - (bit & 7);
      final take = math.min(free, left);
      v = v << take | (byte >> (free - take)) & ((1 << take) - 1);
      left -= take;
      bit += take;
    }
    if (n < count) out[n++] = v;
  }
  return n;
}

// ------------------------------------------------------------ encoders --

void _orcPutByteRle(BytesBuilder out, Uint8List values) {
  var i = 0;
  final n = values.length;
  while (i < n) {
    var run = 1;
    while (i + run < n && run < 130 && values[i + run] == values[i]) {
      run++;
    }
    if (run >= 3) {
      out
        ..addByte(run - 3)
        ..addByte(values[i]);
      i += run;
      continue;
    }
    var end = i;
    while (end < n && end - i < 128) {
      if (end + 2 < n &&
          values[end] == values[end + 1] &&
          values[end] == values[end + 2]) {
        break;
      }
      end++;
    }
    out
      ..addByte(256 - (end - i))
      ..add(Uint8List.sublistView(values, i, end));
    i = end;
  }
}

/// [count] bits of the LSB-first [bits] from bit [offset] as boolean RLE.
void _orcPutBits(BytesBuilder out, Uint8List bits, int offset, int count) {
  final packed = Uint8List((count + 7) >> 3);
  for (var i = 0; i < count; i++) {
    final j = offset + i;
    if (bits[j >> 3] & (1 << (j & 7)) != 0) {
      packed[i >> 3] |= 0x80 >> (i & 7);
    }
  }
  _orcPutByteRle(out, packed);
}

void _orcPutVarint(BytesBuilder out, int value) {
  while (value & ~0x7f != 0) {
    out.addByte((value & 0x7f) | 0x80);
    value >>>= 7;
  }
  out.addByte(value);
}

int _orcZigzag(int v) => (v << 1) ^ (v >> 63);

/// Integer RLE version 1.
void _orcPutIntsV1(BytesBuilder out, Int64List values, bool signed) {
  int raw(int v) => signed ? _orcZigzag(v) : v;
  var i = 0;
  final n = values.length;
  int runAt(int at) {
    if (at + 2 >= n) return 1;
    final delta = values[at + 1] - values[at];
    if (delta < -128 || delta > 127) return 1;
    var run = 2;
    while (at + run < n &&
        run < 130 &&
        values[at + run] - values[at + run - 1] == delta) {
      run++;
    }
    return run;
  }

  while (i < n) {
    final run = runAt(i);
    if (run >= 3) {
      out
        ..addByte(run - 3)
        ..addByte((values[i + 1] - values[i]) & 0xff);
      _orcPutVarint(out, raw(values[i]));
      i += run;
      continue;
    }
    var end = i + 1;
    while (end < n && end - i < 128 && runAt(end) < 3) {
      end++;
    }
    out.addByte(256 - (end - i));
    for (var k = i; k < end; k++) {
      _orcPutVarint(out, raw(values[k]));
    }
    i = end;
  }
}

/// Integer RLE version 2 with short repeat, delta and direct runs.
void _orcPutIntsV2(BytesBuilder out, Int64List values, bool signed) {
  int raw(int v) => signed ? _orcZigzag(v) : v;
  final n = values.length;
  var i = 0;
  while (i < n) {
    // An arithmetic run (deltas equal, including zero).
    var run = 1;
    if (i + 1 < n) {
      final delta = values[i + 1] - values[i];
      run = 2;
      while (i + run < n &&
          run < 512 &&
          values[i + run] - values[i + run - 1] == delta) {
        run++;
      }
      if (run >= 3 && delta == 0 && run <= 10) {
        final v = raw(values[i]);
        final width = v < 0 ? 8 : math.max(1, (v.bitLength + 7) >> 3);
        out.addByte((width - 1) << 3 | (run - 3));
        for (var b = width - 1; b >= 0; b--) {
          out.addByte(v >>> (b * 8) & 0xff);
        }
        i += run;
        continue;
      }
      if (run >= 3) {
        out
          ..addByte(0xc0 | (run - 1) >> 8)
          ..addByte((run - 1) & 0xff);
        _orcPutVarint(out, raw(values[i]));
        _orcPutVarint(out, _orcZigzag(delta));
        i += run;
        continue;
      }
    }
    // Direct: values up to the next run of three repeats, at most 512.
    var end = i + 1;
    while (end < n && end - i < 512) {
      if (end + 2 < n &&
          values[end] == values[end + 1] &&
          values[end] == values[end + 2]) {
        break;
      }
      end++;
    }
    var bits = 1;
    for (var k = i; k < end; k++) {
      final v = raw(values[k]);
      final b = v < 0 ? 64 : v.bitLength;
      if (b > bits) bits = b;
    }
    final code = _orcWidthCode(bits);
    final width = _orcWidths[code];
    final length = end - i - 1;
    out
      ..addByte(0x40 | code << 1 | length >> 8)
      ..addByte(length & 0xff);
    final packed = Uint8List(((end - i) * width + 7) >> 3);
    var bit = 0;
    for (var k = i; k < end; k++) {
      final v = raw(values[k]);
      for (var left = width; left > 0;) {
        final free = 8 - (bit & 7);
        final take = math.min(free, left);
        final part = (v >>> (left - take)) & ((1 << take) - 1);
        packed[bit >> 3] |= part << (free - take);
        left -= take;
        bit += take;
      }
    }
    out.add(packed);
    i = end;
  }
}
