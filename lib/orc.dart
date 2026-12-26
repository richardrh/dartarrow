/// Reading and writing Apache ORC files, as PyArrow's `pyarrow.orc`.
/// Import with a prefix:
///
/// ```dart
/// import 'package:dartarrow/orc.dart' as orc;
///
/// orc.writeTable(table, 'sales.orc', compression: 'zstd');
/// final sales = orc.readTable('sales.orc', columns: ['city', 'price']);
/// ```
///
/// Every ORC type, encoding and the compressions ZLIB, Snappy, LZ4 and ZSTD
/// are read; LZO and Brotli raise `ArrowNotImplementedError`. A file that is
/// not ORC, or corrupt data, raises [FormatException].
///
/// Decoding allocates what the file declares, and compressed or repeated
/// values can expand a small file a great deal: isolate untrusted input.
library dartarrow_orc;

import 'src/core.dart';

export 'src/core.dart' show ORCFile, ORCWriter;

/// Reads an ORC file into a table, as `pyarrow.orc.read_table`.
///
/// [source] is a path, a `File`, or the bytes as a `Uint8List` or `Buffer`.
/// [columns] are as in [ORCFile.read].
Table readTable(Object source, {Iterable<Object>? columns}) =>
    readOrcTable(source, columns: columns);

/// Writes [table], a `Table` or `RecordBatch`, to [where] as an ORC file,
/// as `pyarrow.orc.write_table`; the options are those of [ORCWriter].
void writeTable(
  Object table,
  Object where, {
  String fileVersion = '0.12',
  int batchSize = 1024,
  int stripeSize = 67108864,
  String compression = 'uncompressed',
  int compressionBlockSize = 65536,
  String compressionStrategy = 'speed',
  int rowIndexStride = 10000,
  double paddingTolerance = 0.0,
  double dictionaryKeySizeThreshold = 0.0,
  Iterable<Object>? bloomFilterColumns,
  double bloomFilterFpp = 0.05,
}) => writeOrcTable(
  table,
  where,
  fileVersion: fileVersion,
  batchSize: batchSize,
  stripeSize: stripeSize,
  compression: compression,
  compressionBlockSize: compressionBlockSize,
  compressionStrategy: compressionStrategy,
  rowIndexStride: rowIndexStride,
  paddingTolerance: paddingTolerance,
  dictionaryKeySizeThreshold: dictionaryKeySizeThreshold,
  bloomFilterColumns: bloomFilterColumns,
  bloomFilterFpp: bloomFilterFpp,
);
