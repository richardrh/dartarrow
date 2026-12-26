/// Reading and writing Apache Parquet files, as PyArrow's `pyarrow.parquet`.
/// Import with a prefix:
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
///
/// pq.writeTable(sales, 'copy.parquet', compression: 'zstd');
/// ```
///
/// Every type, encoding and nesting PyArrow reads is supported, with Snappy,
/// GZIP, ZSTD and LZ4 compression. Types that Parquet cannot express are
/// restored from the Arrow schema that Arrow writers store in the file.
///
/// Writing supports every type, nesting, encoding and option PyArrow
/// writes, with statistics, page indexes, checksums and Bloom filters; a row
/// group is written out before the next one is encoded.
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
        ParquetWriter,
        RowGroupMetaData,
        SortingColumn,
        Statistics,
        filtersToExpression,
        readMetadata,
        readSchema,
        readTable,
        writeMetadata,
        writeTable,
        writeToDataset;
