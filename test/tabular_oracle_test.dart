// Differential test against tool/conformance/oracle_tabular.py (PyArrow 26).
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

import 'support/fixture_loader.dart';

// ------------------------------------------------------------ normalizing

String tstr(pa.DataType t) => switch (t) {
  pa.NullType() => 'null',
  pa.BooleanType() => 'bool',
  pa.IntegerType(:final signed, :final bitWidth) =>
    '${signed ? 'int' : 'uint'}$bitWidth',
  pa.FloatingType(:final bitWidth) => 'float$bitWidth',
  pa.Utf8Type(:final offsetWidth) => switch (offsetWidth) {
    pa.OffsetWidth.normal => 'string',
    pa.OffsetWidth.large => 'large_string',
    pa.OffsetWidth.view => 'string_view',
  },
  pa.BinaryType(:final offsetWidth) => switch (offsetWidth) {
    pa.OffsetWidth.normal => 'binary',
    pa.OffsetWidth.large => 'large_binary',
    pa.OffsetWidth.view => 'binary_view',
  },
  pa.FixedSizeBinaryType(:final byteWidth) => 'fixed_size_binary[$byteWidth]',
  pa.DecimalType(:final bitWidth, :final precision, :final scale) =>
    'decimal$bitWidth($precision,$scale)',
  pa.DateType(:final unit) => unit == pa.DateUnit.day ? 'date32' : 'date64',
  pa.TimestampType(:final unit, :final timeZone) =>
    'timestamp[${_unit(unit)},${timeZone ?? ''}]',
  pa.TimeType(:final unit) => 'time${unit.index < 2 ? 32 : 64}[${_unit(unit)}]',
  pa.DurationType(:final unit) => 'duration[${_unit(unit)}]',
  pa.ListType(:final valueField, :final offsetWidth, view: false) =>
    '${offsetWidth == pa.OffsetWidth.large ? 'large_list' : 'list'}'
        '<${fstr(valueField)}>',
  pa.FixedSizeListType(:final valueField, :final size) =>
    'fixed_size_list[$size]<${fstr(valueField)}>',
  pa.MapType(:final keyField, :final valueField, :final keysSorted) =>
    'map<${fstr(keyField)},${fstr(valueField)},${keysSorted ? 1 : 0}>',
  pa.StructType(:final fields) => 'struct<${fields.map(fstr).join(',')}>',
  pa.DictionaryType(:final indexType, :final valueType, :final ordered) =>
    'dictionary<${tstr(indexType)},${tstr(valueType)},${ordered ? 1 : 0}>',
  _ => throw UnsupportedError('unhandled type $t'),
};

String _unit(pa.TimeUnit unit) => const ['s', 'ms', 'us', 'ns'][unit.index];

String fstr(pa.Field f) => '${f.name}:${tstr(f.type)}${f.nullable ? '' : '!'}';

Object? md(pa.ByteMetadata? m) {
  if (m == null) return null;
  final pairs = [
    for (final e in m.entries) [utf8.decode(e.key), utf8.decode(e.value)],
  ]..sort((a, b) => a[0].compareTo(b[0]));
  return pairs;
}

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Object? jv(Object? v) => switch (v) {
  Uint8List b => {r'$b': hex(b)},
  Map m => {for (final e in m.entries) e.key as String: jv(e.value)},
  List l => [for (final x in l) jv(x)],
  BigInt b => b.toInt(),
  _ => v,
};

Map<String, Object?> field(pa.Field f) => {
  'name': f.name,
  'type': tstr(f.type),
  'nullable': f.nullable,
  'metadata': md(f.metadata),
};

Map<String, Object?> schema(pa.Schema s) => {
  'fields': [for (final f in s.fields) field(f)],
  'metadata': md(s.metadata),
};

Object? norm(Object? r) => switch (r) {
  pa.Table t => {
    'kind': 'table',
    'schema': schema(t.schema),
    'rows': t.numRows,
    'columns': [
      for (final c in t.columns)
        [for (final ch in c.chunks) jv(ch.toDartList())],
    ],
  },
  pa.RecordBatch b => {
    'kind': 'batch',
    'schema': schema(b.schema),
    'rows': b.numRows,
    'columns': [for (final c in b.columns) jv(c.toDartList())],
  },
  pa.Schema s => {'kind': 'schema', ...schema(s)},
  pa.Field f => {'kind': 'field', ...field(f)},
  pa.ChunkedArray c => {
    'kind': 'chunked',
    'type': tstr(c.type),
    'chunks': [for (final ch in c.chunks) jv(ch.toDartList())],
  },
  pa.Array a => {
    'kind': 'array',
    'type': tstr(a.type),
    'values': jv(a.toDartList()),
  },
  pa.Buffer b => {'kind': 'buffer', 'hex': b.hex(), 'mutable': b.isMutable},
  (int, int) s => [s.$1, s.$2],
  List l => [for (final x in l) norm(x)],
  _ => jv(r),
};

