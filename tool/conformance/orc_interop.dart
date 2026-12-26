// Dart half of the ORC interoperability check: writes each input table of
// `tool/conformance/orc_interop.py generate` as ORC with dartarrow, for the
// `verify` command to read with PyArrow.
//
//   dart run tool/conformance/orc_interop.dart build/orc_interop
import 'dart:convert';
import 'dart:io';

import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/orc.dart' as orc;

void main(List<String> args) {
  final directory = args.isEmpty ? 'build/orc_interop' : args.single;
  final cases =
      jsonDecode(File('$directory/cases.json').readAsStringSync()) as List;
  for (final raw in cases) {
    final c = raw as Map<String, Object?>;
    final o = c['options']! as Map<String, Object?>;
    final table = ipc
        .openStream(File('$directory/${c['file']}.arrows').readAsBytesSync())
        .readAll();
    orc.writeTable(
      table,
      '$directory/${c['file']}.orc',
      fileVersion: o['file_version'] as String? ?? '0.12',
      stripeSize: o['stripe_size'] as int? ?? 67108864,
      compression: o['compression'] as String? ?? 'uncompressed',
      compressionBlockSize: o['compression_block_size'] as int? ?? 65536,
      compressionStrategy: o['compression_strategy'] as String? ?? 'speed',
      rowIndexStride: o['row_index_stride'] as int? ?? 10000,
      dictionaryKeySizeThreshold:
          (o['dictionary_key_size_threshold'] as num? ?? 0).toDouble(),
      bloomFilterColumns: (o['bloom_filter_columns'] as List?)?.cast<int>(),
      bloomFilterFpp: (o['bloom_filter_fpp'] as num? ?? 0.05).toDouble(),
    );
  }
  stdout.writeln('${cases.length} ORC files written to $directory');
}
