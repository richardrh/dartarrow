// Replays tool/conformance/oracle_dataset.py: PyArrow 26 results for
// expressions and datasets.
import 'dart:convert';
import 'dart:io';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:dartarrow/dataset.dart' as ds;
import 'package:dartarrow/fs.dart' as fs;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/parquet.dart' as pq;
import 'package:test/test.dart';

import 'support/arrow_error_class.dart';
import 'support/expression.dart';

typedef _Json = Map<String, Object?>;

final _fixture = jsonDecode(
  File('test/conformance/fixtures/dataset_pyarrow.json').readAsStringSync(),
) as _Json;

pa.Table _decode(Object? encoded) =>
    ipc.openStream(base64Decode(encoded! as String)).readAll();

final _tables = [for (final t in _fixture['tables']! as List) _decode(t)];
final _schemas = {
  for (final MapEntry(:key, :value) in (_fixture['schemas']! as _Json).entries)
    key: _decode(value).schema,
};

/// The expressions of the `options` cases, by their key.
final _options = <String, Object? Function(pc.Expression f)>{
  'round': (f) => pc.round(f, ndigits: 2),
  'round_to_multiple': (f) => pc.roundToMultiple(f, multiple: 0.5),
  'min_element_wise': (f) => pc.minElementWise([f, 1], skipNulls: false),
  'is_in': (f) => pc.isIn(f, pa.array([1]), skipNulls: true),
  'index_in': (f) => pc.indexIn(f, pa.array(['a'])),
  'list_slice': (f) => pc.listSlice(f, 1, stop: 3),
  'list_slice_open': (f) =>
      pc.listSlice(f, 1, step: 2, returnFixedSizeList: true),
  'make_struct': (f) => pc.makeStruct([f], fieldNames: ['x']),
  'struct_field': (f) => pc.structField(f, [0, 1]),
  'struct_field_name': (f) => pc.structField(f, ['x']),
  'struct_field_names': (f) => pc.structField(f, ['x', 'y']),
  'map_lookup': (f) => pc.mapLookup(f, 'k', 'first'),
  'utf8_lpad': (f) => pc.utf8Lpad(f, 5, padding: 'x'),
  'utf8_trim': (f) => pc.utf8Trim(f, 'x'),
  'utf8_slice_codeunits': (f) => pc.utf8SliceCodeunits(f, 1),
  'utf8_replace_slice': (f) => pc.utf8ReplaceSlice(f, 1, 2, 'z'),
  'match_substring': (f) => pc.matchSubstring(f, 'a', ignoreCase: true),
  'replace_substring': (f) => pc.replaceSubstring(f, 'a', 'b'),
  'split_pattern': (f) => pc.splitPattern(f, ',', maxSplits: 1, reverse: true),
  'extract_regex': (f) => pc.extractRegex(f, '(?P<x>a)'),
  'utf8_normalize': (f) => pc.utf8Normalize(f, 'NFC'),
  'utf8_zero_fill': (f) => pc.utf8ZeroFill(f, 4),
  'binary_join_element_wise': (f) => pc.binaryJoinElementWise(
    [f, f, '-'],
    nullHandling: 'skip',
    nullReplacement: 'z',
  ),
  'assume_timezone': (f) => pc.assumeTimezone(f, 'UTC'),
  'strptime': (f) =>
      pc.strptime(f, format: '%Y', unit: 'ns', errorIsNull: true),
  'ceil_temporal': (f) =>
      pc.ceilTemporal(f, multiple: 2, unit: 'month', weekStartsMonday: false),
  'cast': (f) => f.cast(pa.timestamp('ms')),
  'power': (f) => pc.power(f, 2),
  'if_else': (f) => pc.ifElse(f, 1, 2),
};

Object? _plain(Object? value) => switch (value) {
  final double v => v.isNaN ? 'nan' : (v == 0 && v.isNegative ? '-0.0' : v),
  final List<Object?> v => [for (final item in v) _plain(item)],
  final Map<Object?, Object?> v => {
    for (final MapEntry(:key, value: item) in v.entries) key: _plain(item),
  },
  _ => value,
};