String errorClass(Object e) => switch (e) {
  pa.ArrowInvalid() => 'ArrowInvalid',
  pa.ArrowTypeError() => 'ArrowTypeError',
  RangeError() => 'RangeError',
  ArgumentError() => 'ArgumentError',
  UnsupportedError() => 'UnsupportedError',
  FormatException() => 'FormatException',
  _ => 'Unexpected ${e.runtimeType}: $e',
};

// ------------------------------------------------------------ inputs

pa.Table tbl() => pa
    .table({
      'a': [1, 2],
      'b': ['x', 'y'],
    })
    .replaceSchemaMetadata({'k': 'v'});

pa.RecordBatch bat() => pa
    .recordBatch({
      'a': [1, 2],
      'b': ['x', 'y'],
    })
    .replaceSchemaMetadata({'k': 'v'});

pa.Table dup() => pa.table(
  [
    pa.array([1, 2]),
    pa.array([3, 4]),
    pa.array([5, 6]),
  ],
  names: ['a', 'b', 'a'],
);

final structType = pa.struct([
  pa.field('x', pa.int64(), nullable: false, metadata: {'q': 'r'}),
  pa.field('y', pa.struct([pa.field('p', pa.string())])),
]);

pa.Array structArray() => pa.array([
  {
    'x': 1,
    'y': {'p': 'a'},
  },
  null,
  {'x': 3, 'y': null},
], type: structType);

pa.Table chunked() => pa.table({
  'a': pa.chunkedArray([
    [1],
    [2, 3],
  ]),
  'b': pa.chunkedArray([
    [4, 5],
    [6],
  ]),
});

pa.Array dictOf(List<int?> indices, List<String?> values, [pa.DataType? i]) =>
    pa.Array.fromDictionary(
      pa.array(indices, type: i ?? pa.int32()),
      pa.array(values, type: pa.string()),
    );

pa.Table dicts() => pa.table({
  'd': pa.chunkedArray([
    dictOf([0, 1, null], ['a', 'b']),
    dictOf([0, 1], ['c', 'a']),
  ]),
  'n': pa.chunkedArray([
    [1, 2, 3],
    [4, 5],
  ]),
});

pa.Table tableA() => pa
    .table({
      'a': pa.array([1, 2], type: pa.int32()),
      'b': ['x', 'y'],
    })
    .replaceSchemaMetadata({'m': '1'});

pa.Schema sch() =>
    pa.schema([('a', pa.int32()), ('b', pa.string())], metadata: {'m': '1'});

final types = <String, pa.DataType>{
  'i8': pa.int8(),
  'i16': pa.int16(),
  'i32': pa.int32(),
  'i64': pa.int64(),
  'u8': pa.uint8(),
  'u16': pa.uint16(),
  'u32': pa.uint32(),
  'u64': pa.uint64(),
  'f16': pa.float16(),
  'f32': pa.float32(),
  'f64': pa.float64(),
  'd32': pa.decimal32(3, 1),
  'd64': pa.decimal64(12, 3),
  'd128': pa.decimal128(5, 2),
  'd256': pa.decimal256(40, 1),
  's': pa.string(),
  'ls': pa.largeString(),
  'b': pa.binary(),
  'lb': pa.largeBinary(),
  'fb': pa.binary(3),
  'date32': pa.date32(),
  'date64': pa.date64(),
  'ts_s': pa.timestamp('s'),
  'ts_ms': pa.timestamp('ms'),
  'ts_utc': pa.timestamp('s', tz: 'UTC'),
  't32': pa.time32('s'),
  't64': pa.time64('ns'),
  'dur_s': pa.duration('s'),
  'dur_ms': pa.duration('ms'),
  'list': pa.listType(pa.int8()),
  'llist': pa.largeList(pa.int16()),
  'fsl2': pa.listType(pa.int8(), listSize: 2),
  'fsl3': pa.listType(pa.int8(), listSize: 3),
  'map': pa.mapType(pa.string(), pa.int8()),
  'st': pa.struct([pa.field('x', pa.int8())]),
  'st2': pa.struct([pa.field('y', pa.int8()), pa.field('x', pa.int16())]),
  'dict': pa.dictionary(pa.int8(), pa.string()),
  'dict2': pa.dictionary(pa.int32(), pa.largeString()),
  'dicto': pa.dictionary(pa.int8(), pa.string(), ordered: true),
  'bool': pa.boolType(),
  'null': pa.nullType(),
};

