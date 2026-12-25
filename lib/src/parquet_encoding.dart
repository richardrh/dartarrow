part of 'core.dart';

// Parquet pages: levels, and values in every encoding of
// https://parquet.apache.org/docs/file-format/data-pages/encodings/. Values
// are collected densely, without slots for nulls, in their physical type.

const _pqTruncated = FormatException('Truncated Parquet page');

/// Copies [source] into a list of at least [length] items.
Uint8List _pqGrow(Uint8List source, int used, int length) =>
    length <= source.length
    ? source
    : (Uint8List(math.max(length, source.length * 2))
        ..setRange(0, used, source));

/// Unpacks [count] little-endian values of [width] (1 to 32) bits.
void _pqUnpack(
  Uint8List bytes,
  int position,
  int width,
  Int32List out,
  int at,
  int count,
) {
  final mask = (1 << width) - 1;
  var buffer = 0;
  var bits = 0;
  for (final end = at + count; at < end; at++) {
    while (bits < width) {
      buffer |= bytes[position++] << bits;
      bits += 8;
    }
    out[at] = buffer & mask;
    buffer >>>= width;
    bits -= width;
  }
}

/// Decodes [count] values of the RLE/bit-packed hybrid in `[start, end)`.
void _pqHybrid(
  Uint8List bytes,
  int start,
  int end,
  int width,
  Int32List out,
  int at,
  int count,
) {
  final stop = at + count;
  if (width == 0) return out.fillRange(at, stop, 0);
  if (width > 32) throw FormatException('Invalid Parquet bit width $width');
  final valueBytes = (width + 7) >> 3;
  var position = start;
  while (at < stop) {
    var header = 0;
    for (var shift = 0; ; shift += 7) {
      if (position >= end || shift > 35) throw _pqTruncated;
      final byte = bytes[position++];
      header |= (byte & 0x7f) << shift;
      if (byte < 0x80) break;
    }
    if (header & 1 == 0) {
      if (position + valueBytes > end) throw _pqTruncated;
      var value = 0;
      for (var i = 0; i < valueBytes; i++) {
        value |= bytes[position++] << (8 * i);
      }
      final next = math.min(stop, at + (header >> 1));
      out.fillRange(at, next, value);
      at = next;
    } else {
      final size = (header >> 1) * width;
      final take = math.min(stop - at, (header >> 1) * 8);
      if (position + ((take * width + 7) >> 3) > end) throw _pqTruncated;
      _pqUnpack(bytes, position, width, out, at, take);
      position += size;
      at += take;
    }
  }
}

/// Decodes [count] DELTA_BINARY_PACKED values from [reader], leaving it after
/// them. Arithmetic wraps, as the encoding requires.
Int64List _pqDelta(_ThriftReader reader, int count) {
  final blockSize = reader._varint();
  final miniblocks = reader._varint();
  final total = reader._varint();
  var value = reader._zigzag();
  final perMiniblock = miniblocks <= 0 ? 0 : blockSize ~/ miniblocks;
  if (perMiniblock <= 0 || perMiniblock % 8 != 0 || total != count) {
    throw const FormatException('Invalid Parquet delta encoding');
  }
  final out = Int64List(count);
  if (count == 0) return out;
  final bytes = reader.bytes;
  out[0] = value;
  var at = 1;
  while (at < count) {
    final minimum = reader._zigzag();
    final widths = reader.position;
    reader.position += reader._size(miniblocks);
    for (var m = 0; m < miniblocks && at < count; m++) {
      final width = bytes[widths + m];
      if (width > 64) throw FormatException('Invalid Parquet bit width $width');
      final take = math.min(perMiniblock, count - at);
      if (((take * width + 7) >> 3) > bytes.length - reader.position) {
        throw _pqTruncated;
      }
      var position = reader.position;
      var bit = 0;
      for (var i = 0; i < take; i++) {
        var delta = 0;
        for (var got = 0; got < width;) {
          final part = math.min(8 - bit, width - got);
          delta |= ((bytes[position] >> bit) & ((1 << part) - 1)) << got;
          got += part;
          bit += part;
          if (bit == 8) {
            bit = 0;
            position++;
          }
        }
        out[at++] = value += delta + minimum;
      }
      reader.position = math.min(
        bytes.length,
        reader.position + width * (perMiniblock >> 3),
      );
    }
  }
  return out;
}

