part of 'core.dart';

/// One ASCII character as a byte, as PyArrow's option setters require.
int _asciiChar(String value) {
  if (value.length != 1) {
    throw ArgumentError(
      'only single character unicode strings can be converted to Py_UCS4, '
      'got length ${value.length}',
    );
  }
  final c = value.codeUnitAt(0);
  if (c == 0 || c > 127) throw ArgumentError('Expecting an ASCII character');
  return c;
}

/// Options for reading CSV files, as PyArrow's `csv.ReadOptions`.
final class CsvReadOptions {
  CsvReadOptions({
    this.useThreads = true,
    this.blockSize = 1 << 20,
    this.skipRows = 0,
    this.skipRowsAfterNames = 0,
    this.columnNames = const [],
    this.autogenerateColumnNames = false,
    this.encoding = 'utf8',
  });

  /// Reading is always single-threaded here; as in PyArrow, row numbers in
  /// [InvalidRow] are only known when this is false.
  bool useThreads;

  /// Bytes per block: the size of record batches and of the type inference
  /// sample of [openCsv].
  int blockSize;

  /// Rows to skip before the column names.
  int skipRows;

  /// Rows to skip after the column names.
  int skipRowsAfterNames;

  /// Column names; when empty they come from the first row.
  List<String> columnNames;

  /// Whether to name columns `f0`, `f1`, ... and read the first row as data.
  bool autogenerateColumnNames;

  /// The character encoding of the data: `utf8`, `latin1` or `ascii`.
  String encoding;

  /// Throws [ArrowInvalid] for invalid options.
  void validate() {
    if (blockSize < 1) {
      throw ArrowInvalid(
        'ReadOptions: block_size must be at least 1: $blockSize',
      );
    }
    if (skipRows < 0) {
      throw ArrowInvalid(
        'ReadOptions: skip_rows cannot be negative: $skipRows',
      );
    }
    if (skipRowsAfterNames < 0) {
      throw ArrowInvalid(
        'ReadOptions: skip_rows_after_names cannot be negative: '
        '$skipRowsAfterNames',
      );
    }
    if (autogenerateColumnNames && columnNames.isNotEmpty) {
      throw ArrowInvalid(
        'ReadOptions: autogenerate_column_names cannot be true when '
        'column_names are provided',
      );
    }
  }
}

/// A row with the wrong number of columns, passed to
/// [CsvParseOptions.invalidRowHandler].
final class InvalidRow {
  const InvalidRow(
    this.expectedColumns,
    this.actualColumns,
    this.number,
    this.text,
  );
  final int expectedColumns;
  final int actualColumns;

  /// The physical row number, or null when unknown (with `useThreads`).
  final int? number;

  /// The text of the row.
  final String text;

  @override
  String toString() =>
      'InvalidRow(expected_columns=$expectedColumns, '
      'actual_columns=$actualColumns, number=$number, text=$text)';
}

/// Options for parsing CSV, as PyArrow's `csv.ParseOptions`. A null
/// [quoteChar] or [escapeChar] disables quoting or escaping (PyArrow's
/// `False`).
final class CsvParseOptions {
  CsvParseOptions({
    this.delimiter = ',',
    this.quoteChar = '"',
    this.doubleQuote = true,
    this.escapeChar,
    this.newlinesInValues = false,
    this.ignoreEmptyLines = true,
    this.invalidRowHandler,
  }) {
    _asciiChar(delimiter);
    if (quoteChar != null) _asciiChar(quoteChar!);
    if (escapeChar != null) _asciiChar(escapeChar!);
  }

  String delimiter;
  String? quoteChar;
  bool doubleQuote;
  String? escapeChar;

  /// Whether quoted values may contain line breaks.
  bool newlinesInValues;

  /// Whether empty lines are skipped rather than read as one empty value.
  bool ignoreEmptyLines;

  /// Called for rows with the wrong number of columns; returns `'skip'` or
  /// `'error'` (any other answer also stops with an error).
  String Function(InvalidRow row)? invalidRowHandler;

  /// Throws [ArrowInvalid] for invalid options.
  void validate() {
    bool newline(String? c) => c == '\n' || c == '\r';
    if (newline(delimiter)) {
      throw ArrowInvalid('ParseOptions: delimiter cannot be \\r or \\n');
    }
    if (newline(quoteChar)) {
      throw ArrowInvalid('ParseOptions: quote_char cannot be \\r or \\n');
    }
    if (newline(escapeChar)) {
      throw ArrowInvalid('ParseOptions: escape_char cannot be \\r or \\n');
    }
  }
}

