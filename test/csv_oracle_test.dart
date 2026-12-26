// Replays tool/conformance/oracle_csv.py: what PyArrow 26 reads from and
// writes as CSV.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/csv.dart' as csv;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

const _fixture = 'test/conformance/fixtures/csv_pyarrow.json';

/// Deliberate differences, by case id.
final _differences = <RegExp, String>{
  // bz2 is not available here (see Codec), so it is not tried.
  RegExp(r'^bz2 path$'): 'ArrowNotImplementedError',
};

Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

void _expectTable(pa.Table actual, pa.Table expected) {
  expect(actual.schema.toArrowString(), expected.schema.toArrowString());
  expect(actual.numRows, expected.numRows);
  actual.validate(full: true);
  for (var i = 0; i < expected.numColumns; i++) {
    expect(
      _plain(actual.columns[i].toDartList()),
      _plain(expected.columns[i].toDartList()),
      reason: expected.schema.fields[i].name,
    );
  }
}

pa.Schema _schema(String encoded) =>
    ipc.openStream(base64Decode(encoded)).schema;

Future<void> main() async {
  final fixture =
      jsonDecode(await loadFixture(_fixture)) as Map<String, Object?>;
  final tmp = Directory.systemTemp.createTempSync('csv_oracle');
  tearDownAll(() => tmp.deleteSync(recursive: true));

  for (final raw in fixture['cases']! as List) {
    final c = raw as Map<String, Object?>;
    final id = c['id']! as String;
    final expected = c['expected']! as Map<String, Object?>;
    test(id, () {
      final seen = <List<Object?>>[];
      Object run() {
        if (c['how'] == 'write') return _write(c);
        final options = c['options']! as Map<String, Object?>;
        final read = options['read']! as Map<String, Object?>;
        final parse = options['parse']! as Map<String, Object?>;
        final convert = options['convert']! as Map<String, Object?>;
        final readOptions = read.isEmpty
            ? null
            : csv.ReadOptions(
                useThreads: read['use_threads'] as bool? ?? true,
                blockSize: read['block_size'] as int? ?? 1 << 20,
                skipRows: read['skip_rows'] as int? ?? 0,
                skipRowsAfterNames: read['skip_rows_after_names'] as int? ?? 0,
                columnNames:
                    (read['column_names'] as List?)?.cast<String>() ?? const [],
                autogenerateColumnNames:
                    read['autogenerate_column_names'] as bool? ?? false,
                encoding: read['encoding'] as String? ?? 'utf8',
              );
        final handler = parse['invalid_row_handler'] as String?;
        final parseOptions = parse.isEmpty
            ? null
            : csv.ParseOptions(
                delimiter: parse['delimiter'] as String? ?? ',',
                quoteChar: parse['quote_char'] == false
                    ? null
                    : parse['quote_char'] as String? ?? '"',
                doubleQuote: parse['double_quote'] as bool? ?? true,
                escapeChar: parse['escape_char'] as String?,
                newlinesInValues: parse['newlines_in_values'] as bool? ?? false,
                ignoreEmptyLines: parse['ignore_empty_lines'] as bool? ?? true,
                invalidRowHandler: switch (handler) {
                  null => null,
                  'record' => (row) {
                    seen.add([
                      row.expectedColumns,
                      row.actualColumns,
                      row.number,
                      row.text,
                    ]);
                    return 'skip';
                  },
                  'bad' => (row) => 'neither',
                  _ => (row) => handler,
                },
              );
        List<String>? strings(String key) =>
            (convert[key] as List?)?.cast<String>();
        final columnTypes = convert['column_types'] as String?;
        final defaultType = convert['default_column_type'] as String?;
        final convertOptions = convert.isEmpty
            ? null
            : csv.ConvertOptions(
                checkUtf8: convert['check_utf8'] as bool? ?? true,
                columnTypes: columnTypes == null
                    ? const {}
                    : {
                        for (final f in _schema(columnTypes).fields)
                          f.name: f.type,
                      },
                defaultColumnType: defaultType == null
                    ? null
                    : _schema(defaultType).fields.single.type,
                nullValues: strings('null_values'),
                trueValues: strings('true_values'),
                falseValues: strings('false_values'),
                decimalPoint: convert['decimal_point'] as String? ?? '.',
                stringsCanBeNull:
                    convert['strings_can_be_null'] as bool? ?? false,
                quotedStringsCanBeNull:
                    convert['quoted_strings_can_be_null'] as bool? ?? true,
                includeColumns: strings('include_columns') ?? const [],
                includeMissingColumns:
                    convert['include_missing_columns'] as bool? ?? false,
                autoDictEncode: convert['auto_dict_encode'] as bool? ?? false,
                autoDictMaxCardinality:
                    convert['auto_dict_max_cardinality'] as int? ?? 50,
                timestampParsers: [
                  for (final p
                      in (convert['timestamp_parsers'] as List?) ?? const [])
                    p is Map ? csv.iso8601 : p as Object,
                ],
              );
        Object source = base64Decode(c['data']! as String);
        if (c['path'] case final String path) {
          final file = File('${tmp.path}/$path')
            ..writeAsBytesSync(source as Uint8List);
          source = file.path;
        }
        if (c['how'] == 'read') {
          return csv.readCsv(
            source,
            readOptions: readOptions,
            parseOptions: parseOptions,
            convertOptions: convertOptions,
          );
        }
        final reader = csv.openCsv(
          source,
          readOptions: readOptions,
          parseOptions: parseOptions,
          convertOptions: convertOptions,
        );
        final batches = reader.toList();
        expect([for (final b in batches) b.numRows], expected['lengths']);
        return pa.Table.fromBatches(batches, schema: reader.schema);
      }

      final error =
          _differences.entries
              .where((e) => e.key.hasMatch(id))
              .firstOrNull
              ?.value ??
          expected['error'];
      if (error != null) {
        expect(
          run,
          throwsA(predicate((e) => arrowErrorClass(e!) == error, 'is $error')),
        );
      } else {
        final result = run();
        if (result is Uint8List) {
          expect(
            utf8.decode(result, allowMalformed: true),
            utf8.decode(
              base64Decode(expected['bytes']! as String),
              allowMalformed: true,
            ),
          );
          expect(result, base64Decode(expected['bytes']! as String));
        } else {
          final want = ipc
              .openStream(base64Decode(expected['value']! as String))
              .readAll();
          var table = result as pa.Table;
          if (expected['schema'] case final String schema) {
            // Strings that are not UTF-8 travel as binary.
            expect(table.schema.toString(), schema);
            table = pa.Table.fromArrays([
              for (final column in table.columns)
                column.type == pa.string()
                    ? pa.ChunkedArray([
                        for (final chunk in column.chunks)
                          chunk.view(pa.binary()),
                      ])
                    : column,
            ], names: table.columnNames);
          }
          _expectTable(table, want);
        }
      }
      if (expected['invalid'] case final List<Object?> invalid) {
        expect(seen, invalid);
      }
    });
  }
}

Uint8List _write(Map<String, Object?> c) {
  final table = ipc.openStream(base64Decode(c['table']! as String)).readAll();
  final o = c['options']! as Map<String, Object?>;
  final sink = BytesBuilder();
  final options = o.isEmpty
      ? null
      : csv.WriteOptions(
          includeHeader: o['include_header'] as bool? ?? true,
          batchSize: o['batch_size'] as int? ?? 1024,
          delimiter: o['delimiter'] as String? ?? ',',
          nullString: o['null_string'] as String? ?? '',
          eol: o['eol'] as String? ?? '\n',
          quotingStyle: o['quoting_style'] as String? ?? 'needed',
          quotingHeader: o['quoting_header'] as String? ?? 'needed',
        );
  if (c['batches'] case final List<Object?> lengths) {
    final writer = csv.CsvWriter(sink, table.schema, writeOptions: options);
    final batch = table.combineChunks().toBatches().single;
    var at = 0;
    for (final n in lengths.cast<int>()) {
      writer.write(batch.slice(at, n));
      at += n;
    }
    writer.close();
  } else {
    csv.writeCsv(table, sink, writeOptions: options);
  }
  return sink.takeBytes();
}