/// Growable values of one physical type.
final class _PqValues {
  /// [width] is the bytes per value: 0 for BYTE_ARRAY; a BOOLEAN takes one
  /// here, holding 0 or 1.
  _PqValues(this.physical, this.width);

  final int physical;
  final int width;
  int count = 0;

  /// Bytes of all values.
  Uint8List data = Uint8List(0);
  int size = 0;

  /// The end of each BYTE_ARRAY value in [data].
  Int64List ends = Int64List(0);

  /// Dictionary page, and the positions in it when [keepIndices] is set and
  /// every page so far used it; [count] values are then not in [data].
  _PqValues? dictionary;
  bool keepIndices = false;
  Int32List indices = Int32List(0);

  bool get _isBytes => physical == _pqByteArray;

  void _reserveData(int extra) => data = _pqGrow(data, size, size + extra);

  void _reserveEnds(int extra) {
    if (count + extra <= ends.length) return;
    ends = Int64List(math.max(count + extra, ends.length * 2))
      ..setRange(0, count, ends);
  }

  void add(int encoding, Uint8List page, int n) {
    if (n == 0) return;
    if (encoding == 2 || encoding == 8) return _addIndices(page, n);
    if (keepIndices) _materialize();
    switch (encoding) {
      case 0:
        addPlain(page, n);
      case 3 when physical == _pqBoolean:
        if (page.length < 4) throw _pqTruncated;
        final size = ByteData.sublistView(page).getUint32(0, Endian.little);
        if (size > page.length - 4) throw _pqTruncated;
        final values = Int32List(n);
        _pqHybrid(page, 4, 4 + size, 1, values, 0, n);
        _reserveData(n);
        data.setRange(this.size, this.size + n, values);
        this.size += n;
        count += n;
      case 5 when physical == _pqInt32 || physical == _pqInt64:
        final values = _pqDelta(_ThriftReader(page), n);
        _reserveData(n * width);
        if (width == 8) {
          Int64List.view(data.buffer, size, n).setAll(0, values);
        } else {
          Int32List.view(data.buffer, size, n).setAll(0, values);
        }
        size += n * width;
        count += n;
      case 6 when _isBytes:
        final reader = _ThriftReader(page);
        _addLengths(_pqDelta(reader, n), page, reader.position);
      case 7 when _isBytes || physical == _pqFixed:
        _addPrefixed(page, n);
      case 9 when !_isBytes && physical != _pqBoolean:
        final stride = page.length ~/ width;
        if (stride < n) throw _pqTruncated;
        _reserveData(n * width);
        for (var b = 0; b < width; b++) {
          final from = b * stride;
          for (var i = 0, to = size + b; i < n; i++, to += width) {
            data[to] = page[from + i];
          }
        }
        size += n * width;
        count += n;
      default:
        throw ArrowNotImplementedError(
          'Parquet encoding ${_pqEncodings[encoding] ?? encoding} of '
          '${_pqPhysicalTypes[physical]}',
        );
    }
  }

  void addPlain(Uint8List page, int n) {
    if (_isBytes) {
      _reserveEnds(n);
      _reserveData(page.length);
      final lengths = ByteData.sublistView(page);
      var position = 0;
      for (var i = 0; i < n; i++) {
        if (position + 4 > page.length) throw _pqTruncated;
        final length = lengths.getUint32(position, Endian.little);
        position += 4;
        if (length > page.length - position) throw _pqTruncated;
        data.setRange(size, size + length, page, position);
        position += length;
        ends[count++] = size += length;
      }
      return;
    }
    if (physical == _pqBoolean) {
      if (n > page.length * 8) throw _pqTruncated;
      _reserveData(n);
      for (var i = 0; i < n; i++) {
        data[size + i] = (page[i >> 3] >> (i & 7)) & 1;
      }
    } else {
      if (n > page.length ~/ width) throw _pqTruncated;
      _reserveData(n * width);
      data.setRange(size, size + n * width, page);
    }
    size += n * width;
    count += n;
  }

