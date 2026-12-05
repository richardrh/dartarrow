// Differential test against PyArrow 26 for the array operations slice.
// Expected values come from tool/conformance/oracle_arrayops.py.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

const _fixture = 'test/conformance/fixtures/arrayops_pyarrow.json';

Future<List<Object?>> _loadFixture() async {
  final channel = spawnHybridCode('''
import 'dart:io';
import 'package:stream_channel/stream_channel.dart';
void hybridMain(StreamChannel channel) {
  channel.sink.add(File('$_fixture').readAsStringSync());
  channel.sink.close();
}
''');
  final text = await channel.stream.first;
  return (jsonDecode(text as String) as Map)['cases'] as List<Object?>;
}

// ---------------------------------------------------------------- inputs

/// Python's `math.nan` bit pattern (Dart's `double.nan` sets the sign bit).
final double nan = (ByteData(8)..setUint32(0, 0x7ff80000)).getFloat64(0);
pa.DecimalValue dec(int unscaled, int scale) =>
    pa.DecimalValue(BigInt.from(unscaled), scale);
pa.IntervalValue mdn(int m, int d, int n) =>
    pa.IntervalValue.monthDayNano(m, d, n);

pa.Array i64() => pa.array([3, null, 1, 2, 1]);
pa.Array f64() =>
    pa.array([0.0, -0.0, nan, null, nan, 1.0], type: pa.float64());
pa.Array b() => pa.array([true, null, false, true]);
pa.Array s() => pa.array(['b', null, 'a', 'b']);
pa.Array ls() => pa.array(['b', null, 'a', 'b'], type: pa.largeString());
pa.Array vs() => pa.array(['b', null, 'a', 'b'], type: pa.stringView());
List<Object?> bytes(List<String?> v) => [
  for (final x in v) x == null ? null : Uint8List.fromList(utf8.encode(x)),
];
pa.Array bin() => pa.array(bytes(['b', null, 'a', 'b']));
pa.Array fsb() => pa.array(bytes(['b', null, 'a', 'b']), type: pa.binary(1));
pa.Array decimal() => pa.array([
  dec(15, 1),
  null,
  dec(5, 1),
  dec(15, 1),
], type: pa.decimal128(2, 1));
pa.Array ts() => pa.array([2, null, 1, 2], type: pa.timestamp('s'));
pa.Array date() => pa.array([2, null, 1, 2], type: pa.date32());
pa.Array dur() => pa.array([2, null, 1, 2], type: pa.duration('ms'));
pa.Array time() => pa.array([2, null, 1, 2], type: pa.time32('ms'));
List<Object?> lists() => [
  [2],
  null,
  [1],
  [2],
];
pa.Array l() => pa.array(lists());
pa.Array ll() => pa.array(lists(), type: pa.largeList(pa.int64()));
pa.Array lv() => pa.array(lists(), type: pa.listView(pa.int64()));
pa.Array fl() => pa.array(lists(), type: pa.listType(pa.int64(), listSize: 1));
pa.Array st() => pa.Array.fromStructArrays(
  [
    pa.array([2, null, 1, 2, 1]),
    pa.array(['a', 'b', null, 'a', 'c']),
  ],
  names: ['x', 'y'],
  mask: pa.array([false, false, false, true, false]),
);
pa.Array m() => pa.array([
  [('k', 2)],
  null,
  [('k', 1)],
  [('k', 2)],
], type: pa.mapType(pa.string(), pa.int64()));
pa.Array dict() => pa.array(['b', null, 'a', 'b', 'c']).dictionaryEncode();
pa.Array ree() => pa.Array.fromRunEnds(
  pa.array([2, 5, 6], type: pa.int32()),
  pa.array([1, null, 3]),
);
pa.Array u() =>
    pa.Array.fromSparseUnion(pa.array([0, 1, 0, 0], type: pa.int8()), [
      pa.array([2, null, 1, 2]),
      pa.array(['a', 'b', 'c', 'd']),
    ]);
pa.Array du() => pa.Array.fromDenseUnion(
  pa.array([0, 1, 0], type: pa.int8()),
  pa.array([0, 0, 1], type: pa.int32()),
  [
    pa.array([1, 2]),
    pa.array(['a']),
  ],
);
pa.Array n() => pa.nulls(4);
pa.Array interval() => pa.array([
  mdn(1, 2, 3),
  null,
  mdn(0, 0, 1),
  mdn(1, 2, 3),
], type: pa.monthDayNanoInterval());
pa.Array f16() =>
    pa.array([1.0, null, 0.5, 1.0], type: pa.float64()).cast(pa.float16());
pa.ChunkedArray c() => pa.chunkedArray([
  [3, null],
  <int>[],
  [1, 2, 1],
], type: pa.int64());
pa.ChunkedArray ce() => pa.chunkedArray(const [], type: pa.int64());
pa.ChunkedArray cs() => pa.chunkedArray([
  [
    {'x': 1, 'y': 'a'},
  ],
  [
    null,
    {'x': null, 'y': 'b'},
  ],
], type: pa.struct([pa.field('x', pa.int64()), pa.field('y', pa.string())]));
pa.ChunkedArray cd() => pa.chunkedArray([
  pa.array(['b', 'a']).dictionaryEncode(),
  pa.array(['c', 'a', null]).dictionaryEncode(),
  pa.array(<String>[], type: pa.string()).dictionaryEncode(),
]);
pa.Array nl() => pa.array([
  [1, 2],
  null,
  <int>[],
  [3, null],
  [4],
]);
pa.Array v() => pa.array([1, 2, 3, 4]);
pa.Array sa() => pa.array([1, 2]);
pa.Array sb() => pa.array(['x', 'y']);

final families = <String, pa.Array Function()>{
  'int': i64,
  'float': f64,
  'bool': b,
  'string': s,
  'large_string': ls,
  'string_view': vs,
  'binary': bin,
  'fixed_binary': fsb,
  'decimal': decimal,
  'timestamp': ts,
  'date': date,
  'duration': dur,
  'time': time,
  'list': l,
  'large_list': ll,
  'list_view': lv,
  'fixed_list': fl,
  'struct': st,
  'map': m,
  'dictionary': dict,
  'union': u,
  'dense_union': du,
  'null': n,
  'interval': interval,
  'float16': f16,
};

pa.Array mask(int length) => pa.array([
  for (var i = 0; i < length; i++) [true, false, null][i % 3],
], type: pa.boolType());