/// The built-in ISO-8601 timestamp parser, as PyArrow's `csv.ISO8601`; use
/// it in [CsvConvertOptions.timestampParsers] next to strptime formats.
const Object iso8601 = _Iso8601();

final class _Iso8601 {
  const _Iso8601();
  @override
  String toString() => 'ISO8601';
}

/// Options for converting CSV values, as PyArrow's `csv.ConvertOptions`.
final class CsvConvertOptions {
  CsvConvertOptions({
    this.checkUtf8 = true,
    this.columnTypes = const {},
    this.defaultColumnType,
    List<String>? nullValues,
    List<String>? trueValues,
    List<String>? falseValues,
    this.decimalPoint = '.',
    this.stringsCanBeNull = false,
    this.quotedStringsCanBeNull = true,
    this.includeColumns = const [],
    this.includeMissingColumns = false,
    this.autoDictEncode = false,
    this.autoDictMaxCardinality = 50,
    this.timestampParsers = const [],
  }) : nullValues = nullValues ?? _defaultNulls,
       trueValues = trueValues ?? const ['1', 'True', 'TRUE', 'true'],
       falseValues = falseValues ?? const ['0', 'False', 'FALSE', 'false'] {
    _asciiChar(decimalPoint);
    for (final parser in timestampParsers) {
      if (parser is! String && parser != iso8601) {
        throw ArrowTypeError('Expected list of str or ISO8601 objects');
      }
    }
  }

  static const _defaultNulls = [
    '', '#N/A', '#N/A N/A', '#NA', '-1.#IND', '-1.#QNAN', '-NaN', '-nan', //
    '1.#IND', '1.#QNAN', 'N/A', 'NA', 'NULL', 'NaN', 'n/a', 'nan', 'null',
  ];

  bool checkUtf8;

  /// Types by column name; these columns are not inferred.
  Map<String, DataType> columnTypes;

  /// The type of columns not in [columnTypes]; disables inference.
  DataType? defaultColumnType;
  List<String> nullValues;
  List<String> trueValues;
  List<String> falseValues;
  String decimalPoint;
  bool stringsCanBeNull;
  bool quotedStringsCanBeNull;

  /// Names of the columns to read, in this order; empty reads all.
  List<String> includeColumns;

  /// Whether names in [includeColumns] missing from the file give null
  /// columns rather than an error.
  bool includeMissingColumns;
  bool autoDictEncode;
  int autoDictMaxCardinality;

  /// strptime format strings and [iso8601], tried in order.
  List<Object> timestampParsers;

  void validate() {}
}

/// Options for writing CSV, as PyArrow's `csv.WriteOptions`.
/// [quotingStyle] and [quotingHeader] are `needed`, `all_valid` or `none`.
final class CsvWriteOptions {
  CsvWriteOptions({
    this.includeHeader = true,
    this.batchSize = 1024,
    this.delimiter = ',',
    this.nullString = '',
    this.eol = '\n',
    String quotingStyle = 'needed',
    String quotingHeader = 'needed',
  }) : quotingStyle = _quoting(quotingStyle),
       quotingHeader = _quoting(quotingHeader) {
    _asciiChar(delimiter);
  }

  static String _quoting(String style) {
    if (const ['needed', 'all_valid', 'none'].contains(style)) return style;
    throw ArgumentError('"$style" is not a valid quoting style');
  }

  bool includeHeader;
  int batchSize;
  String delimiter;
  String nullString;
  String eol;
  String quotingStyle;
  String quotingHeader;

  /// Throws [ArrowInvalid] for invalid options.
  void validate() {
    if (delimiter == '\n' ||
        delimiter == '\r' ||
        delimiter == '"' ||
        eol.contains(delimiter)) {
      throw ArrowInvalid(
        'WriteOptions: delimiter cannot be \\r or \\n or " or EOL. '
        'Invalid value: $delimiter',
      );
    }
    if (batchSize < 1) {
      throw ArrowInvalid(
        'WriteOptions: batch_size must be at least 1: $batchSize',
      );
    }
  }
}