  /// Values of [lengths] stored back to back from [position].
  void _addLengths(Int64List lengths, Uint8List page, int position) {
    _reserveEnds(lengths.length);
    _reserveData(page.length - position);
    final start = position;
    for (final length in lengths) {
      if (length < 0 || length > page.length - position) throw _pqTruncated;
      position += length;
      ends[count++] = size + position - start;
    }
    data.setRange(size, size + position - start, page, start);
    size += position - start;
  }

  /// DELTA_BYTE_ARRAY: each value repeats a prefix of the previous one.
  void _addPrefixed(Uint8List page, int n) {
    final reader = _ThriftReader(page);
    final prefixes = _pqDelta(reader, n);
    final suffixes = _pqDelta(reader, n);
    var position = reader.position;
    if (_isBytes) _reserveEnds(n);
    var previous = 0;
    var previousLength = 0;
    for (var i = 0; i < n; i++) {
      final prefix = prefixes[i];
      final suffix = suffixes[i];
      final length = prefix + suffix;
      if (prefix < 0 ||
          prefix > previousLength ||
          suffix < 0 ||
          suffix > page.length - position ||
          !_isBytes && length != width) {
        throw const FormatException('Invalid Parquet delta byte array');
      }
      _reserveData(length);
      data
        ..setRange(size, size + prefix, data, previous)
        ..setRange(size + prefix, size + length, page, position);
      position += suffix;
      previous = size;
      previousLength = length;
      size += length;
      if (_isBytes) ends[count] = size;
      count++;
    }
  }

  void _addIndices(Uint8List page, int n) {
    final dictionary = this.dictionary;
    if (dictionary == null) {
      throw const FormatException('Parquet page has no dictionary');
    }
    if (page.isEmpty) throw _pqTruncated;
    final at = keepIndices ? count : 0;
    if (at + n > indices.length) {
      indices = Int32List(math.max(at + n, indices.length * 2))
        ..setRange(0, at, indices);
    }
    _pqHybrid(page, 1, page.length, page[0], indices, at, n);
    final limit = dictionary.count;
    for (var i = at; i < at + n; i++) {
      if (indices[i] < 0 || indices[i] >= limit) {
        throw const FormatException('Parquet dictionary index out of bounds');
      }
    }
    if (keepIndices) {
      count += n;
    } else {
      _gather(dictionary, n);
    }
  }

  /// Appends the [n] values of [from] at [indices].
  void _gather(_PqValues from, int n) {
    if (_isBytes) {
      var total = 0;
      for (var i = 0; i < n; i++) {
        final k = indices[i];
        total += from.ends[k] - (k == 0 ? 0 : from.ends[k - 1]);
      }
      _reserveEnds(n);
      _reserveData(total);
      for (var i = 0; i < n; i++) {
        final k = indices[i];
        final start = k == 0 ? 0 : from.ends[k - 1];
        final next = size + from.ends[k] - start;
        data.setRange(size, next, from.data, start);
        ends[count++] = size = next;
      }
      return;
    }
    _reserveData(n * width);
    switch (width) {
      case 4:
        final source = Int32List.view(from.data.buffer, 0, from.count);
        final out = Int32List.view(data.buffer, size, n);
        for (var i = 0; i < n; i++) {
          out[i] = source[indices[i]];
        }
      case 8:
        final source = Int64List.view(from.data.buffer, 0, from.count);
        final out = Int64List.view(data.buffer, size, n);
        for (var i = 0; i < n; i++) {
          out[i] = source[indices[i]];
        }
      default:
        for (var i = 0; i < n; i++) {
          final to = size + i * width;
          data.setRange(to, to + width, from.data, indices[i] * width);
        }
    }
    size += n * width;
    count += n;
  }

