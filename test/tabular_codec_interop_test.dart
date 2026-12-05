// Dart-compressed bytes must decompress in PyArrow 26 (the reverse direction
// of the `codec.*.fromPyArrow` oracle cases). Skipped without the venv.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

const _python = '.venv/bin/python';

String _pythonPath() {
  for (final candidate in [_python, '../dartarrow/$_python']) {
    if (File(candidate).existsSync()) return candidate;
  }
  return '';
}

void main() {
  final python = _pythonPath();
  final data = Uint8List.fromList([
    for (var i = 0; i < 50; i++) ...utf8.encode('interop $i '),
    for (var i = 0; i < 256; i++) i,
  ]);

  test(
    'PyArrow decompresses Dart output of every available codec and level',
    () async {
      final payload = <Map<String, Object?>>[];
      for (final name in ['lz4', 'lz4_raw', 'zstd', 'snappy', 'gzip']) {
        final levels = pa.Codec.supportsCompressionLevel(name)
            ? [null, 1, 3, 9]
            : [null];
        for (final level in levels) {
          for (final input in [data, Uint8List(0)]) {
            payload.add({
              'codec': name,
              'size': input.length,
              'compressed': base64.encode(
                pa.Codec(name, compressionLevel: level).compress(input).bytes,
              ),
              'plain': base64.encode(input),
            });
          }
        }
      }
      const script = '''
import base64, json, sys
import pyarrow as pa
for case in json.load(sys.stdin):
    out = pa.decompress(base64.b64decode(case['compressed']),
                        decompressed_size=case['size'], codec=case['codec'])
    assert out.to_pybytes() == base64.b64decode(case['plain']), case['codec']
print('ok')
''';
      final process = await Process.start(python, ['-c', script]);
      process.stdin.write(jsonEncode(payload));
      await process.stdin.close();
      final stdout = await process.stdout.transform(utf8.decoder).join();
      final stderr = await process.stderr.transform(utf8.decoder).join();
      expect(await process.exitCode, 0, reason: stderr);
      expect(stdout.trim(), 'ok');
    },
    skip: python.isEmpty ? 'PyArrow venv not found' : false,
  );
}
