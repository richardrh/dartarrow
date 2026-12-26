part of 'core.dart';

/// A one-shot compression codec, as PyArrow's `Codec`.
///
/// Names (case-insensitive): `lz4` (LZ4 frame, also `lz4_frame`), `lz4_raw`
/// (bare LZ4 block), `zstd`, `snappy` and `gzip`, implemented in pure Dart
/// by `package:libcompress`. `brotli` and `bz2` are recognised but not
/// available, as in a PyArrow build without them. Compressed bytes need not
/// equal PyArrow's, but each side decompresses the other's.
final class Codec {
  /// A codec for [compression]; [compressionLevel] defaults to
  /// [defaultCompressionLevel] and is rejected for snappy.
  factory Codec(String compression, {int? compressionLevel}) {
    final name = _codecName(compression);
    if (!_availableCodecs.contains(name)) {
      throw ArrowNotImplementedError("Support for codec '$name' not built");
    }
    if (name == 'snappy' && compressionLevel != null) {
      throw ArrowInvalid(
        "Codec 'snappy' doesn't support setting a compression level.",
      );
    }
    return Codec._(
      name,
      name == 'snappy' ? null : compressionLevel ?? _codecLevels[name]!.$3,
    );
  }

  Codec._(this.name, this.compressionLevel);

  /// The canonical codec name (`lz4_frame` is reported as `lz4`).
  final String name;

  /// The level used to compress; null for snappy.
  final int? compressionLevel;

  /// Whether [compression] can be used in this build; unknown names throw.
  static bool isAvailable(String compression) =>
      _availableCodecs.contains(_codecName(compression));

  /// Whether [compression] accepts a compression level (all but snappy).
  static bool supportsCompressionLevel(String compression) =>
      _codecName(compression) != 'snappy';

  /// The default level of [compression].
  static int defaultCompressionLevel(String compression) =>
      _levels(compression).$3;

  /// The smallest level of [compression].
  static int minimumCompressionLevel(String compression) =>
      _levels(compression).$1;

  /// The largest level of [compression].
  static int maximumCompressionLevel(String compression) =>
      _levels(compression).$2;

  /// The codec for a file [path] by extension: `.gz`, `.bz2`, `.lz4` or
  /// `.zst`. Other paths are an [ArrowTypeError], as in PyArrow.
  static Codec detect(String path) {
    final dot = path.lastIndexOf('.');
    final name = switch (dot < 0 ? '' : path.substring(dot + 1)) {
      'gz' => 'gzip',
      'bz2' => 'bz2',
      'lz4' => 'lz4',
      'zst' => 'zstd',
      _ => throw ArrowTypeError('No compression codec for path $path'),
    };
    return Codec(name);
  }

  /// Compresses [data] (a [Buffer] or `Uint8List`).
  Buffer compress(Object data) =>
      Buffer._mutable(_compressor().compress(_codecInput(data)));

  /// Decompresses [data], which must expand to exactly [decompressedSize]
  /// bytes; corrupt input or another size is a [FormatException].
  Buffer decompress(Object data, {int? decompressedSize}) {
    if (decompressedSize == null) {
      throw ArgumentError('Must pass decompressed_size');
    }
    if (decompressedSize < 0) {
      throw ArgumentError('Negative decompressed size: $decompressedSize');
    }
    final input = _codecInput(data);
    final Uint8List output;
    try {
      output = _decompressor().decompress(input, size: decompressedSize);
    } on FormatException {
      rethrow;
    } on Exception catch (error) {
      throw FormatException('Corrupt $name compressed data: $error');
    } on RangeError catch (error) {
      throw FormatException('Corrupt $name compressed data: $error');
    }
    if (output.length != decompressedSize) {
      throw FormatException(
        '$name data decompressed to ${output.length} bytes, '
        'not $decompressedSize',
      );
    }
    return Buffer._mutable(output);
  }

  libcompress.CompressionCodec _compressor() {
    final level = compressionLevel;
    int clamp(int low, int high) => (level ?? low).clamp(low, high);
    return switch (name) {
      'lz4' => libcompress.Lz4Codec(level: clamp(1, 9), checksum: false),
      'lz4_raw' => libcompress.Lz4Codec(
        format: libcompress.Lz4Format.raw,
        level: clamp(1, 9),
      ),
      'zstd' => libcompress.ZstdCodec(level: clamp(1, 22)),
      'gzip' => libcompress.GzipCodec(level: clamp(1, 9)),
      _ => libcompress.SnappyCodec(),
    };
  }

  libcompress.CompressionCodec _decompressor() => switch (name) {
    'lz4' => libcompress.Lz4Codec(maxSize: null),
    'lz4_raw' => libcompress.Lz4Codec(
      format: libcompress.Lz4Format.raw,
      maxSize: null,
    ),
    'zstd' => libcompress.ZstdCodec(maxSize: null),
    'gzip' => libcompress.GzipCodec(maxSize: null),
    _ => libcompress.SnappyCodec(maxSize: null),
  };
}

/// Compresses [data] with [codec], as `pyarrow.compress`.
Buffer compress(Object data, {String codec = 'lz4'}) =>
    Codec(codec).compress(data);

/// Decompresses [data] with [codec] to exactly [decompressedSize] bytes, as
/// `pyarrow.decompress`.
Buffer decompress(Object data, {int? decompressedSize, String codec = 'lz4'}) =>
    Codec(codec).decompress(data, decompressedSize: decompressedSize);

const _availableCodecs = {'lz4', 'lz4_raw', 'zstd', 'snappy', 'gzip'};

/// (minimum, maximum, default) levels, from Arrow C++.
const _codecLevels = {
  'lz4': (1, 12, 1),
  'lz4_raw': (1, 12, 1),
  'zstd': (-131072, 22, 1),
  'gzip': (1, 9, 9),
};

String _codecName(String compression) {
  final name = compression.toLowerCase();
  return switch (name) {
    'lz4' || 'lz4_frame' => 'lz4',
    'lz4_raw' || 'zstd' || 'snappy' || 'gzip' || 'brotli' || 'bz2' => name,
    _ => throw ArgumentError("Invalid value for compression: '$compression'"),
  };
}

(int, int, int) _levels(String compression) {
  final name = _codecName(compression);
  if (!_availableCodecs.contains(name)) {
    throw ArrowNotImplementedError("Support for codec '$name' not built");
  }
  return _codecLevels[name] ??
      (throw ArrowInvalid(
        'The specified codec does not support the compression level parameter',
      ));
}

Uint8List _codecInput(Object data) => switch (data) {
  Buffer buffer => buffer.bytes,
  Uint8List bytes => bytes,
  _ => throw ArrowTypeError('Expected a Buffer or Uint8List'),
};