  /// Leaves dictionary form after a page that does not use it.
  void _materialize() {
    keepIndices = false;
    final n = count;
    count = 0;
    if (n != 0) _gather(dictionary!, n);
  }
}

/// A decoded column chunk: one level pair per entry (null when always zero)
/// and the values of the entries at the highest definition level.
final class _PqColumn {
  _PqColumn(this.count, this.definitions, this.repetitions, this.values);
  final int count;
  final Int32List? definitions;
  final Int32List? repetitions;
  final _PqValues values;
}

Uint8List _pqDecompress(String codec, Uint8List bytes, int size) {
  if (codec == 'UNCOMPRESSED') return bytes;
  if (size == 0) return Uint8List(0);
  final name = switch (codec) {
    'SNAPPY' => 'snappy',
    'GZIP' => 'gzip',
    'ZSTD' => 'zstd',
    'LZ4_RAW' => 'lz4_raw',
    'LZ4' => null,
    _ => throw ArrowNotImplementedError("Support for codec '$codec' not built"),
  };
  if (name == null) {
    return _pqHadoopLz4(bytes, size) ??
        Codec('lz4_raw').decompress(bytes, decompressedSize: size).bytes;
  }
  return Codec(name).decompress(bytes, decompressedSize: size).bytes;
}

/// The deprecated LZ4 codec as Hadoop wrote it: blocks prefixed with their
/// big-endian decompressed and compressed sizes. Null if [bytes] is not in
/// that form, as some writers stored a bare block.
Uint8List? _pqHadoopLz4(Uint8List bytes, int size) {
  final sizes = ByteData.sublistView(bytes);
  final blocks = <(int, int, int)>[];
  var position = 0;
  var total = 0;
  while (position < bytes.length) {
    if (bytes.length - position < 8) return null;
    final decompressed = sizes.getUint32(position);
    final compressed = sizes.getUint32(position + 4);
    position += 8;
    if (compressed > bytes.length - position) return null;
    blocks.add((position, compressed, decompressed));
    position += compressed;
    total += decompressed;
  }
  if (total != size) return null;
  final out = Uint8List(size);
  var at = 0;
  for (final (start, compressed, decompressed) in blocks) {
    final block = Uint8List.sublistView(bytes, start, start + compressed);
    out.setAll(
      at,
      Codec('lz4_raw').decompress(block, decompressedSize: decompressed).bytes,
    );
    at += decompressed;
  }
  return out;
}

int _pqLevelWidth(int maximum) => maximum.bitLength;

