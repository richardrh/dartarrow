// Tabular behaviours the PyArrow oracle cannot pin: codecs this build lacks,
// and places where PyArrow's result is a bug we deliberately do not copy.
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

void main() {
  test('brotli and bz2 are known but unavailable codecs', () {
    for (final name in ['brotli', 'bz2', 'BROTLI']) {
      expect(pa.Codec.isAvailable(name), isFalse);
      expect(pa.Codec.supportsCompressionLevel(name), isTrue);
      expect(() => pa.Codec(name), throwsUnsupportedError);
      expect(
        () => pa.Codec.defaultCompressionLevel(name),
        throwsUnsupportedError,
      );
      expect(
        () => pa.compress(Uint8List(1), codec: name),
        throwsUnsupportedError,
      );
    }
    expect(() => pa.Codec.detect('a.bz2'), throwsUnsupportedError);
  });

  test('lz4_raw reports its compression level', () {
    // PyArrow reports INT_MIN here, an Arrow C++ quirk.
    expect(pa.Codec('lz4_raw').compressionLevel, 1);
    expect(pa.Codec('lz4_raw', compressionLevel: 3).compressionLevel, 3);
  });

  test('decompressing to a larger size than the data is rejected', () {
    // PyArrow returns a buffer padded with uninitialized bytes.
    final data = Uint8List.fromList(List.generate(100, (i) => i % 7));
    for (final name in ['lz4', 'lz4_raw', 'zstd', 'snappy', 'gzip']) {
      final compressed = pa.compress(data, codec: name);
      expect(
        () => pa.decompress(compressed, decompressedSize: 101, codec: name),
        throwsFormatException,
        reason: name,
      );
    }
  });

  test('a repeated drop name drops its column once', () {
    // PyArrow removes the index twice, dropping an unrelated column.
    final table = pa.table({
      'a': [1],
      'b': [2],
    });
    expect(table.dropColumns(['a', 'a']).columnNames, ['b']);
  });

  test('allocated buffers are writable and resizable buffers keep content', () {
    final buffer = pa.allocateBuffer(3);
    buffer.bytes[1] = 7;
    expect(buffer.hex(), '000700');
    expect(buffer.slice(1).isMutable, isFalse);
    final resizable =
        pa.allocateBuffer(2, resizable: true) as pa.ResizableBuffer;
    resizable.bytes[0] = 9;
    resizable.resize(4);
    expect(resizable.toBytes(), [9, 0, 0, 0]);
    expect(resizable.isMutable, isTrue);
    expect(() => pa.Buffer(Uint8List(1)).bytes[0] = 1, throwsUnsupportedError);
  });
}