void _expectTable(pa.Table actual, Object? expected) {
  if (expected case {'rows': final int rows}) {
    expect(actual.numColumns, 0);
    expect(actual.numRows, rows);
    return;
  }
  final want = _tables[expected! as int];
  expect('${actual.schema}', '${want.schema}');
  expect(actual.numRows, want.numRows);
  expect(_plain(actual.toDartMap()), _plain(want.toDartMap()));
}

String _errorClass(Object error) => error is FileSystemException
    ? 'FileSystemException'
    : arrowErrorClass(error);

ds.PartitioningSource? _partitioning(Object? spec) {
  if (spec is! _Json) return null;
  final schema = _schemas[spec['schema']];
  if (spec['discover'] == true) {
    return ds.HivePartitioning.discover(
      schema: schema,
      inferDictionary: spec['infer_dictionary'] == true,
      nullFallback:
          spec['null_fallback'] as String? ?? '__HIVE_DEFAULT_PARTITION__',
    );
  }
  if (spec['null_fallback'] case final String fallback) {
    return ds.HivePartitioning(schema!, nullFallback: fallback);
  }
  if (spec['segment_encoding'] case final String encoding) {
    return ds.DirectoryPartitioning(schema!, segmentEncoding: encoding);
  }
  return ds.partitioning(
    schema: schema,
    fieldNames: (spec['field_names'] as List?)?.cast<String>(),
    flavor: spec['flavor'] as String?,
  );
}

Object? _partitioningArgument(Object? spec) =>
    spec is List ? spec.cast<String>() : _partitioning(spec) ?? spec;