Map<String, Object? Function()> cases() {
  final cases = <String, Object? Function()>{};
  void add(String id, Object? Function() fn) => cases[id] = fn;
  for (final MapEntry(key: fam, value: make) in families.entries) {
    final len = make().length;
    add('take/$fam', () => make().take([len - 1, null, 0]));
    add('take_sliced/$fam', () => make().slice(1).take([2, 0]));
    add('filter/$fam', () => make().filter(mask(len)));
    add(
      'filter_emit/$fam',
      () => make().filter(mask(len), nullSelectionBehavior: 'emit_null'),
    );
    add('sort/$fam', () => make().sort());
    add(
      'sort_desc_start/$fam',
      () => make().sort(order: 'descending', nullPlacement: 'at_start'),
    );
    add('unique/$fam', () => make().unique());
    add('value_counts/$fam', () => make().valueCounts());
    add('dictionary_encode/$fam', () => make().dictionaryEncode());
    add(
      'dictionary_encode_nulls/$fam',
      () => make().dictionaryEncode(nullEncoding: 'encode'),
    );
    add('fill_null/$fam', () => make().fillNull(make()[0]));
    add('drop_null/$fam', () => make().dropNull());
    add('drop_null_sliced/$fam', () => make().slice(1, 2).dropNull());
    add('index/$fam', () => make().index(make()[2]));
    add('is_nan/$fam', () => make().isNan());
  }

  add('take/out_of_bounds', () => i64().take([5]));
  add('take/negative', () => i64().take([-1]));
  add(
    'take/uint8_indices',
    () => i64().take(pa.array([0, 1], type: pa.uint8())),
  );
  add(
    'take/float_indices',
    () => i64().take(pa.array([0.0], type: pa.float64())),
  );
  add(
    'take/null_indices_array',
    () => i64().take(pa.array([null, 4], type: pa.int32())),
  );
  add('take/sliced_indices', () => i64().take(pa.array([9, 4, 0]).slice(1)));
  add('filter/length_mismatch', () => i64().filter([true, false]));
  add('filter/int_mask', () => i64().filter(pa.array([1, 0, 1, 0, 1])));
  add(
    'filter/bad_behavior',
    () => i64().filter(
      pa.array(List.filled(5, true)),
      nullSelectionBehavior: 'x',
    ),
  );
  add('filter/list_mask', () => i64().filter([true, null, false, true, true]));
  add(
    'filter/sliced_mask',
    () =>
        i64().filter(pa.array([false, true, null, false, true, true]).slice(1)),
  );
  add('sort/float_desc', () => f64().sort(order: 'descending'));
  add('sort/float_start', () => f64().sort(nullPlacement: 'at_start'));
  add('sort/bad_order', () => i64().sort(order: 'x'));
  add('sort/bad_placement', () => i64().sort(nullPlacement: 'x'));
  add('sort/sliced', () => i64().slice(1, 3).sort(order: 'descending'));
  add('sort/struct_desc', () => st().sort(order: 'descending'));
  add('sort/struct_by_name', () => st().sort(by: 'y'));
  add('sort/struct_by_desc', () => st().sort(order: 'descending', by: 'x'));
  add('sort/unicode', () => pa.array(['\uffff', '\u{1f600}', 'a', 'é']).sort());
  add(
    'sort/bytes',
    () => pa.array([
      Uint8List.fromList([255]),
      Uint8List.fromList([0, 1]),
      Uint8List.fromList([0]),
      Uint8List(0),
    ]).sort(),
  );
  add(
    'sort/uint64',
    () => pa.array([
      (BigInt.one << 64) - BigInt.one,
      0,
      BigInt.one << 63,
    ], type: pa.uint64()).sort(),
  );
  add('sort/bool_desc', () => b().sort(order: 'descending'));
  add('sort/empty', () => pa.array(<int>[], type: pa.int64()).sort());
  add('unique/float_signed_zero', () => f64().unique());
  add('value_counts/float', () => f64().valueCounts());
  add('value_counts/sliced', () => i64().slice(2).valueCounts());
  add('dictionary_encode/bad', () => i64().dictionaryEncode(nullEncoding: 'x'));
  add('dictionary_encode/sliced', () => s().slice(1).dictionaryEncode());
  add('fill_null/int_scalar', () => i64().fillNull(0));
  add(
    'fill_null/float_to_int',
    () => i64().fillNull(pa.scalar(5, type: pa.int32())),
  );
  add('fill_null/string_to_int', () => i64().fillNull('x'));
  add('fill_null/none', () => i64().fillNull(null));
  add(
    'fill_null/null_scalar',
    () => i64().fillNull(pa.scalar(null, type: pa.int64())),
  );
  add('fill_null/array', () => i64().fillNull(pa.array([9, 8, 7, 6, 5])));
  add('fill_null/array_length', () => i64().fillNull(pa.array([9])));
  add('fill_null/dictionary_existing', () => dict().slice(1).fillNull('a'));
  add('fill_null/dictionary_new', () => dict().slice(1).fillNull('z'));
  add('fill_null/struct_value', () => st().fillNull({'x': 9, 'y': 'z'}));
  add('fill_null/sliced', () => i64().slice(1, 2).fillNull(7));
  add('index/start', () => i64().index(1, start: 3));
  add('index/start_end', () => i64().index(1, start: 3, end: 4));
  add('index/missing', () => i64().index(7));
  add('index/null', () => i64().index(null));
  add('index/bad_value', () => i64().index('x'));
  add('index/negative_start', () => i64().index(1, start: -1));
  add('index/end_before_start', () => i64().index(1, start: 2, end: 1));
  add('index/end_beyond', () => i64().index(1, end: 10));
  add(
    'index/other_scalar_type',
    () => i64().index(pa.scalar(1, type: pa.int8())),
  );
  add('index/nan', () => f64().index(nan));
  add('index/negative_zero', () => f64().index(-0.0));
  add('index/sliced', () => i64().slice(2).index(2));

  add('chunked/take', () => c().take([4, 0, null]));
  add(
    'chunked/take_chunked',
    () => c().take(
      pa.chunkedArray([
        [4],
        [0, 1],
      ]),
    ),
  );
  add('chunked/take_oob', () => c().take([9]));
  add(
    'chunked/take_empty',
    () => ce().take(pa.array(<int>[], type: pa.int64())),
  );
  add('chunked/filter', () => c().filter([true, true, false, true, false]));
  add(
    'chunked/filter_chunked',
    () => c().filter(
      pa.chunkedArray([
        [true, true, false],
        [true, false],
      ]),
    ),
  );
  add(
    'chunked/filter_emit',
    () => c().filter(
      pa.array([true, null, false, null, false]),
      nullSelectionBehavior: 'emit_null',
    ),
  );
  add(
    'chunked/filter_drop_chunk',
    () => c().filter([false, false, true, true, true]),
  );
  add('chunked/filter_all', () => c().filter(List.filled(5, false)));
  add('chunked/filter_length', () => c().filter([true]));
  add('chunked/sort', () => c().sort());
  add(
    'chunked/sort_desc',
    () => c().sort(order: 'descending', nullPlacement: 'at_start'),
  );
  add('chunked/sort_empty', () => ce().sort());
  add('chunked/unique', () => c().unique());
  add('chunked/unique_empty', () => ce().unique());
  add('chunked/value_counts', () => c().valueCounts());
  add('chunked/dictionary_encode', () => c().dictionaryEncode());
  add(
    'chunked/dictionary_encode_nulls',
    () => c().dictionaryEncode(nullEncoding: 'encode'),
  );
  add('chunked/dictionary_encode_empty', () => ce().dictionaryEncode());
  add('chunked/fill_null', () => c().fillNull(0));
  add('chunked/fill_null_array', () => c().fillNull(pa.array([0, 0, 0, 0, 0])));
  add(
    'chunked/fill_null_chunked',
    () => c().fillNull(
      pa.chunkedArray([
        [0, 0, 0],
        [0, 0],
      ]),
    ),
  );
  add(
    'chunked/fill_null_no_nulls',
    () => pa
        .chunkedArray([
          [1],
          [2],
        ])
        .fillNull(0),
  );
  add('chunked/fill_null_empty', () => ce().fillNull(0));
  add('chunked/drop_null', () => c().dropNull());
  add(
    'chunked/drop_null_all',
    () => pa.chunkedArray([
      [null],
      <int?>[],
      [null],
    ], type: pa.int64()).dropNull(),
  );
  add('chunked/index', () => c().index(1));
  add('chunked/index_start', () => c().index(1, start: 3));
  add(
    'chunked/is_nan',
    () => pa.chunkedArray([
      [1.0],
      [nan, null],
    ], type: pa.float64()).isNan(),
  );
  add('chunked/flatten_struct', () => cs().flatten());
  add(
    'chunked/flatten_list',
    () => pa.chunkedArray([
      [
        [1],
      ],
      [null],
    ], type: pa.listType(pa.int64())).flatten(),
  );
  add('chunked/unify', () => cd().unifyDictionaries());
  add('chunked/unify_plain', () => c().unifyDictionaries());

  add('list/offsets', () => nl().slice(1, 3).offsets);
  add('list/values', () => nl().slice(1, 3).values);
  add('list/flatten', () => nl().slice(1, 3).flatten());
  add('list/flatten_full', () => nl().flatten());
  add('list/value_lengths', () => nl().slice(1, 3).valueLengths());
  add('list/value_parent_indices', () => nl().slice(1, 3).valueParentIndices());
  add('large_list/offsets', () => ll().offsets);
  add('large_list/value_lengths', () => ll().valueLengths());
  add('large_list/flatten', () => ll().slice(2).flatten());
  add('list_view/offsets', () => lv().slice(1).offsets);
  add('list_view/sizes', () => lv().slice(1).sizes);
  add('list_view/values', () => lv().slice(1).values);
  add('list_view/flatten', () => lv().slice(1).flatten());
  add('list_view/value_lengths', () => lv().slice(1).valueLengths());
  add(
    'list_view/value_parent_indices',
    () => lv().slice(1).valueParentIndices(),
  );
  add('fixed_list/values', () => fl().slice(1).values);
  add('fixed_list/flatten', () => fl().slice(1).flatten());
  add('fixed_list/value_lengths', () => fl().slice(1).valueLengths());
  add(
    'fixed_list/value_parent_indices',
    () => fl().slice(1).valueParentIndices(),
  );
  add('map/keys', () => m().slice(1).keys);
  add('map/items', () => m().slice(1).items);
  add('map/offsets', () => m().slice(1).offsets);
  add('map/values', () => m().slice(1).values);
  add('struct/field_index', () => st().slice(1).field(0));
  add('struct/field_name', () => st().slice(1).field('y'));
  add('struct/field_negative', () => st().slice(1).field(-1));
  add('struct/field_missing', () => st().field('z'));
  add('struct/field_out_of_range', () => st().field(9));
  add(
    'struct/field_duplicate',
    () => pa.Array.fromStructArrays(
      [
        pa.array([1]),
        pa.array([2]),
      ],
      names: ['a', 'a'],
    ).field('a'),
  );
  add('struct/flatten', () => st().slice(1).flattenFields());
  add('dictionary/indices', () => dict().slice(1).indices);
  add('dictionary/dictionary', () => dict().slice(1).dictionary);
  add('dictionary/decode', () => dict().slice(1).dictionaryDecode());
  add('ree/run_ends', () => ree().slice(1, 4).runEnds);
  add('ree/values', () => ree().slice(1, 4).values);
  add('ree/physical_offset', () => ree().slice(1, 4).findPhysicalOffset());
  add('ree/physical_length', () => ree().slice(1, 4).findPhysicalLength());
  add('ree/physical_offset_late', () => ree().slice(3).findPhysicalOffset());
  add('ree/physical_length_empty', () => ree().slice(6).findPhysicalLength());
  add('union/type_codes', () => du().typeCodes);
  add('union/offsets', () => du().offsets);
  add('union/field_dense', () => du().slice(1).field(0));
  add('union/field_sparse', () => u().slice(1).field(1));
  add('union/field_missing', () => du().field(9));
  add('union/sparse_offsets', () => u().offsets);
  add(
    'binary/total_values_length',
    () => pa.array(bytes(['ab', null, 'c'])).slice(1).totalValuesLength,
  );
  add(
    'large_binary/total_values_length',
    () => pa.array(bytes(['ab']), type: pa.largeBinary()).totalValuesLength,
  );
  add('bool/true_count', () => b().trueCount);
  add('bool/false_count', () => b().falseCount);
  add('bool/true_count_sliced', () => b().slice(1).trueCount);

  add('from_list/basic', () => pa.Array.fromListOffsets([0, 2, 4], v()));
  add(
    'from_list/null_offsets',
    () => pa.Array.fromListOffsets([0, null, 2, 4], v()),
  );
  add(
    'from_list/null_first',
    () => pa.Array.fromListOffsets([null, 2, 4], v()),
  );
  add('from_list/null_last', () => pa.Array.fromListOffsets([0, 2, null], v()));
  add(
    'from_list/mask',
    () =>
        pa.Array.fromListOffsets([0, 2, 4], v(), mask: pa.array([false, true])),
  );
  add(
    'from_list/mask_and_nulls',
    () => pa.Array.fromListOffsets(
      [0, null, 4],
      v(),
      mask: pa.array([false, true]),
    ),
  );
  add(
    'from_list/mask_with_null',
    () =>
        pa.Array.fromListOffsets([0, 2, 4], v(), mask: pa.array([false, null])),
  );
  add(
    'from_list/empty_offsets',
    () => pa.Array.fromListOffsets(pa.array(<int>[], type: pa.int32()), v()),
  );
  add('from_list/single_offset', () => pa.Array.fromListOffsets([0], v()));
  add('from_list/out_of_bounds', () => pa.Array.fromListOffsets([0, 5], v()));
  add('from_list/decreasing', () => pa.Array.fromListOffsets([2, 0], v()));
  add('from_list/negative', () => pa.Array.fromListOffsets([-1, 0], v()));
  add(
    'from_list/int8_offsets',
    () => pa.Array.fromListOffsets(pa.array([0, 2], type: pa.int8()), v()),
  );
  add(
    'from_list/type',
    () => pa.Array.fromListOffsets(
      [0, 2],
      v(),
      type: pa.listType(pa.field('x', pa.int64(), nullable: false)),
    ),
  );
  add(
    'from_list/type_mismatch',
    () => pa.Array.fromListOffsets([0, 2], v(), type: pa.listType(pa.int32())),
  );
  add(
    'from_list/type_large',
    () => pa.Array.fromListOffsets([0, 2], v(), type: pa.largeList(pa.int64())),
  );
  add(
    'from_list/sliced_offsets',
    () => pa.Array.fromListOffsets(pa.array([9, 0, 1, 3]).slice(1), v()),
  );
  add(
    'from_list/sliced_values',
    () => pa.Array.fromListOffsets([0, 1, 3], v().slice(1)),
  );
  add('from_list/list_values', () => pa.Array.fromListOffsets([0, 1], [7]));
  add(
    'from_large_list/null_offsets',
    () => pa.Array.fromLargeListOffsets([0, null, 4], v()),
  );
  add(
    'from_list_view/basic',
    () => pa.Array.fromListViewOffsets([0, 1, 0], [2, 0, 4], v()),
  );
  add(
    'from_list_view/null_offset',
    () => pa.Array.fromListViewOffsets([0, null, 0], [2, 0, 4], v()),
  );
  add(
    'from_list_view/null_size',
    () => pa.Array.fromListViewOffsets([0, 1, 0], [2, null, 4], v()),
  );
  add(
    'from_list_view/lengths',
    () => pa.Array.fromListViewOffsets([0, 1], [2, 0, 4], v()),
  );
  add(
    'from_list_view/mask',
    () => pa.Array.fromListViewOffsets(
      [0, 1, 0],
      [2, 0, 4],
      v(),
      mask: pa.array([false, true, false]),
    ),
  );
  add(
    'from_large_list_view/basic',
    () => pa.Array.fromLargeListViewOffsets([0], [2], v()),
  );
  add(
    'from_map/basic',
    () =>
        pa.Array.fromMapOffsets([0, 1, null, 3], ['a', 'b', 'c'], [1, null, 3]),
  );
  add(
    'from_map/null_key',
    () => pa.Array.fromMapOffsets([0, 1, 3], ['a', null, 'c'], [1, 2, 3]),
  );
  add(
    'from_map/lengths',
    () => pa.Array.fromMapOffsets([0, 1, 3], ['a', 'b', 'c'], [1, 2]),
  );
  add(
    'from_map/mask',
    () => pa.Array.fromMapOffsets([0, 1, 3], ['a', 'b', 'c'], [
      1,
      2,
      3,
    ], mask: pa.array([true, false])),
  );
  add(
    'from_map/type',
    () => pa.Array.fromMapOffsets([0, 1, 3], ['a', 'b', 'c'], [
      1,
      2,
      3,
    ], type: pa.mapType(pa.string(), pa.int64(), keysSorted: true)),
  );
  add(
    'from_fixed_list/size',
    () => pa.Array.fromFixedSizeList(v(), listSize: 2),
  );
  add(
    'from_fixed_list/mask',
    () => pa.Array.fromFixedSizeList(
      v(),
      listSize: 2,
      mask: pa.array([true, false]),
    ),
  );
  add(
    'from_fixed_list/both',
    () => pa.Array.fromFixedSizeList(
      v(),
      listSize: 2,
      type: pa.listType(pa.int64(), listSize: 2),
    ),
  );
  add('from_fixed_list/neither', () => pa.Array.fromFixedSizeList(v()));
  add(
    'from_fixed_list/not_multiple',
    () => pa.Array.fromFixedSizeList(v(), listSize: 3),
  );
  add(
    'from_fixed_list/zero',
    () => pa.Array.fromFixedSizeList(v(), listSize: 0),
  );
  add(
    'from_fixed_list/type',
    () => pa.Array.fromFixedSizeList(
      v(),
      type: pa.listType(pa.field('x', pa.int64()), listSize: 2),
    ),
  );
  add(
    'from_fixed_list/type_mismatch',
    () => pa.Array.fromFixedSizeList(
      v(),
      type: pa.listType(pa.int32(), listSize: 2),
    ),
  );
  add(
    'from_fixed_list/type_not_fixed',
    () => pa.Array.fromFixedSizeList(v(), type: pa.listType(pa.int64())),
  );
  add(
    'from_struct/names',
    () => pa.Array.fromStructArrays([sa(), sb()], names: ['a', 'b']),
  );
  add(
    'from_struct/fields',
    () => pa.Array.fromStructArrays(
      [sa(), sb()],
      fields: [
        pa.field('a', pa.int64(), nullable: false),
        pa.field('b', pa.string()),
      ],
    ),
  );
  add(
    'from_struct/fields_mismatch',
    () => pa.Array.fromStructArrays(
      [sa(), sb()],
      fields: [pa.field('a', pa.int32()), pa.field('b', pa.string())],
    ),
  );
  add(
    'from_struct/type',
    () => pa.Array.fromStructArrays(
      [sa(), sb()],
      type: pa.struct([pa.field('a', pa.int64()), pa.field('b', pa.string())]),
    ),
  );
  add(
    'from_struct/both',
    () => pa.Array.fromStructArrays(
      [sa(), sb()],
      names: ['a', 'b'],
      fields: [pa.field('a', pa.int64()), pa.field('b', pa.string())],
    ),
  );
  add('from_struct/neither', () => pa.Array.fromStructArrays([sa(), sb()]));
  add(
    'from_struct/name_count',
    () => pa.Array.fromStructArrays([sa(), sb()], names: ['a']),
  );
  add(
    'from_struct/lengths',
    () => pa.Array.fromStructArrays(
      [
        sa(),
        pa.array([1]),
      ],
      names: ['a', 'b'],
    ),
  );
  add(
    'from_struct/mask',
    () => pa.Array.fromStructArrays(
      [sa(), sb()],
      names: ['a', 'b'],
      mask: pa.array([true, false]),
    ),
  );
  add(
    'from_struct/mask_null',
    () => pa.Array.fromStructArrays(
      [sa(), sb()],
      names: ['a', 'b'],
      mask: pa.array([true, null]),
    ),
  );
  add('from_struct/empty', () => pa.Array.fromStructArrays([], names: []));
  add(
    'from_struct/empty_mask',
    () =>
        pa.Array.fromStructArrays([], names: [], mask: pa.array([true, false])),
  );
  add(
    'from_struct/sliced',
    () => pa.Array.fromStructArrays(
      [sa().slice(1), sb().slice(0, 1)],
      names: ['a', 'b'],
    ),
  );
  add(
    'from_struct/lists',
    () => pa.Array.fromStructArrays(
      [
        [1, 2],
        ['x', 'y'],
      ],
      names: ['a', 'b'],
    ),
  );
  add(
    'from_dictionary/arrays',
    () => pa.Array.fromDictionary(
      pa.array([0, 1, null], type: pa.int8()),
      pa.array(['a', 'b']),
    ),
  );
  add(
    'from_dictionary/lists',
    () => pa.Array.fromDictionary([0, 1, 0], ['a', 'b']),
  );
  add(
    'from_dictionary/mask',
    () => pa.Array.fromDictionary(
      [0, 1, 0],
      ['a', 'b'],
      mask: [false, true, false],
    ),
  );
  add(
    'from_dictionary/mask_array_indices',
    () => pa.Array.fromDictionary(
      pa.array([0, 1]),
      ['a', 'b'],
      mask: [false, true],
    ),
  );
  add(
    'from_dictionary/out_of_bounds',
    () => pa.Array.fromDictionary([0, 5], ['a', 'b']),
  );
  add(
    'from_dictionary/negative',
    () => pa.Array.fromDictionary([0, -1], ['a', 'b']),
  );
  add(
    'from_dictionary/float_indices',
    () => pa.Array.fromDictionary(pa.array([0.0], type: pa.float64()), [
      'a',
      'b',
    ]),
  );
  add(
    'from_dictionary/ordered',
    () => pa.Array.fromDictionary([0], ['a', 'b'], ordered: true),
  );
  add(
    'from_dictionary/null_value',
    () => pa.Array.fromDictionary([0, 1], ['a', null]),
  );
  add('from_ree/lists', () => pa.Array.fromRunEnds([2, 3], ['a', 'b']));
  add(
    'from_ree/type',
    () => pa.Array.fromRunEnds(
      [2, 3],
      ['a', 'b'],
      type: pa.runEndEncoded(pa.int16(), pa.string()),
    ),
  );
  add(
    'from_ree/type_values',
    () => pa.Array.fromRunEnds(
      [2, 3],
      ['a', 'b'],
      type: pa.runEndEncoded(pa.int16(), pa.int64()),
    ),
  );
  add('from_ree/decreasing', () => pa.Array.fromRunEnds([3, 2], ['a', 'b']));
  add('from_ree/extra_values', () => pa.Array.fromRunEnds([3], ['a', 'b']));
  add(
    'from_ree/uint8',
    () => pa.Array.fromRunEnds(pa.array([3], type: pa.uint8()), ['a']),
  );
  add('from_ree/zero', () => pa.Array.fromRunEnds([0], ['a']));

  final views = <String, pa.DataType>{
    'uint64': pa.uint64(),
    'float64': pa.float64(),
    'timestamp': pa.timestamp('s'),
    'duration': pa.duration('ms'),
    'date64': pa.date64(),
    'time64': pa.time64('us'),
    'int32': pa.int32(),
    'null': pa.nullType(),
    'string': pa.string(),
    'dictionary': pa.dictionary(pa.int64(), pa.int64()),
    'decimal': pa.decimal128(5, 2),
    'fixed_binary': pa.binary(8),
  };
  for (final MapEntry(key: name, value: type) in views.entries) {
    add('view/int64_as_$name', () => pa.array([1, null, -1]).view(type));
  }
  add('view/sliced', () => pa.array([1, null, -1]).slice(1).view(pa.uint64()));
  add('view/string_binary', () => pa.array(['a', null]).view(pa.binary()));
  add('view/string_large', () => pa.array(['a']).view(pa.largeString()));
  add('view/string_view', () => pa.array(['a']).view(pa.stringView()));
  add(
    'view/list_child',
    () => pa
        .array([
          [1, null],
        ])
        .view(pa.listType(pa.uint64())),
  );
  add(
    'view/struct',
    () => pa
        .array([
          {'a': 1},
        ])
        .view(pa.struct([pa.field('b', pa.uint64())])),
  );
  add('view/null_as_int', () => pa.nulls(2).view(pa.int64()));
  add('view/bool_as_uint8', () => pa.array([true]).view(pa.uint8()));
  add(
    'view/int8_as_uint8',
    () => pa.array([1, -1], type: pa.int8()).view(pa.uint8()),
  );
  add(
    'view/dictionary_indices',
    () => pa.array(['a']).dictionaryEncode().view(pa.int32()),
  );
  add(
    'view/dictionary',
    () => pa
        .array(['a'])
        .dictionaryEncode()
        .view(pa.dictionary(pa.uint32(), pa.binary())),
  );
  add(
    'view/interval_decimal',
    () => interval().slice(0, 1).view(pa.decimal128(38, 0)),
  );
  add(
    'view/timezone',
    () => pa
        .array([1], type: pa.timestamp('s'))
        .view(pa.timestamp('s', tz: 'UTC')),
  );
  add(
    'view/map_as_list',
    () => m().view(
      pa.listType(
        pa.struct([
          pa.field('key', pa.string(), nullable: false),
          pa.field('value', pa.int64()),
        ]),
      ),
    ),
  );

  final diffs = <String, (pa.Array Function(), pa.Array Function())>{
    'equal': (() => pa.array([1, null]), () => pa.array([1, null])),
    'types': (
      () => pa.array([1]),
      () => pa.array([
        [1],
      ], type: pa.listType(pa.int32())),
    ),
    'float': (
      () => pa.array([
        1.5,
        1e20,
        1 / 3,
        nan,
        double.infinity,
        -0.0,
        123456789.0,
        1e-5,
        -2.5e-7,
      ], type: pa.float64()),
      () => pa.array([2.0], type: pa.float64()),
    ),
    'nan': (() => pa.array([nan]), () => pa.array([nan])),
    'string': (
      () => pa.array(['a"b\n\\\t\r', 'é', null]),
      () => pa.array(['x']),
    ),
    'binary': (
      () => pa.array([
        Uint8List.fromList([1, 0xab]),
      ]),
      () => pa.array(bytes(['x'])),
    ),
    'timestamp': (
      () => pa.array([1, 1500], type: pa.timestamp('ms', tz: 'UTC')),
      () => pa.array([2], type: pa.timestamp('ms', tz: 'UTC')),
    ),
    'timestamp_ns': (
      () => pa.array([-1], type: pa.timestamp('ns')),
      () => pa.array([2], type: pa.timestamp('ns')),
    ),
    'timestamp_s': (
      () => pa.array([86401], type: pa.timestamp('s')),
      () => pa.array([-86401], type: pa.timestamp('s')),
    ),
    'date32': (
      () => pa.array([1, -1], type: pa.date32()),
      () => pa.array([2], type: pa.date32()),
    ),
    'date64': (
      () => pa.array([86400000], type: pa.date64()),
      () => pa.array([-1], type: pa.date64()),
    ),
    'time32': (
      () => pa.array([1], type: pa.time32('ms')),
      () => pa.array([2], type: pa.time32('ms')),
    ),
    'time64': (
      () => pa.array([3600000001], type: pa.time64('us')),
      () => pa.array([2], type: pa.time64('us')),
    ),
    'duration': (
      () => pa.array([1], type: pa.duration('s')),
      () => pa.array([2], type: pa.duration('s')),
    ),
    'decimal': (
      () => pa.array([dec(150, 2), dec(-5, 2)], type: pa.decimal128(3, 2)),
      () => pa.array([dec(225, 2), dec(-5, 2)], type: pa.decimal128(3, 2)),
    ),
    'list': (
      () => pa.array([
        [1, null],
        <int>[],
      ]),
      () => pa.array([
        [1],
      ]),
    ),
    'struct': (
      () => pa.array([
        {'a': 1, 'b': null},
        {'a': null, 'b': 2},
      ]),
      () => pa.array([
        {'a': 1, 'b': 3},
      ]),
    ),
    'union': (
      () => pa.Array.fromSparseUnion(pa.array([0, 1], type: pa.int8()), [
        pa.array([1, 2]),
        pa.array(['a', null]),
      ]),
      () => pa.Array.fromSparseUnion(pa.array([0], type: pa.int8()), [
        pa.array([5]),
        pa.array(['z']),
      ]),
    ),
    'dictionary': (
      () => pa.array(['a']).dictionaryEncode(),
      () => pa.array(['b']).dictionaryEncode(),
    ),
    'dictionary_indices': (
      () => pa.array(['a', 'b']).dictionaryEncode(),
      () => pa.Array.fromDictionary(
        pa.array([1, 0], type: pa.int32()),
        pa.array(['a', 'b']),
      ),
    ),
    'list_view': (
      () => pa.array([
        [1],
      ], type: pa.listView(pa.int64())),
      () => pa.array([
        [2],
      ], type: pa.listView(pa.int64())),
    ),
    'null': (() => pa.nulls(2), () => pa.nulls(3)),
    'null_equal': (() => pa.nulls(2), () => pa.nulls(2)),
    'interval': (
      () => pa.array([mdn(1, 2, 3)], type: pa.monthDayNanoInterval()),
      () => pa.array([mdn(1, 2, 4)], type: pa.monthDayNanoInterval()),
    ),
    'bool': (() => pa.array([true, false]), () => pa.array([false])),
    'int8': (
      () => pa.array([1, -2], type: pa.int8()),
      () => pa.array([3], type: pa.int8()),
    ),
    'uint64': (
      () => pa.array([(BigInt.one << 64) - BigInt.one], type: pa.uint64()),
      () => pa.array([3], type: pa.uint64()),
    ),
    'float16': (
      () => pa.array([1.5]).cast(pa.float16()),
      () => pa.array([2.5]).cast(pa.float16()),
    ),
    'float32': (
      () => pa.array([0.1], type: pa.float32()),
      () => pa.array([2.5], type: pa.float32()),
    ),
    'fixed_binary': (
      () => pa.array(bytes(['ab']), type: pa.binary(2)),
      () => pa.array(bytes(['cd']), type: pa.binary(2)),
    ),
    'map': (() => m().slice(0, 1), () => m().slice(1, 2)),
    'run_end': (
      () => pa.Array.fromRunEnds([2], [1]),
      () => pa.Array.fromRunEnds([1], [1]),
    ),
    'insert': (() => pa.array([1, 2, 3]), () => pa.array([0, 1, 2, 3, 4])),
    'mixed': (() => pa.array([1, 2, 3, 4, 5]), () => pa.array([1, 9, 3, 5, 6])),
    'delete_all': (
      () => pa.array([1, 2]),
      () => pa.array(<int>[], type: pa.int64()),
    ),
    'sliced': (() => pa.array([0, 1, 2, 3]).slice(1), () => pa.array([1, 3])),
    'fixed_list': (
      () => pa.array([
        [1, 2],
      ], type: pa.listType(pa.int64(), listSize: 2)),
      () => pa.array([
        [1, 3],
      ], type: pa.listType(pa.int64(), listSize: 2)),
    ),
    'string_view': (
      () => pa.array(['a'], type: pa.stringView()),
      () => pa.array(['b'], type: pa.stringView()),
    ),
    'list_of_duration': (
      () => pa.array([
        [1],
      ], type: pa.listType(pa.duration('s'))),
      () => pa.array([
        [2],
      ], type: pa.listType(pa.duration('s'))),
    ),
    'large_list_nested': (
      () => pa.array([
        [
          [1],
        ],
        [
          [2, 3],
        ],
      ], type: pa.largeList(pa.listType(pa.int64()))),
      () => pa.array([
        [
          [1],
        ],
      ], type: pa.largeList(pa.listType(pa.int64()))),
    ),
  };
  for (final MapEntry(key: name, value: (left, right)) in diffs.entries) {
    add('diff/$name', () => left().diff(right()));
  }

  add('nulls/default', () => pa.nulls(3));
  add('nulls/int32', () => pa.nulls(2, type: pa.int32()));
  add(
    'nulls/dictionary',
    () => pa.nulls(2, type: pa.dictionary(pa.int8(), pa.string())),
  );
  add(
    'nulls/sparse_union',
    () => pa.nulls(2, type: pa.sparseUnion([pa.field('a', pa.int32())])),
  );
  add(
    'nulls/dense_union',
    () => pa.nulls(2, type: pa.denseUnion([pa.field('a', pa.int32())])),
  );
  add(
    'nulls/struct',
    () => pa.nulls(2, type: pa.struct([pa.field('a', pa.int32())])),
  );
  add('nulls/list', () => pa.nulls(2, type: pa.listType(pa.int32())));
  add('nulls/zero', () => pa.nulls(0, type: pa.string()));
  add('repeat/int', () => pa.repeat(1, 3));
  add('repeat/none', () => pa.repeat(null, 2));
  add('repeat/scalar', () => pa.repeat(pa.scalar(1, type: pa.int8()), 2));
  add('repeat/list', () => pa.repeat([1, 2], 2));
  add('repeat/struct', () => pa.repeat({'a': 1}, 2));
  add('repeat/negative', () => pa.repeat(1, -1));
  add('repeat/zero', () => pa.repeat('x', 0));
  add(
    'repeat/dictionary',
    () => pa.repeat(pa.array(['a']).dictionaryEncode()[0], 2),
  );
  add(
    'repeat/null_scalar',
    () => pa.repeat(pa.scalar(null, type: pa.string()), 2),
  );
  add('repeat/string', () => pa.repeat('ab', 2));
  // PyArrow 26 turns string_view nulls into "" in hashing kernels; Dart
  // keeps them null, so these cases are not compared.
  for (final op in ['unique', 'value_counts', 'dictionary_encode_nulls']) {
    cases.remove('$op/string_view');
  }
  return cases;
}

