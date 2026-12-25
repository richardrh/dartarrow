part of 'core.dart';

// Block input for the CSV and JSON readers: a path, File, Uint8List or
// Buffer, read [blockSize] bytes at a time as Arrow's input stream iterator
// does. Paths ending in .gz, .lz4, .zst or .bz2 are decompressed first.

sealed class _TextSource {
  /// The next block of at most [size] bytes, or null at the end.
  Uint8List? next(int size);
  void close() {}
}

final class _MemoryTextSource extends _TextSource {
  _MemoryTextSource(this._bytes);
  final Uint8List _bytes;
  int _at = 0;

  @override
  Uint8List? next(int size) {
    if (_at >= _bytes.length) return null;
    final end = math.min(_bytes.length, _at + size);
    final block = Uint8List.sublistView(_bytes, _at, end);
    _at = end;
    return block;
  }
}

final class _FileTextSource extends _TextSource {
  _FileTextSource(this._file);
  final RandomAccessFile _file;
  bool _closed = false;

  @override
  Uint8List? next(int size) {
    if (_closed) return null;
    final block = _file.readSync(size);
    if (block.isEmpty) {
      close();
      return null;
    }
    return block;
  }

  @override
  void close() {
    if (!_closed) _file.closeSync();
    _closed = true;
  }
}

final class _InputTextSource extends _TextSource {
  _InputTextSource(this._file);
  final InputFile _file;
  int _at = 0;
  bool _closed = false;

  @override
  Uint8List? next(int size) {
    if (_closed || _at >= _file.length) return null;
    final block = _file.readAt(_at, math.min(size, _file.length - _at));
    _at += block.length;
    return block;
  }

  @override
  void close() {
    if (!_closed) _file.close();
    _closed = true;
  }
}

/// Opens [source]; [encoding] other than UTF-8 is transcoded to UTF-8.
_TextSource _openText(Object source, [String encoding = 'utf8']) {
  if (source is InputFile) {
    if (_isUtf8Name(encoding)) return _InputTextSource(source);
    return _openText(_using<Uint8List>(source, _contentOf), encoding);
  }
  final String? path = switch (source) {
    final String path => path,
    final File file => file.path,
    _ => null,
  };
  Uint8List? bytes = switch (source) {
    final Uint8List bytes => bytes,
    final Buffer buffer => buffer.bytes,
    String() || File() => null,
    _ => throw ArrowTypeError(
      'Expected a path, File, Uint8List or Buffer, not ${source.runtimeType}',
    ),
  };
  final codec = path == null ? null : _textCodec(path);
  if (path != null && (codec != null || !_isUtf8Name(encoding))) {
    bytes = File(path).readAsBytesSync();
    if (codec != null) bytes = _decompressText(codec, bytes);
  }
  if (!_isUtf8Name(encoding)) {
    final decoder = switch (encoding.toLowerCase().replaceAll('_', '-')) {
      'latin1' || 'latin-1' || 'iso-8859-1' || 'iso8859-1' || 'l1' => latin1,
      'ascii' || 'us-ascii' => ascii,
      _ => throw ArgumentError('unknown encoding: $encoding'),
    };
    try {
      bytes = utf8.encode(decoder.decode(bytes!));
    } on FormatException catch (e) {
      throw ArrowInvalid("'$encoding' codec can't decode: ${e.message}");
    }
  }
  if (bytes != null) return _MemoryTextSource(bytes);
  return _FileTextSource(File(path!).openSync());
}

bool _isUtf8Name(String encoding) => const {
  'utf8',
  'utf-8',
  'u8',
  'utf',
  'utf_8',
}.contains(encoding.toLowerCase());

String? _textCodec(String path) {
  if (path.endsWith('.bz2')) return 'bz2';
  if (path.endsWith('.gz')) return 'gzip';
  if (path.endsWith('.lz4')) return 'lz4';
  if (path.endsWith('.zst')) return 'zstd';
  return null;
}

Uint8List _decompressText(String codec, Uint8List bytes) {
  Codec(codec);
  final decoder = switch (codec) {
    'gzip' => libcompress.GzipCodec(maxSize: null),
    'lz4' => libcompress.Lz4Codec(maxSize: null),
    _ => libcompress.ZstdCodec(maxSize: null),
  };
  try {
    return decoder.decompress(bytes);
  } on FormatException {
    rethrow;
  } on Exception catch (error) {
    throw FormatException('Corrupt $codec compressed data: $error');
  } on RangeError catch (error) {
    throw FormatException('Corrupt $codec compressed data: $error');
  }
}

/// Whether bytes [s]..[e] of [b] are valid UTF-8.
bool _validUtf8(Uint8List b, int s, int e) {
  var i = s;
  while (i < e) {
    final c = b[i];
    if (c < 0x80) {
      i++;
      continue;
    }
    int n, min;
    if (c >= 0xc2 && c <= 0xdf) {
      n = 1;
      min = 0x80;
    } else if (c >= 0xe0 && c <= 0xef) {
      n = 2;
      min = 0x800;
    } else if (c >= 0xf0 && c <= 0xf4) {
      n = 3;
      min = 0x10000;
    } else {
      return false;
    }
    if (i + n >= e) return false;
    var v = c & (0x3f >> n);
    for (var k = 1; k <= n; k++) {
      final d = b[i + k];
      if (d & 0xc0 != 0x80) return false;
      v = v << 6 | d & 0x3f;
    }
    if (v < min || v > 0x10ffff || v >= 0xd800 && v <= 0xdfff) return false;
    i += n + 1;
  }
  return true;
}

/// Splits [arrays] of equal length into a [RecordBatch] with [names].
RecordBatch _textBatch(List<String> names, List<Array> arrays, int rows) =>
    RecordBatch._(
      Schema([
        for (var i = 0; i < names.length; i++) Field(names[i], arrays[i].type),
      ]),
      arrays,
      rows,
    );
