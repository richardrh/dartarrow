// Writes the Parquet files that tool/conformance/parquet_interop.py checks
// with PyArrow: one per case of DIR/cases.json, from the table in its Arrow
// IPC stream and with its writer options.
//
//     dart run tool/conformance/parquet_interop.dart DIR
import 'dart:convert';
import 'dart:io';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/parquet.dart' as pq;

import '../../test/support/arrow_error_class.dart';

Object? _cast(Object? value) => switch (value) {
  final Map<String, Object?> map => {
    for (final MapEntry(:key, :value) in map.entries) key: _cast(value),
  },
  final List<Object?> list => [for (final item in list) _cast(item)],
  _ => value,
};

Map<String, T>? _map<T>(Object? value) =>
    (value as Map<String, Object?>?)?.cast<String, T>();

Object _flag(Object? value, bool otherwise) => switch (value) {
  null => otherwise,
  final List<Object?> list => list.cast<String>(),
  final Object other => other,
};

void _write(pa.Table table, Map<String, Object?> o, String path) {
  Object? oneOrMap<T>(Object? value) => value is Map ? _map<T>(value) : value;
  pq.writeTable(
    table,
    path,
    rowGroupSize: o['row_group_size'] as int?,
    version: o['version'] as String? ?? '2.6',
    useDictionary: _flag(o['use_dictionary'], true),
    compression: oneOrMap<String>(o['compression']) ?? 'snappy',
    writeStatistics: _flag(o['write_statistics'], true),
    useDeprecatedInt96Timestamps: o['use_deprecated_int96_timestamps'] as bool?,
    coerceTimestamps: o['coerce_timestamps'] as String?,
    allowTruncatedTimestamps: o['allow_truncated_timestamps'] as bool? ?? false,
    dataPageSize: o['data_page_size'] as int?,
    compressionLevel: oneOrMap<int>(o['compression_level']),
    useByteStreamSplit: _flag(o['use_byte_stream_split'], false),
    columnEncoding: oneOrMap<String>(o['column_encoding']),
    dataPageVersion: o['data_page_version'] as String? ?? '1.0',
    useCompliantNestedType: o['use_compliant_nested_type'] as bool? ?? true,
    writeBatchSize: o['write_batch_size'] as int?,
    dictionaryPagesizeLimit: o['dictionary_pagesize_limit'] as int?,
    storeSchema: o['store_schema'] as bool? ?? true,
    writePageIndex: _flag(o['write_page_index'], false),
    writePageChecksum: o['write_page_checksum'] as bool? ?? false,
    sortingColumns: [
      for (final s in (o['sorting_columns'] as List<Object?>? ?? const []))
        pq.SortingColumn(
          (s! as List)[0] as int,
          descending: s[1] as bool,
          nullsFirst: s[2] as bool,
        ),
    ],
    storeDecimalAsInteger: o['store_decimal_as_integer'] as bool? ?? false,
    writeTimeAdjustedToUtc: o['write_time_adjusted_to_utc'] as bool? ?? false,
    maxRowsPerPage: o['max_rows_per_page'] as int?,
    bloomFilterOptions: _map<Object>(_cast(o['bloom_filter_options'])),
  );
}

void main(List<String> arguments) {
  final directory = arguments.single;
  final cases = jsonDecode(File('$directory/cases.json').readAsStringSync());
  final watch = Stopwatch()..start();
  for (final raw in cases as List) {
    final c = raw as Map<String, Object?>;
    final file = c['file']! as int;
    final table = ipc
        .openStream(File('$directory/$file.arrows').readAsBytesSync())
        .readAll();
    final error = File('$directory/$file.error');
    if (error.existsSync()) error.deleteSync();
    try {
      _write(
        table,
        c['options']! as Map<String, Object?>,
        '$directory/$file.parquet',
      );
    } on Object catch (e) {
      error.writeAsStringSync('${arrowErrorClass(e)}: $e');
    }
  }
  print('${cases.length} files in ${watch.elapsedMilliseconds} ms');
}