// ------------------------------------------------------------ normalize

String errorClass(Object error) {
  if (error is pa.ArrowTypeError) return 'ArrowTypeError';
  if (error is pa.ArrowInvalid) return 'ArrowInvalid';
  if (error is RangeError) return 'RangeError';
  if (error is pa.ArrowNotImplementedError) return 'ArrowNotImplementedError';
  if (error is ArgumentError) return 'ArgumentError';
  throw error;
}

Map<String, Object?> describe(pa.DataType type) {
  Object? canonical(Object? raw) {
    if (raw is List) return raw.map(canonical).toList();
    if (raw is! Map) return raw;
    final result = <String, Object?>{
      for (final e in raw.entries)
        (e.key == 'dtype' ? 'type' : e.key as String): canonical(e.value),
    };
    if (result['kind'] == 'string') result['kind'] = 'utf8';
    if (result['kind'] == 'largeString') result['kind'] = 'largeUtf8';
    if (result['kind'] == 'datetime') result['kind'] = 'timestamp';
    if (result['kind'] == 'stringView') result['kind'] = 'utf8View';
    if (result['kind'] == 'map') result['item'] = result.remove('value');
    if (result['kind'] == 'interval' && result['unit'] == 'monthDayNano') {
      return {'kind': 'monthDayNanoInterval'};
    }
    if (result['kind'] == 'union') {
      return {
        'kind': '${result['mode']}Union',
        'fields': result['fields'],
        'typeCodes': result['typeIds'],
      };
    }
    if (result['kind'] == 'runEndEncoded') {
      return {
        'kind': 'runEndEncoded',
        'runEndType': (result['runEnds'] as Map)['type'],
        'valueType': (result['values'] as Map)['type'],
      };
    }
    if (result.containsKey('name') && result.containsKey('nullable')) {
      result.putIfAbsent('metadata', () => <String, Object?>{});
    }
    return result;
  }

  return (canonical(type.toJson()) as Map).cast<String, Object?>();
}