Map<String, pa.Array> nbytesArrays() {
  final a = pa.array([1, null, 3, 4]);
  final s = pa.array(['a', 'bb', null, 'dddd']);
  return {
    'int': a,
    'int.slice': a.slice(1, 2),
    'int.noNull': pa.array([1, 2, 3]),
    'str': s,
    'str.slice': s.slice(1, 2),
    'largeStr': pa.array(['ab', 'c'], type: pa.largeString()),
    'bool.slice': pa
        .array([
          for (var i = 0; i < 4; i++) ...[true, false, null],
        ])
        .slice(3, 7),
    'list.slice': pa
        .array([
          [1, 2],
          null,
          [3],
        ])
        .slice(1, 2),
    'struct.slice': pa
        .array([
          {'x': 1},
          {'x': 2},
          {'x': 3},
        ])
        .slice(1),
    'dict.slice': dictOf([0, 1, 0], ['a', 'b']).slice(1),
    'null': pa.array([null, null]),
    'int32.slice': pa.array([1, 2, 3], type: pa.int32()).slice(1, 1),
    'fsl': pa
        .array([
          [1, 2],
          [3, 4],
          null,
        ], type: pa.listType(pa.int8(), listSize: 2))
        .slice(1),
    'decimal': pa.array([
      pa.DecimalValue(BigInt.one, 0),
      null,
    ], type: pa.decimal128(5, 0)),
    'fixedBinary': pa
        .array([
          Uint8List.fromList([97, 98]),
          Uint8List.fromList([99, 100]),
        ], type: pa.binary(2))
        .slice(1),
    'empty': pa.array(<int>[], type: pa.int64()),
  };
}

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List fromHex(String h) => Uint8List.fromList([
  for (var i = 0; i < h.length; i += 2)
    int.parse(h.substring(i, i + 2), radix: 16),
]);

// ------------------------------------------------------------ cases

typedef Case = Object? Function();

