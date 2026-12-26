/// Reading and writing CSV, as PyArrow's `pyarrow.csv`. Import with a
/// prefix:
///
/// ```dart
/// import 'package:dartarrow/csv.dart' as csv;
///
/// final table = csv.readCsv('data.csv.gz',
///     convertOptions: csv.ConvertOptions(columnTypes: {'id': pa.int32()}));
/// for (final batch in csv.openCsv('big.csv')) {
///   print(batch.numRows);
/// }
/// csv.writeCsv(table, 'out.csv');
/// ```
///
/// Reading is single-threaded and synchronous. Sources are a path, `File`,
/// `Uint8List` or `Buffer`; paths ending in `.gz`, `.lz4` or `.zst` are
/// decompressed. Malformed CSV and values that do not convert raise
/// `ArrowInvalid`.
library dartarrow_csv;

import 'src/core.dart';

export 'src/core.dart'
    show
        CsvStreamingReader,
        CsvWriter,
        InvalidRow,
        iso8601,
        openCsv,
        readCsv,
        writeCsv;

/// Options for reading, as `csv.ReadOptions`.
typedef ReadOptions = CsvReadOptions;

/// Options for parsing, as `csv.ParseOptions`.
typedef ParseOptions = CsvParseOptions;

/// Options for converting values, as `csv.ConvertOptions`.
typedef ConvertOptions = CsvConvertOptions;

/// Options for writing, as `csv.WriteOptions`.
typedef WriteOptions = CsvWriteOptions;