Object? normalized(Object? value) {
  if (value == null || value is bool || value is String) return value;
  if (value is int || value is BigInt) return {'integer': '$value'};
  if (value is double) return normalizedFloat(value);
  if (value is Uint8List) return {'bytes': value.toList()};
  if (value is pa.DecimalValue) {
    return {
      'decimal': {'unscaled': '${value.unscaled}', 'scale': value.scale},
    };
  }
  if (value is pa.IntervalValue) {
    return {
      'interval': [value.months, value.days, '${value.nanoseconds}'],
    };
  }
  if (value is (Object?, Object?)) {
    return [normalized(value.$1), normalized(value.$2)];
  }
  if (value is List) return value.map(normalized).toList();
  if (value is Map) {
    return {for (final e in value.entries) e.key: normalized(e.value)};
  }
  throw StateError('Unnormalized native value ${value.runtimeType}');
}

/// Float bits; typed because dart2js reports integral doubles as `int`.
Map<String, Object?> normalizedFloat(double value) {
  if (value.isNaN) return {'float64': 'nan'};
  final data = ByteData(8)..setFloat64(0, value, Endian.big);
  return {
    'float64': [
      for (var i = 0; i < 8; i++)
        data.getUint8(i).toRadixString(16).padLeft(2, '0'),
    ].join(),
  };
}