/// Decodes the pages of a column chunk of [leaf]. [keepIndices] asks for
/// dictionary positions where the pages have them.
_PqColumn _pqReadColumn(
  _PqElement leaf,
  _PqLevels levels,
  ColumnChunkMetaData chunk,
  Uint8List bytes, {
  required bool keepIndices,
  bool verifyChecksums = false,
}) {
  final physical = leaf.physical!;
  if (_pqPhysicalTypes[physical] != chunk.physicalType) {
    throw FormatException('Type of Parquet column ${leaf.path} disagrees');
  }
  final width = switch (physical) {
    _pqBoolean => 1,
    _pqInt32 || _pqFloat => 4,
    _pqInt64 || _pqDouble => 8,
    _pqInt96 => 12,
    _pqByteArray => 0,
    _ => leaf.fields.need<int>(2),
  };
  final values = _PqValues(physical, width)..keepIndices = keepIndices;
  final total = chunk.numValues;
  var definitions = levels.def == 0 ? null : Int32List(0);
  var repetitions = levels.rep == 0 ? null : Int32List(0);
  var count = 0;
  var position = 0;

  Int32List grown(Int32List list, int n) => count + n <= list.length
      ? list
      : (Int32List(math.max(count + n, math.min(total, list.length * 2)))
          ..setRange(0, count, list));

  while (count < total) {
    final reader = _ThriftReader(bytes, position);
    final header = reader.struct();
    position = reader.position;
    final size = header.need<int>(2);
    final compressed = header.need<int>(3);
    if (size < 0 || compressed < 0 || compressed > bytes.length - position) {
      throw _pqTruncated;
    }
    final body = Uint8List.sublistView(bytes, position, position + compressed);
    position += compressed;
    if (verifyChecksums) {
      if (header.get<int>(4) case final crc? when crc != _pqCrc32(body)) {
        throw const FormatException('CRC checksum verification failed');
      }
    }
    final type = header.need<int>(1);
    if (type == 2) {
      final page = header.need<_ThriftStruct>(7);
      final n = page.need<int>(1);
      final encoding = page.need<int>(2);
      if (n < 0 || values.dictionary != null) {
        throw const FormatException('Invalid Parquet dictionary page');
      }
      if (encoding != 0 && encoding != 2) {
        throw ArrowNotImplementedError(
          'Parquet dictionary encoding ${_pqEncodings[encoding] ?? encoding}',
        );
      }
      values.dictionary = _PqValues(physical, width)
        ..addPlain(_pqDecompress(chunk.compression, body, size), n);
      continue;
    }
    if (type != 0 && type != 3) continue; // Index pages.
    final page = header.need<_ThriftStruct>(type == 0 ? 5 : 8);
    final n = page.need<int>(1);
    if (n < 0 || n > total - count) {
      throw const FormatException('Invalid Parquet page value count');
    }
    if (definitions != null) definitions = grown(definitions, n);
    if (repetitions != null) repetitions = grown(repetitions, n);
    final Uint8List data;
    final int encoding;
    if (type == 0) {
      final all = _pqDecompress(chunk.compression, body, size);
      encoding = page.need<int>(2);
      var start = 0;
      void readLevels(Int32List out, int encoding, int maximum) {
        final width = _pqLevelWidth(maximum);
        if (encoding == 4) {
          // Deprecated BIT_PACKED: most significant bit first.
          final end = start + ((n * width + 7) >> 3);
          if (end > all.length) throw _pqTruncated;
          for (var i = 0; i < n; i++) {
            var level = 0;
            for (var b = i * width; b < (i + 1) * width; b++) {
              level = level << 1 | (all[start + (b >> 3)] >> (7 - (b & 7))) & 1;
            }
            out[count + i] = level;
          }
          start = end;
          return;
        }
        if (start + 4 > all.length) throw _pqTruncated;
        final length = ByteData.sublistView(all)
            .getUint32(start, Endian.little);
        start += 4;
        if (length > all.length - start) throw _pqTruncated;
        _pqHybrid(all, start, start += length, width, out, count, n);
      }

      if (repetitions != null) {
        readLevels(repetitions, page.need<int>(4), levels.rep);
      }
      if (definitions != null) {
        readLevels(definitions, page.need<int>(3), levels.def);
      }
      data = Uint8List.sublistView(all, start);
    } else {
      encoding = page.need<int>(4);
      final defBytes = page.need<int>(5);
      final repBytes = page.need<int>(6);
      final prefix = defBytes + repBytes;
      if (defBytes < 0 ||
          repBytes < 0 ||
          prefix > body.length ||
          prefix > size) {
        throw _pqTruncated;
      }
      if (repetitions != null) {
        final width = _pqLevelWidth(levels.rep);
        _pqHybrid(body, 0, repBytes, width, repetitions, count, n);
      }
      if (definitions != null) {
        final width = _pqLevelWidth(levels.def);
        _pqHybrid(body, repBytes, prefix, width, definitions, count, n);
      }
      final rest = Uint8List.sublistView(body, prefix);
      data = page.get<bool>(7) ?? true
          ? rest.isEmpty
                ? rest
                : _pqDecompress(chunk.compression, rest, size - prefix)
          : rest;
    }
    var present = n;
    if (definitions != null) {
      present = 0;
      for (var i = count; i < count + n; i++) {
        if (definitions[i] == levels.def) present++;
      }
    }
    values.add(encoding, data, present);
    count += n;
  }
  return _PqColumn(count, definitions, repetitions, values);
}
