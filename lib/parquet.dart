/// Reading Apache Parquet files, as PyArrow's `pyarrow.parquet`. Import with
/// a prefix:
///
/// ```dart
/// import 'package:dartarrow/parquet.dart' as pq;
///
/// final sales = pq.readTable('sales.parquet', columns: ['city', 'price']);
///
/// final file = pq.ParquetFile('big.parquet');
/// for (final batch in file.iterBatches(batchSize: 10000)) {
///   print(batch.numRows);
/// }
/// file.close();
/// ```
///
/// Every type, encoding and nesting PyArrow reads is supported, with Snappy,
/// GZIP, ZSTD and LZ4 compression. Types that Parquet cannot express are
/// restored from the Arrow schema that Arrow writers store in the file.
///
/// Errors: a file that is not Parquet raises `ArrowInvalid`, corrupt data
/// [FormatException], and Brotli, LZO or encrypted data
/// `ArrowNotImplementedError`.
///
/// Decoding allocates what the file declares, and compressed or repeated
/// values can expand a small file a great deal: isolate untrusted input.
library dartarrow_parquet;

export 'src/core.dart'
    show
        ColumnChunkMetaData,
        FileMetaData,
        ParquetFile,
        RowGroupMetaData,
        readMetadata,
        readSchema,
        readTable;