BigInt perSecond(pa.TimeUnit unit) => BigInt.from(switch (unit) {
  pa.TimeUnit.second => 1,
  pa.TimeUnit.millisecond => 1000,
  pa.TimeUnit.microsecond => 1000000,
  pa.TimeUnit.nanosecond => 1000000000,
});

/// Temporal counters in the type's unit; other values are normalized.
Object? logical(Object? value, pa.DataType type) {
  if (value == null) return null;
  BigInt? counter;
  final temporal =
      type is pa.TimestampType ||
      type is pa.DateType ||
      type is pa.DurationType ||
      type is pa.TimeType;
  if (!temporal) {
  } else if (value is pa.TemporalValue) {
    counter = value.counter;
  } else if (type is pa.TimestampType && value is DateTime) {
    counter =
        BigInt.from(value.microsecondsSinceEpoch) *
        perSecond(type.unit) ~/
        BigInt.from(1000000);
  } else if (type is pa.DateType && value is DateTime) {
    final ms = value.millisecondsSinceEpoch;
    counter = BigInt.from(
      type.unit == pa.DateUnit.day ? (ms / 86400000).floor() : ms,
    );
  } else if (type is pa.DurationType && value is Duration) {
    counter =
        BigInt.from(value.inMicroseconds) *
        perSecond(type.unit) ~/
        BigInt.from(1000000);
  }
  if (counter != null) {
    return {
      'temporal': {'counter': '$counter', 'type': describe(type)},
    };
  }
  if (type is pa.DecimalType) return normalized(value);
  if (type is pa.FloatingType && value is num) {
    return normalizedFloat(value.toDouble());
  }
  return pyValue(value, type);
}