void main() {
  late final Directory temporary;
  late final String base;
  setUpAll(() {
    temporary = Directory.systemTemp.createTempSync('dartarrow_ds');
    base = temporary.path.replaceAll(r'\', '/');
    for (final MapEntry(key: name, value: files)
        in (_fixture['trees']! as _Json).entries) {
      for (final MapEntry(key: path, value: data)
          in (files! as _Json).entries) {
        File('$base/$name/$path')
          ..createSync(recursive: true)
          ..writeAsBytesSync(base64Decode(data! as String));
      }
    }
  });
  tearDownAll(() => temporary.deleteSync(recursive: true));

  String local(Object? path) => (path! as String).replaceAll(r'$', base);
  String generic(String path) => path.replaceAll(base, r'$');

  ds.Dataset open(String name, _Json options) {
    final paths = options['paths'];
    final root = '$base/$name';
    final subtree = options['subtree'] == true;
    final Object source = subtree
        ? name
        : options['uri'] == true
        ? Uri.file(root).toString()
        : paths is List
        ? [for (final path in paths) '$root/$path']
        : paths == null
        ? root
        : '$root/$paths';
    return ds.dataset(
      source,
      schema: _schemas[options['schema']],
      format: options['format'],
      filesystem: subtree
          ? fs.SubTreeFileSystem(base, const fs.LocalFileSystem())
          : null,
      partitioning: _partitioningArgument(options['partitioning']),
      partitionBaseDir: options.containsKey('partition_base_dir')
          ? local(options['partition_base_dir'])
          : null,
      excludeInvalidFiles: options['exclude_invalid_files'] == true,
      ignorePrefixes:
          (options['ignore_prefixes'] as List?)?.cast<String>() ??
          const ['.', '_'],
    );
  }

  /// The result of a `read` case; tables are compared by the caller.
  Object? operate(ds.Dataset d, String op, _Json args) {
    final columns = switch (args['columns']) {
      final _Json map => {
        for (final MapEntry(:key, :value) in map.entries)
          key: expression(value),
      },
      final Object? names => names,
    };
    final filter = args.containsKey('filter')
        ? expression(args['filter'])
        : null;
    final batchSize = args['batch_size'] as int? ?? 131072;
    switch (op) {
      case 'schema':
        return d.schema.emptyTable();
      case 'files':
        return [for (final f in (d as ds.FileSystemDataset).files) generic(f)];
      case 'fragments':
        return [
          for (final f in d.getFragments(filter: filter))
            [generic((f as ds.FileFragment).path), '${f.partitionExpression}'],
        ];
      case 'row_groups':
        return [
          for (final f in d.getFragments().cast<ds.ParquetFileFragment>())
            [for (final g in f.subset(filter: filter).rowGroups) g.id],
        ];
      case 'split':
        return [
          for (final f in d.getFragments().cast<ds.ParquetFileFragment>())
            for (final s in f.splitByRowGroup(filter: filter))
              [for (final g in s.rowGroups) g.id],
        ];
      case 'table':
        return d.toTable(
          columns: columns,
          filter: filter,
          batchSize: batchSize,
        );
      case 'batches':
        return [
          for (final batch in d.toBatches(filter: filter, batchSize: batchSize))
            batch.numRows,
        ];
      case 'count':
        return d.countRows(filter: filter);
      case 'head':
        return d.head(args['n']! as int, columns: columns, filter: filter);
      case 'take':
        return d.take(args['indices']!, columns: columns, filter: filter);
      case 'filtered':
        return d.filter(expression(args['where'])).toTable(filter: filter);
      case 'filtered_fragments':
        return d.filter(filter!).getFragments().length;
      case 'sort':
        return d.sortBy([
          for (final [name, order] in (args['by']! as List).cast<List>())
            (name as String, order as String),
        ]).toTable();
      case 'replace':
        return d.replaceSchema(_schemas[args['schema']]!).toTable();
      case 'dictionaries':
        return [
          for (final values
              in (d as ds.FileSystemDataset).partitioning!.dictionaries)
            values?.toDartList(),
        ];
      default:
        throw StateError(op);
    }
  }

  pa.Table readTable(_Json c) {
    final args = c['args']! as _Json;
    final paths = c['paths'];
    final root = '$base/${c['tree']}';
    (String, String, Object?) condition(Object? c) {
      final [name, op, value] = c! as List<Object?>;
      return (name! as String, op! as String, value);
    }

    return pq.readTable(
      paths is List
          ? [for (final path in paths) '$root/$path']
          : paths == null
          ? root
          : '$root/$paths',
      columns: (args['columns'] as List?)?.cast<String>(),
      filters: switch (args['filters']) {
        null => null,
        ['expression', final Object? tree] => expression(tree),
        final List<Object?> all => [
          for (final f in all.cast<List<Object?>>())
            f.first is List ? [for (final c in f) condition(c)] : condition(f),
        ],
        _ => throw StateError('filters'),
      },
      schema: _schemas[args['schema']],
      partitioning: args.containsKey('partitioning')
          ? args['partitioning']
          : 'hive',
      ignorePrefixes:
          (args['ignore_prefixes'] as List?)?.cast<String>() ??
          const ['.', '_'],
    );
  }

  void write(_Json c, _Json expected) {
    final args = c['args']! as _Json;
    final target = temporary.createTempSync('w').path.replaceAll(r'\', '/');
    for (final path in c['before']! as List) {
      File('$target/$path')
        ..createSync(recursive: true)
        ..writeAsStringSync('old');
    }
    ds.writeDataset(
      _tables[c['table']! as int],
      target,
      format: args['format'],
      basenameTemplate: args['basename_template'] as String?,
      partitioning: _partitioningArgument(args['partitioning']),
      partitioningFlavor: args['partitioning_flavor'] as String?,
      maxPartitions: args['max_partitions'] as int? ?? 1024,
      maxRowsPerFile: args['max_rows_per_file'] as int? ?? 0,
      minRowsPerGroup: args['min_rows_per_group'] as int? ?? 0,
      maxRowsPerGroup: args['max_rows_per_group'] as int? ?? 1 << 20,
      existingDataBehavior:
          args['existing_data_behavior'] as String? ?? 'error',
      createDir: args['create_dir'] as bool? ?? true,
    );
    if (expected['error'] != null) return;
    final files = expected['value']! as _Json;
    expect(
      [
        for (final entry in Directory(target).listSync(recursive: true))
          if (entry is File)
            entry.path.replaceAll(r'\', '/').substring(target.length + 1),
      ]..sort(),
      files.keys.toList()..sort(),
    );
    for (final MapEntry(key: path, value: want) in files.entries) {
      final file = File('$target/$path');
      switch (want) {
        case final String text:
          expect(file.readAsStringSync(), text, reason: path);
        case {'rows': final int rows, 'groups': final List<Object?> groups}:
          final read = pq.ParquetFile(file);
          addTearDown(read.close);
          expect(
            [
              for (var i = 0; i < read.numRowGroups; i++)
                read.metadata.rowGroup(i).numRows,
            ],
            groups,
            reason: path,
          );
          _expectTable(read.read(), rows);
        case {'rows': final int rows}:
          _expectTable(ipc.openFile(file.readAsBytesSync()).readAll(), rows);
      }
    }
  }

  /// Cases that differ on purpose, with what is expected here.
  final deviations = <String, Object>{
    // Scalars of dictionary type hold their own value, not all of them, so
    // the partition expressions print another dictionary.
    'read hive {"partitioning": {"discover": true, "flavor": "hive", '
            '"infer_dictionary": true}} fragments {}':
        5,
    // PyArrow 26 counts 70 of 10 rows by a filter that is not a condition.
    'read hive {"partitioning": "hive"} count {"filter": ["field", "v"]}':
        'ArrowTypeError',
    // A row group whose bounds exclude the value is skipped here even if it
    // has nulls.
    for (final op in ['row_groups', 'split'])
      'read groups {} $op {"filter": ["==", ["field", "w"], ["scalar", '
          '"d"]]}': op == 'split'
          ? [
              [1],
            ]
          : [
              [1],
              <int>[],
            ],
  };
  for (final raw in _fixture['cases']! as List) {
    final c = raw as _Json;
    final id = c['id']! as String;
    final op = c['op'] as String? ?? '';
    if (deviations[id] case final wanted?) {
      test(id, () {
        Object? result;
        try {
          result = operate(
            open(c['tree']! as String, c['options']! as _Json),
            c['op']! as String,
            c['args']! as _Json,
          );
        } on Object catch (e) {
          result = _errorClass(e);
        }
        expect(wanted is int ? (result! as List).length : result, wanted);
      });
      continue;
    }
    // PyArrow 26 looks for the values in the directories only, and finds
    // none; here they are found in the file names.
    if (id.startsWith('read names {"partitioning": {"field_names"')) {
      test(id, () {
        expect((c['expected']! as _Json)['error'], 'ArrowInvalid');
        final table = open(
          c['tree']! as String,
          c['options']! as _Json,
        ).toTable();
        expect(table.toDartMap(), {
          'v': [1, 2],
          'y': [2020, 2021],
          's': ['a', 'b'],
        });
      });
      continue;
    }
    // A name such as `y=q%2F` or `"` is not a file on every platform.
    final windows = Platform.isWindows && c['kind'] == 'write';
    test(id, skip: windows ? 'File names' : null, () {
      final expected = c['expected']! as _Json;
      final want = expected['value'];
      void run() {
        switch (c['kind']) {
          case 'expr' when op == 'print':
            final parsed = expression(c['tree']);
            expect('$parsed', (want! as _Json)['text']);
            expect(parsed.equals(expression(c['tree'])), isTrue);
          case 'expr':
            final table = _tables[c['table']! as int];
            final result = table.filter(expression(c['tree']));
            if (want != null) _expectTable(result, want);
          case 'options':
            final key = id.substring('options '.length);
            expect('${_options[key]!(pc.field('a'))}', want);
          case 'partitioning' when op == 'make':
            _partitioning(c['spec']);
          case 'partitioning':
            final scheme = _partitioning(c['spec'])! as ds.Partitioning;
            if (op == 'parse') {
              final parsed = scheme.parse(c['path']! as String);
              if (want != null) expect('$parsed', want);
            } else {
              final (directory, prefix) = scheme.format(expression(c['tree']));
              if (want != null) expect([directory, prefix], want);
            }
          case 'read':
            final dataset = open(c['tree']! as String, c['options']! as _Json);
            final result = operate(dataset, op, c['args']! as _Json);
            if (expected['error'] != null) return;
            result is pa.Table
                ? _expectTable(result, want)
                : expect(result, want);
          case 'read_table':
            final result = readTable(c);
            if (want != null) _expectTable(result, want);
          case 'write':
            write(c, expected);
        }
      }

      if (expected['error'] case final String error) {
        Object? caught;
        try {
          run();
        } on Object catch (e) {
          caught = e;
        }
        if (caught == null) fail('Expected $error');
        expect(_errorClass(caught), error, reason: '$caught');
      } else {
        run();
      }
    });
  }
}