Map<String, Case> cases(Map<String, Object?> fixtures) {
  final c = <String, Case>{};
  void add(String id, Case fn) {
    if (c.containsKey(id)) throw StateError('duplicate $id');
    c[id] = fn;
  }

  for (final kind in ['table', 'batch']) {
    final isTable = kind == 'table';
    Object x() => isTable ? tbl() : bat();
    dynamic X() => x();
    add('$kind.append.name', () => X().appendColumn('c', pa.array([1, 2])));
    add(
      '$kind.append.field',
      () => X().appendColumn(
        pa.field('c', pa.int64(), nullable: false, metadata: {'f': '1'}),
        pa.array([1, null]),
      ),
    );
    add(
      '$kind.append.fieldTypeMismatch',
      () => X().appendColumn(pa.field('c', pa.int8()), pa.array([1, 2])),
    );
    add(
      '$kind.append.lengthMismatch',
      () => X().appendColumn('c', pa.array([1])),
    );
    add('$kind.append.dupName', () => X().appendColumn('a', pa.array([7, 8])));
    add('$kind.add.0', () => X().addColumn(0, 'c', pa.array([1, 2])));
    add('$kind.add.end', () => X().addColumn(2, 'c', pa.array([1, 2])));
    add('$kind.add.past', () => X().addColumn(3, 'c', pa.array([1, 2])));
    add('$kind.add.negative', () => X().addColumn(-1, 'c', pa.array([1, 2])));
    add('$kind.set.1', () => X().setColumn(1, 'c', pa.array([1, 2])));
    add('$kind.set.end', () => X().setColumn(2, 'c', pa.array([1, 2])));
    add('$kind.set.negative', () => X().setColumn(-1, 'c', pa.array([1, 2])));
    add('$kind.set.lengthMismatch', () => X().setColumn(0, 'c', pa.array([1])));
    add('$kind.remove.0', () => X().removeColumn(0));
    add('$kind.remove.end', () => X().removeColumn(2));
    add('$kind.remove.negative', () => X().removeColumn(-1));
    add('$kind.drop.name', () => X().dropColumns('a'));
    add('$kind.drop.list', () => X().dropColumns(['b', 'a']));
    add('$kind.drop.empty', () => X().dropColumns(<String>[]));
    add('$kind.drop.missing', () => X().dropColumns(['a', 'z']));
    add('$kind.rename.list', () => X().renameColumns(['p', 'q']));
    add('$kind.rename.short', () => X().renameColumns(['p']));
    add('$kind.rename.map', () => X().renameColumns({'a': 'p'}));
    add('$kind.rename.mapMissing', () => X().renameColumns({'z': 'p'}));
    add('$kind.field.0', () => X().field(0));
    add('$kind.field.name', () => X().field('b'));
    add('$kind.field.negative', () => X().field(-1));
    add('$kind.field.past', () => X().field(5));
    add('$kind.field.missing', () => X().field('z'));
    add('$kind.column.negative', () => X().column(-1));
    add('$kind.column.tooNegative', () => X().column(-3));
    add('$kind.shape', () => X().shape);
    add('$kind.select.negative', () => X().select([-1]));
    add('$kind.select.repeat', () => X().select(['a', 'a']));
    add(
      '$kind.cast.metadata',
      () => X().cast(pa.schema([('a', pa.int8()), ('b', pa.string())])),
    );
    add(
      '$kind.cast.targetMetadata',
      () => X().cast(
        pa.schema([('a', pa.int8()), ('b', pa.string())], metadata: {'z': '1'}),
      ),
    );
    add(
      '$kind.cast.names',
      () => X().cast(pa.schema([('a', pa.int8()), ('c', pa.string())])),
    );
    add('$kind.cast.count', () => X().cast(pa.schema([('a', pa.int8())])));
    add(
      '$kind.cast.nonNull',
      () => X().cast(
        pa.schema([
          pa.field('a', pa.int8(), nullable: false),
          ('b', pa.string()),
        ]),
      ),
    );
    add(
      '$kind.equals.ignoresMetadata',
      () => X().equals(X().replaceSchemaMetadata(null)),
    );
    add(
      '$kind.equals.checkMetadata',
      () => X().equals(X().replaceSchemaMetadata(null), checkMetadata: true),
    );
    add('$kind.toStructArray', () => X().toStructArray());
    Object fromArrays(
      List<Object?> arrays, {
      List<String>? names,
      pa.Schema? schema,
    }) => isTable
        ? pa.Table.fromArrays(arrays, names: names, schema: schema)
        : pa.RecordBatch.fromArrays(arrays, names: names, schema: schema);
    Object fromMap(Map<String, Object?> data, pa.Schema schema) => isTable
        ? pa.Table.fromDartMap(data, schema: schema)
        : pa.RecordBatch.fromDartMap(data, schema: schema);
    add(
      '$kind.fromArrays.namesLength',
      () => fromArrays(
        [
          pa.array([1]),
        ],
        names: ['a', 'b'],
      ),
    );
    add(
      '$kind.fromArrays.noNames',
      () => fromArrays([
        pa.array([1]),
      ]),
    );
    add(
      '$kind.fromArrays.schemaCount',
      () => fromArrays([
        pa.array([1]),
      ], schema: pa.schema([('a', pa.int8()), ('b', pa.int8())])),
    );
    add(
      '$kind.fromArrays.schemaCasts',
      () => fromArrays([
        pa.array([1]),
      ], schema: pa.schema([('a', pa.int8())])),
    );
    add(
      '$kind.fromArrays.lengths',
      () => fromArrays(
        [
          pa.array([1]),
          pa.array([1, 2]),
        ],
        names: ['a', 'b'],
      ),
    );
    add(
      '$kind.fromDict.missing',
      () => fromMap({
        'a': [1],
      }, pa.schema([('b', pa.int64())])),
    );
    add(
      '$kind.fromDict.extra',
      () => fromMap({
        'a': [1],
        'z': [2],
      }, pa.schema([('a', pa.int64())])),
    );
    add(
      '$kind.fromStruct.masked',
      () => isTable
          ? pa.Table.fromStructArray(structArray())
          : pa.RecordBatch.fromStructArray(structArray()),
    );
    add(
      '$kind.fromStruct.notStruct',
      () => isTable
          ? pa.Table.fromStructArray(pa.array([1]))
          : pa.RecordBatch.fromStructArray(pa.array([1])),
    );
  }

  add('batch.append.list', () => bat().appendColumn('c', [5, 6]));
  add(
    'table.append.chunks',
    () => tbl().appendColumn('c', [
      [1],
      [2],
    ]),
  );
  add(
    'table.append.chunked',
    () => tbl().appendColumn(
      'c',
      pa.chunkedArray([
        [1],
        [2],
      ]),
    ),
  );
  add('table.drop.alias', () => tbl().drop('b'));
  add('dup.drop.ambiguous', () => dup().dropColumns('a'));
  add('dup.rename.mapAll', () => dup().renameColumns({'a': 'z', 'b': 'a'}));
  add('dup.select.ambiguous', () => dup().select(['a']));
  add('dup.field.ambiguous', () => dup().field('a'));

  pa.Table s() => pa
      .table({
        's': structArray(),
        'n': [1, 2, 3],
      })
      .replaceSchemaMetadata({'m': '1'});
  add('table.flatten', () => s().flatten());
  add('table.flatten.twice', () => s().flatten().flatten());
  add(
    'table.flatten.chunked',
    () => pa.table({
      's': pa.chunkedArray([structArray().slice(1), structArray().slice(0, 1)]),
    }).flatten(),
  );
  add(
    'table.flatten.emptyChunks',
    () => pa.table({'s': pa.chunkedArray([], type: structType)}).flatten(),
  );
  add(
    'table.flatten.fieldMetadata',
    () => pa.Table.fromArrays(
      [structArray()],
      schema: pa.schema([
        pa.field('s', structType, nullable: false, metadata: {'p': 'q'}),
      ]),
    ).flatten(),
  );
  add(
    'table.fromStruct.chunked',
    () => pa.Table.fromStructArray(
      pa.chunkedArray([structArray(), structArray().slice(1)]),
    ),
  );
  add(
    'table.fromStruct.emptyChunked',
    () => pa.Table.fromStructArray(pa.chunkedArray([], type: structType)),
  );
  add('table.toStruct.chunks', () => chunked().toStructArray());
  add(
    'table.toStruct.maxChunk',
    () => chunked().toStructArray(maxChunkSize: 1),
  );
  add(
    'table.toStruct.empty',
    () => pa.table({'a': pa.chunkedArray([], type: pa.int8())}).toStructArray(),
  );
  add(
    'table.toStruct.metadataField',
    () => pa.Table.fromArrays(
      [
        pa.array([1]),
      ],
      schema: pa.schema([
        pa.field('a', pa.int64(), nullable: false, metadata: {'k': 'v'}),
      ]),
    ).toStructArray(),
  );

  Object unifyDetail(pa.Table t) {
    final unified = t.unifyDictionaries();
    final col = unified.column('d');
    return {
      'dictionaries': [
        for (final ch in col.chunks) jv(ch.dictionary!.toDartList()),
      ],
      'indices': [
        for (final ch in col.chunks)
          [
            for (var i = 0; i < ch.length; i++)
              ch[i].isValid
                  ? (ch[i] as pa.DictionaryScalar).index.asDart()
                  : null,
          ],
      ],
      'table': norm(unified),
    };
  }

  add('table.unifyDictionaries', () => unifyDetail(dicts()));
  add(
    'table.unifyDictionaries.shared',
    () => unifyDetail(
      pa.table({
        'd': pa.chunkedArray([
          for (var i = 0; i < 2; i++) dictOf([0], ['a']),
        ]),
      }),
    ),
  );
  add(
    'table.unifyDictionaries.empty',
    () => pa.table({
      'd': pa.chunkedArray([], type: pa.dictionary(pa.int32(), pa.string())),
    }).unifyDictionaries(),
  );

  for (final MapEntry(:key, :value) in nbytesArrays().entries) {
    add('nbytes.array.$key', () => [value.nbytes, value.getTotalBufferSize()]);
  }
  pa.RecordBatch nb() => pa.recordBatch({
    'a': pa.array([1, null, 3, 4]),
    's': pa.array(['a', 'bb', null, 'dddd']),
  });
  add('nbytes.batch', () => [nb().nbytes, nb().getTotalBufferSize()]);
  add('nbytes.batch.slice', () {
    final b = nb().slice(1, 2);
    return [b.nbytes, b.getTotalBufferSize()];
  });
  add('nbytes.table.sharedChunks', () {
    final a = pa.array([1, null, 3, 4]);
    final s = pa.array(['a', 'bb', null, 'dddd']);
    final t = pa.table({
      'a': pa.chunkedArray([a, a.slice(1)]),
      's': pa.chunkedArray([s, s.slice(1)]),
    });
    return [t.nbytes, t.getTotalBufferSize()];
  });
  add('nbytes.table.slice', () {
    final t = pa
        .table({
          'a': pa.array([1, null, 3, 4]),
        })
        .slice(1, 2);
    return [t.nbytes, t.getTotalBufferSize()];
  });
  add('nbytes.chunked', () {
    final a = pa.array([1, null, 3, 4]);
    final c = pa.chunkedArray([a, a.slice(2)]);
    return [c.nbytes, c.getTotalBufferSize()];
  });

  final other = <String, pa.Table Function()>{
    'same': () => pa
        .table({
          'a': pa.array([3], type: pa.int32()),
          'b': ['z'],
        })
        .replaceSchemaMetadata({'m': '2'}),
    'reordered': () => pa.table({
      'b': ['z'],
      'a': pa.array([3], type: pa.int32()),
    }),
    'missing': () => pa.table({
      'a': pa.array([3], type: pa.int32()),
    }),
    'wider': () => pa.table({
      'a': pa.array([3], type: pa.int64()),
      'b': ['z'],
    }),
    'nullType': () => pa.table({
      'a': pa.array([null]),
      'b': ['z'],
    }),
    'extra': () => pa.table({
      'a': pa.array([3], type: pa.int32()),
      'b': ['z'],
      'c': [1.5],
    }),
    'incompatible': () => pa.table({
      'a': pa.array(['q']),
      'b': ['z'],
    }),
    'large': () => pa.table({
      'a': pa.array([3], type: pa.int32()),
      'b': pa.array(['z'], type: pa.largeString()),
    }),
    'nonNull': () => pa
        .table({
          'a': pa.array([3], type: pa.int32()),
          'b': ['z'],
        })
        .cast(
          pa.schema([
            pa.field('a', pa.int32(), nullable: false),
            ('b', pa.string()),
          ]),
        ),
    'fieldMetadata': () => pa
        .table({
          'a': pa.array([3], type: pa.int32()),
          'b': ['z'],
        })
        .cast(
          pa.schema([
            pa.field('a', pa.int32(), metadata: {'f': '1'}),
            ('b', pa.string()),
          ]),
        ),
  };
  for (final po in ['none', 'default', 'permissive']) {
    for (final MapEntry(:key, :value) in other.entries) {
      add(
        'concat.$po.$key',
        () => pa.concatTables([tableA(), value()], promoteOptions: po),
      );
    }
  }
  add('concat.empty', () => pa.concatTables([]));
  add('concat.single', () => pa.concatTables([tableA()]));
  add(
    'concat.badOption',
    () => pa.concatTables([tableA()], promoteOptions: 'bad'),
  );
  add(
    'concat.emptySlice',
    () => pa.concatTables([tableA().slice(0, 0), tableA()]),
  );
  add(
    'concat.nonNullFirst',
    () => pa.concatTables([
      other['nonNull']!(),
      tableA(),
    ], promoteOptions: 'default'),
  );
  add(
    'concat.three',
    () => pa.concatTables([
      tableA(),
      other['missing']!(),
      other['extra']!(),
    ], promoteOptions: 'default'),
  );
  add('concat.chunked', () => pa.concatTables([chunked(), chunked().slice(1)]));
  add(
    'concat.permissive.dictionary',
    () => pa.concatTables([
      pa.table({
        'd': dictOf([0], ['a']),
      }),
      pa.table({
        'd': dictOf([0], ['b'], pa.int8()),
      }),
    ], promoteOptions: 'permissive'),
  );

  pa.RecordBatch b1() => pa
      .recordBatch({
        'a': [1],
      })
      .replaceSchemaMetadata({'m': '1'});
  pa.RecordBatch b2() => pa.recordBatch({
    'a': [2, 3],
  });
  add('concatBatches.metadataFirst', () => pa.concatBatches([b1(), b2()]));
  add('concatBatches.noMetadataFirst', () => pa.concatBatches([b2(), b1()]));
  add('concatBatches.empty', () => pa.concatBatches([]));
  add(
    'concatBatches.names',
    () => pa.concatBatches([
      b1(),
      pa.recordBatch({
        'b': [1],
      }),
    ]),
  );
  add(
    'concatBatches.types',
    () => pa.concatBatches([
      b1(),
      pa.recordBatch({
        'a': pa.array([1], type: pa.int8()),
      }),
    ]),
  );
  add(
    'concatBatches.dictionary',
    () => pa.concatBatches([
      pa.recordBatch({
        'd': dictOf([0, 1], ['a', 'b']),
      }),
      pa.recordBatch({
        'd': dictOf([0, 1], ['b', 'c']),
      }),
    ]),
  );

  pa.Schema s1() =>
      pa.schema([('a', pa.int32()), ('b', pa.string())], metadata: {'m': '1'});
  pa.Schema s2() => pa.schema(
    [
      pa.field('b', pa.string(), metadata: {'f': '2'}),
      ('c', pa.nullType()),
      ('a', pa.int32()),
    ],
    metadata: {'m': '2', 'n': '3'},
  );
  add('unify.basic', () => pa.unifySchemas([s1(), s2()]));
  add('unify.reverse', () => pa.unifySchemas([s2(), s1()]));
  add(
    'unify.none',
    () => pa.unifySchemas([s1(), s2()], promoteOptions: 'none'),
  );
  add('unify.empty', () => pa.unifySchemas([]));
  add(
    'unify.dupFirst',
    () => pa.unifySchemas([
      pa.schema([('a', pa.int8()), ('a', pa.int8())]),
    ]),
  );
  add(
    'unify.dupLater',
    () => pa.unifySchemas([
      s1(),
      pa.schema([('a', pa.int8()), ('a', pa.int8())]),
    ]),
  );
  add(
    'unify.nullability',
    () => pa.unifySchemas([
      pa.schema([pa.field('a', pa.int8(), nullable: false)]),
      pa.schema([pa.field('a', pa.int8())]),
    ]),
  );
  add(
    'unify.nullToNonNull',
    () => pa.unifySchemas([
      pa.schema([pa.field('a', pa.nullType())]),
      pa.schema([pa.field('a', pa.int8(), nullable: false)]),
    ]),
  );
  add(
    'unify.nonNullWiden',
    () => pa.unifySchemas([
      pa.schema([pa.field('a', pa.int16(), nullable: false)]),
      pa.schema([pa.field('a', pa.int8(), nullable: false)]),
    ], promoteOptions: 'permissive'),
  );
  add(
    'unify.structDefault',
    () => pa.unifySchemas([
      pa.schema([
        ('s', pa.struct([pa.field('x', pa.int8())])),
      ]),
      pa.schema([
        (
          's',
          pa.struct([pa.field('y', pa.string()), pa.field('x', pa.nullType())]),
        ),
      ]),
    ]),
  );
  add(
    'unify.tzMismatch',
    () => pa.unifySchemas([
      pa.schema([('t', pa.timestamp('s', tz: 'UTC'))]),
      pa.schema([('t', pa.timestamp('s', tz: '+01:00'))]),
    ], promoteOptions: 'permissive'),
  );
  add(
    'unify.tzMissing',
    () => pa.unifySchemas([
      pa.schema([('t', pa.timestamp('s', tz: 'UTC'))]),
      pa.schema([('t', pa.timestamp('s'))]),
    ], promoteOptions: 'permissive'),
  );
  add(
    'unify.listFieldName',
    () => pa.unifySchemas([
      pa.schema([('l', pa.listType(pa.field('item', pa.int8())))]),
      pa.schema([('l', pa.listType(pa.field('element', pa.nullType())))]),
    ]),
  );
  final names = types.keys.toList();
  for (final po in ['default', 'permissive']) {
    for (var i = 0; i < names.length; i++) {
      for (final n2 in names.skip(i + 1)) {
        final n1 = names[i];
        add(
          'unify.$po.$n1.$n2',
          () => pa
              .unifySchemas([
                pa.schema([('x', types[n1]!)]),
                pa.schema([('x', types[n2]!)]),
              ], promoteOptions: po)
              .field('x'),
        );
      }
    }
  }

  pa.Field f() => pa.field('c', pa.int8());
  add('schema.append', () => sch().append(f()));
  add('schema.insert.0', () => sch().insert(0, f()));
  add('schema.insert.end', () => sch().insert(2, f()));
  add('schema.insert.past', () => sch().insert(3, f()));
  add('schema.insert.negative', () => sch().insert(-1, f()));
  add('schema.remove.0', () => sch().remove(0));
  add('schema.remove.end', () => sch().remove(2));
  add('schema.remove.negative', () => sch().remove(-1));
  add('schema.set.0', () => sch().set(0, f()));
  add('schema.set.end', () => sch().set(2, f()));
  add('schema.set.past', () => sch().set(3, f()));
  add('schema.set.negative', () => sch().set(-1, f()));
  add('schema.field.negative', () => sch().field(-1));
  add('schema.field.past', () => sch().field(5));
  add('schema.field.missing', () => sch().field('z'));
  add('schema.withMetadata', () => sch().withMetadata({'n': '2'}));
  add('schema.emptyTable', () => sch().emptyTable());
  add(
    'schema.emptyTable.nested',
    () => pa.schema([
      ('d', pa.dictionary(pa.int8(), pa.string())),
      ('l', pa.listType(pa.int8())),
      ('s', pa.struct([pa.field('x', pa.int8())])),
    ]).emptyTable(),
  );
  add(
    'schema.equals.emptyMetadata',
    () => sch().equals(sch().withMetadata({}), checkMetadata: true),
  );
  add(
    'field.flatten.struct',
    () => pa
        .field(
          's',
          pa.struct([
            pa.field('x', pa.int8(), nullable: false, metadata: {'k': 'v'}),
            pa.field('y', pa.string()),
          ]),
          nullable: false,
          metadata: {'a': 'b'},
        )
        .flatten(),
  );
  add(
    'field.flatten.nullableParent',
    () => pa
        .field('s', pa.struct([pa.field('x', pa.int8(), nullable: false)]))
        .flatten(),
  );
  add(
    'field.flatten.plain',
    () => pa.field('n', pa.int64(), nullable: false).flatten(),
  );

  pa.Buffer hw() => pa.Buffer(bytes('hello world'));
  add(
    'buffer.basic',
    () => [hw().size, hw().isMutable, hw().hex(), jv(hw().toBytes())],
  );
  add('buffer.slice', () {
    final s = hw().slice(6);
    return [norm(s), norm(s.parent), norm(s.slice(1).parent)];
  });
  add('buffer.slice.atEnd', () => hw().slice(11));
  add('buffer.slice.pastEnd', () => hw().slice(12));
  add('buffer.slice.negative', () => hw().slice(-1));
  add('buffer.slice.tooLong', () => hw().slice(2, 20));
  add('buffer.slice.negativeLength', () => hw().slice(2, -1));
  add(
    'buffer.equals',
    () => [
      hw().equals(pa.Buffer(bytes('hello world'))),
      hw().equals(hw().slice(1)),
      hw() == pa.Buffer(bytes('hello world')),
    ],
  );
  add('buffer.index', () => [hw()[1], hw()[-1]]);
  add('buffer.index.past', () => hw()[11]);
  add('buffer.allocate', () => pa.allocateBuffer(5));
  add('buffer.allocate.sliceImmutable', () => pa.allocateBuffer(4).slice(1));
  add('buffer.allocate.zero', () => pa.allocateBuffer(0));
  add('buffer.allocate.negative', () => pa.allocateBuffer(-1));
  add('buffer.resizable', () {
    final r = pa.allocateBuffer(3, resizable: true) as pa.ResizableBuffer;
    r.resize(5);
    return r;
  });
  add('buffer.resizable.shrink', () {
    final r = pa.allocateBuffer(3, resizable: true) as pa.ResizableBuffer;
    r.resize(2);
    return r;
  });
  add(
    'buffer.resizable.negative',
    () => (pa.allocateBuffer(3, resizable: true) as pa.ResizableBuffer).resize(
      -1,
    ),
  );
  add('buffer.hex.empty', () => pa.Buffer(Uint8List(0)).hex());

  final data = Uint8List.fromList([
    for (var i = 0; i < 3; i++) ...utf8.encode('hello hello hello hello world'),
    for (var i = 0; i < 256; i++) i,
  ]);
  Object fromPyArrow(String id) {
    final expected = ((fixtures[id] as Map)['ok'] as Map)
        .cast<String, Object?>();
    final codec = id.split('.')[1];
    final size = expected['size'] as int;
    final plain = pa.decompress(
      fromHex(expected['compressed'] as String),
      decompressedSize: size,
      codec: codec,
    );
    return {
      'compressed': expected['compressed'],
      'size': size,
      'plain': plain.hex().toLowerCase(),
    };
  }

  for (final name in [
    'lz4',
    'lz4_frame',
    'LZ4',
    'lz4_raw',
    'zstd',
    'Zstd',
    'snappy',
    'gzip',
  ]) {
    add(
      'codec.$name.info',
      () => [
        pa.Codec(name).name,
        pa.Codec.isAvailable(name),
        pa.Codec.supportsCompressionLevel(name),
      ],
    );
    add(
      'codec.$name.roundTrip',
      () => pa.decompress(
        pa.compress(data, codec: name),
        decompressedSize: data.length,
        codec: name,
      ),
    );
    add(
      'codec.$name.fromPyArrow',
      () => fromPyArrow('codec.$name.fromPyArrow'),
    );
    add(
      'codec.$name.noSize',
      () => pa.decompress(pa.compress(data, codec: name), codec: name),
    );
    if (name != 'snappy') {
      add(
        'codec.$name.tooSmall',
        () => pa.Codec(name).decompress(
          pa.Codec(name).compress(data),
          decompressedSize: data.length - 1,
        ),
      );
    }
    add(
      'codec.$name.empty',
      () => pa.decompress(
        pa.compress(Uint8List(0), codec: name),
        decompressedSize: 0,
        codec: name,
      ),
    );
    add(
      'codec.$name.emptyFromPyArrow',
      () => fromPyArrow('codec.$name.emptyFromPyArrow'),
    );
  }
  for (final name in ['lz4', 'zstd', 'gzip']) {
    add(
      'codec.$name.levels',
      () => [
        pa.Codec.minimumCompressionLevel(name),
        pa.Codec.maximumCompressionLevel(name),
        pa.Codec.defaultCompressionLevel(name),
        pa.Codec(name).compressionLevel,
        pa.Codec(name, compressionLevel: 3).compressionLevel,
      ],
    );
    add('codec.$name.level3', () => fromPyArrow('codec.$name.level3'));
  }
  add('codec.snappy.level', () => pa.Codec('snappy').compressionLevel);
  add('codec.snappy.withLevel', () => pa.Codec('snappy', compressionLevel: 3));
  add(
    'codec.snappy.defaultLevel',
    () => pa.Codec.defaultCompressionLevel('snappy'),
  );
  add(
    'codec.snappy.minLevel',
    () => pa.Codec.minimumCompressionLevel('snappy'),
  );
  for (final name in ['none', 'uncompressed', 'foo']) {
    add('codec.invalid.$name', () => pa.Codec(name));
    add('codec.invalid.$name.isAvailable', () => pa.Codec.isAvailable(name));
  }
  for (final path in ['a.gz', 'a.lz4', 'a.zst', 'a.zstd', 'a', 'A.GZ']) {
    add('codec.detect.$path', () => pa.Codec.detect(path).name);
  }
  add(
    'codec.gzip.corrupt',
    () => pa.Codec('gzip').decompress(bytes('garbage'), decompressedSize: 5),
  );
  add(
    'codec.compressBuffer',
    () => pa.decompress(
      pa.compress(pa.Buffer(bytes('abc')), codec: 'zstd'),
      decompressedSize: 3,
      codec: 'zstd',
    ),
  );
  return c;
}

void main() {
  final records = (jsonDecode(
    readFixture('test/conformance/fixtures/tabular_pyarrow.json'),
  ) as List).cast<Map<String, Object?>>();
  final fixtures = {for (final r in records) r['id'] as String: r['expected']};
  final all = cases(fixtures);

  test('every fixture has a Dart case and vice versa', () {
    expect(all.keys.toSet(), fixtures.keys.toSet());
  });

  for (final record in records) {
    final id = record['id'] as String;
    test(id, () {
      final fn = all[id];
      if (fn == null) fail('no Dart case for $id');
      Object? actual;
      try {
        actual = {'ok': norm(fn())};
      } on Object catch (error) {
        actual = {'error': errorClass(error)};
      }
      expect(jsonDecode(jsonEncode(actual)), record['expected']);
    });
  }
}