String pad(int v, [int width = 2]) => v.toString().padLeft(width, '0');

String pyDecimal(pa.DecimalValue d) {
  final digits = d.unscaled.abs().toString();
  final adjusted = -d.scale + digits.length - 1;
  String body;
  if (d.scale >= 0 && adjusted >= -6) {
    if (d.scale == 0) {
      body = digits;
    } else if (digits.length > d.scale) {
      final point = digits.length - d.scale;
      body = '${digits.substring(0, point)}.${digits.substring(point)}';
    } else {
      body = '0.${digits.padLeft(d.scale, '0')}';
    }
  } else {
    body = digits.length > 1 ? '${digits[0]}.${digits.substring(1)}' : digits;
    body += 'E${adjusted < 0 ? '-' : '+'}${adjusted.abs()}';
  }
  return d.unscaled.isNegative ? '-$body' : body;
}

String pyClock(int h, int m, int s, int micros) =>
    '${pad(h)}:${pad(m)}:${pad(s)}${micros == 0 ? '' : '.${pad(micros, 6)}'}';

/// Python `str()` of the `as_py()` value PyArrow nests inside containers.
Object? pyValue(Object? value, pa.DataType type) {
  if (value == null) return null;
  switch (type) {
    case pa.DictionaryType(:final valueType):
      return pyValue(value, valueType);
    case pa.ExtensionType(:final storageType):
      return pyValue(value, storageType);
    case pa.StructType(:final fields):
      final map = value as Map;
      return {for (final f in fields) f.name: pyValue(map[f.name], f.type)};
    case pa.ListType(:final valueField) ||
        pa.FixedSizeListType(:final valueField):
      return [for (final v in value as List) pyValue(v, valueField.type)];
    case pa.MapType(:final keyField, :final valueField):
      return [
        for (final (k, v) in (value as List).cast<(Object?, Object?)>())
          [pyValue(k, keyField.type), pyValue(v, valueField.type)],
      ];
    case pa.FloatingType():
      return normalizedFloat((value as num).toDouble());
    case pa.DecimalType():
      return {'decimal': pyDecimal(value as pa.DecimalValue)};
    case pa.TimestampType(:final timeZone):
      final t = (value as DateTime).toUtc();
      final text =
          '${pad(t.year, 4)}-${pad(t.month)}-${pad(t.day)} '
          '${pyClock(t.hour, t.minute, t.second, t.millisecond * 1000 + t.microsecond)}';
      return {'temporal': timeZone == null ? text : '$text+00:00'};
    case pa.DateType():
      final t = (value as DateTime).toUtc();
      return {'temporal': '${pad(t.year, 4)}-${pad(t.month)}-${pad(t.day)}'};
    case pa.TimeType(:final unit):
      final micros =
          ((value as pa.TemporalValue).counter *
                  BigInt.from(1000000) ~/
                  perSecond(unit))
              .toInt();
      final s = micros ~/ 1000000;
      return {
        'temporal': pyClock(
          s ~/ 3600,
          s % 3600 ~/ 60,
          s % 60,
          micros % 1000000,
        ),
      };
    case pa.DurationType():
      final micros = (value as Duration).inMicroseconds;
      final days = (micros / 86400000000).floor();
      final rest = micros - days * 86400000000;
      final s = rest ~/ 1000000;
      final clock =
          '${s ~/ 3600}:${pad(s % 3600 ~/ 60)}:${pad(s % 60)}'
          '${rest % 1000000 == 0 ? '' : '.${pad(rest % 1000000, 6)}'}';
      return {
        'temporal': days == 0
            ? clock
            : '$days day${days.abs() == 1 ? '' : 's'}, $clock',
      };
    default:
      return normalized(value);
  }
}

Object? output(Object? value) {
  if (value is pa.Scalar) {
    return {
      'kind': 'Scalar',
      'type': describe(value.type),
      'isValid': value.isValid,
      'value': logical(value.asDart(), value.type),
      if (value.type is pa.FloatingType && value.isValid)
        'rawBits': value.rawBits!
            .toRadixString(16)
            .padLeft((value.type as pa.FloatingType).bitWidth ~/ 4, '0'),
      if (value is pa.DictionaryScalar) ...{
        'index': output(value.index),
        'dictionaryValue': output(value.value),
      },
    };
  }
  if (value is pa.Array || value is pa.ChunkedArray) {
    final dynamic a = value;
    final pa.DataType type = a.type as pa.DataType;
    final values = a.toDartList() as List;
    return {
      'kind': value is pa.Array ? 'Array' : 'ChunkedArray',
      'type': describe(type),
      'length': a.length,
      'nullCount': a.nullCount,
      'values': [for (final v in values) logical(v, type)],
      'scalars': [for (var i = 0; i < (a.length as int); i++) output(a[i])],
      if (value is pa.ChunkedArray) 'chunks': value.chunks.map(output).toList(),
    };
  }
  if (value is List) return value.map(output).toList();
  return normalized(value);
}

bool equivalent(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && equivalent(a[k], b[k]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!equivalent(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

void main() {
  final all = cases();
  late final List<Object?> fixture;
  setUpAll(() async => fixture = await _loadFixture());

  test('every PyArrow case has a Dart counterpart and vice versa', () {
    final ids = {for (final c in fixture) (c as Map)['id'] as String};
    expect(ids.difference(all.keys.toSet()), isEmpty);
    expect(all.keys.toSet().difference(ids), isEmpty);
  });

  test('PyArrow 26 arrayops oracle', () {
    final failures = <String>[];
    for (final raw in fixture) {
      final c = raw as Map;
      final id = c['id'] as String;
      final expected = c['expected'] as Map;
      Object actual;
      String? cause;
      try {
        actual = {'ok': output(all[id]!())};
      } on Object catch (error) {
        try {
          actual = {'error': errorClass(error)};
          cause = '$error';
        } on Object catch (unexpected, stack) {
          failures.add('$id: unexpected $unexpected\n$stack');
          continue;
        }
      }
      // Where PyArrow has no kernel, Dart may either refuse with
      // ArrowNotImplementedError or provide its documented sensible result.
      if (expected['error'] == 'ArrowNotImplementedError' &&
          (actual as Map).containsKey('ok')) {
        continue;
      }
      if (!equivalent(actual, expected)) {
        failures.add(
          '$id\n  expected: ${jsonEncode(expected)}\n'
          '  actual:   ${jsonEncode(actual)}'
          '${cause == null ? '' : '\n  cause: $cause'}',
        );
      }
    }
    if (failures.isNotEmpty) print(failures.join('\n'));
    expect(failures, isEmpty, reason: '${failures.length} cases differ');
  });
}
