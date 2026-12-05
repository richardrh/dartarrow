#!/usr/bin/env python3
"""PyArrow 26 oracle for the array operations slice (take, filter, sort,
unique, value_counts, dictionary encoding, fill/drop null, index, diff,
view, typed accessors, from_arrays constructors, repeat and nulls).

Every expected value is produced by PyArrow; Dart never participates.
Run from the repository root:

    .venv/bin/python tool/conformance/oracle_arrayops.py
"""
import decimal
import json
import math
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from generate_api_fixtures import output  # noqa: E402

OUT = Path('test/conformance/fixtures/arrayops_pyarrow.json')
NAN = math.nan
D = decimal.Decimal


def error_class(e):
    if isinstance(e, (pa.ArrowIndexError, IndexError)):
        return 'RangeError'
    if isinstance(e, (pa.ArrowNotImplementedError, NotImplementedError)):
        return 'ArrowNotImplementedError'
    if isinstance(e, (pa.ArrowTypeError, TypeError)):
        return 'ArrowTypeError'
    if isinstance(e, (pa.ArrowInvalid, ValueError)):
        return 'ArrowInvalid'
    if isinstance(e, KeyError):
        return 'ArgumentError'
    raise e


# Inputs mirrored by test/arrayops_oracle_test.dart.
def I(): return pa.array([3, None, 1, 2, 1])
def F(): return pa.array([0.0, -0.0, NAN, None, NAN, 1.0])
def B(): return pa.array([True, None, False, True])
def S(): return pa.array(['b', None, 'a', 'b'])
def LS(): return pa.array(['b', None, 'a', 'b'], pa.large_string())
def VS(): return pa.array(['b', None, 'a', 'b'], pa.string_view())
def BIN(): return pa.array([b'b', None, b'a', b'b'])
def FSB(): return pa.array([b'b', None, b'a', b'b'], pa.binary(1))
def DEC(): return pa.array([D('1.5'), None, D('0.5'), D('1.5')], pa.decimal128(2, 1))
def TS(): return pa.array([2, None, 1, 2], pa.timestamp('s'))
def DATE(): return pa.array([2, None, 1, 2], pa.date32())
def DUR(): return pa.array([2, None, 1, 2], pa.duration('ms'))
def TIME(): return pa.array([2, None, 1, 2], pa.time32('ms'))
def L(): return pa.array([[2], None, [1], [2]])
def LL(): return pa.array([[2], None, [1], [2]], pa.large_list(pa.int64()))
def LV(): return pa.array([[2], None, [1], [2]], pa.list_view(pa.int64()))
def FL(): return pa.array([[2], None, [1], [2]], pa.list_(pa.int64(), 1))
def ST(): return pa.StructArray.from_arrays(
    [pa.array([2, None, 1, 2, 1]), pa.array(['a', 'b', None, 'a', 'c'])],
    names=['x', 'y'], mask=pa.array([False, False, False, True, False]))
def M(): return pa.array([[('k', 2)], None, [('k', 1)], [('k', 2)]],
                         pa.map_(pa.string(), pa.int64()))
def DICT(): return pa.array(['b', None, 'a', 'b', 'c']).dictionary_encode()
def REE(): return pa.RunEndEncodedArray.from_arrays(
    pa.array([2, 5, 6], pa.int32()), pa.array([1, None, 3]))
def U(): return pa.UnionArray.from_sparse(
    pa.array([0, 1, 0, 0], pa.int8()),
    [pa.array([2, None, 1, 2]), pa.array(['a', 'b', 'c', 'd'])])
def DU(): return pa.UnionArray.from_dense(
    pa.array([0, 1, 0], pa.int8()), pa.array([0, 0, 1], pa.int32()),
    [pa.array([1, 2]), pa.array(['a'])])
def N(): return pa.nulls(4)
def MDN(): return pa.array([pa.MonthDayNano([1, 2, 3]), None,
                            pa.MonthDayNano([0, 0, 1]), pa.MonthDayNano([1, 2, 3])])
def F16(): return pa.array([1.0, None, 0.5, 1.0]).cast(pa.float16())
def C(): return pa.chunked_array([[3, None], [], [1, 2, 1]])
def CE(): return pa.chunked_array([], pa.int64())
def CS(): return pa.chunked_array([[{'x': 1, 'y': 'a'}], [None, {'x': None, 'y': 'b'}]])
def CD(): return pa.chunked_array([
    pa.array(['b', 'a']).dictionary_encode(),
    pa.array(['c', 'a', None]).dictionary_encode(),
    pa.array([], pa.string()).dictionary_encode()])
def NL(): return pa.array([[1, 2], None, [], [3, None], [4]])


FAMILIES = {
    'int': I, 'float': F, 'bool': B, 'string': S, 'large_string': LS,
    'string_view': VS, 'binary': BIN, 'fixed_binary': FSB, 'decimal': DEC,
    'timestamp': TS, 'date': DATE, 'duration': DUR, 'time': TIME, 'list': L,
    'large_list': LL, 'list_view': LV, 'fixed_list': FL, 'struct': ST,
    'map': M, 'dictionary': DICT, 'union': U, 'dense_union': DU, 'null': N,
    'interval': MDN, 'float16': F16,
}

CASES = {}


def case(name, fn):
    CASES[name] = fn


for fam, make in FAMILIES.items():
    n = len(make())
    case(f'take/{fam}', lambda make=make, n=n: make().take([n - 1, None, 0]))
    case(f'take_sliced/{fam}', lambda make=make: make().slice(1).take([2, 0]))
    case(f'filter/{fam}', lambda make=make, n=n: make().filter(
        pa.array(([True, False, None] * 3)[:n])))
    case(f'filter_emit/{fam}', lambda make=make, n=n: make().filter(
        pa.array(([True, False, None] * 3)[:n]), null_selection_behavior='emit_null'))
    case(f'sort/{fam}', lambda make=make: make().sort())
    case(f'sort_desc_start/{fam}', lambda make=make: make().sort(
        'descending', null_placement='at_start'))
    case(f'unique/{fam}', lambda make=make: make().unique())
    case(f'value_counts/{fam}', lambda make=make: make().value_counts())
    case(f'dictionary_encode/{fam}', lambda make=make: make().dictionary_encode())
    case(f'dictionary_encode_nulls/{fam}', lambda make=make: make().dictionary_encode('encode'))
    case(f'fill_null/{fam}', lambda make=make: make().fill_null(make()[0]))
    case(f'drop_null/{fam}', lambda make=make: make().drop_null())
    case(f'drop_null_sliced/{fam}', lambda make=make: make().slice(1, 2).drop_null())
    case(f'index/{fam}', lambda make=make: make().index(make()[2]))
    case(f'is_nan/{fam}', lambda make=make: make().is_nan())

# PyArrow 26 bug: hashing kernels on string_view turn nulls into "" values.
# Dart keeps the null; these cases are deliberately not compared.
for op in ('unique', 'value_counts', 'dictionary_encode_nulls'):
    del CASES[f'{op}/string_view']

# Primitive specifics.
case('take/out_of_bounds', lambda: I().take([5]))
case('take/negative', lambda: I().take([-1]))
case('take/uint8_indices', lambda: I().take(pa.array([0, 1], pa.uint8())))
case('take/float_indices', lambda: I().take(pa.array([0.0])))
case('take/null_indices_array', lambda: I().take(pa.array([None, 4], pa.int32())))
case('take/sliced_indices', lambda: I().take(pa.array([9, 4, 0]).slice(1)))
case('filter/length_mismatch', lambda: I().filter([True, False]))
case('filter/int_mask', lambda: I().filter(pa.array([1, 0, 1, 0, 1])))
case('filter/bad_behavior', lambda: I().filter(
    pa.array([True] * 5), null_selection_behavior='x'))
case('filter/list_mask', lambda: I().filter([True, None, False, True, True]))
case('filter/sliced_mask', lambda: I().filter(
    pa.array([False, True, None, False, True, True]).slice(1)))
case('sort/float_desc', lambda: F().sort('descending'))
case('sort/float_start', lambda: F().sort(null_placement='at_start'))
case('sort/bad_order', lambda: I().sort('x'))
case('sort/bad_placement', lambda: I().sort(null_placement='x'))
case('sort/sliced', lambda: I().slice(1, 3).sort('descending'))
case('sort/struct_desc', lambda: ST().sort('descending'))
case('sort/struct_by_name', lambda: ST().sort(by='y'))
case('sort/struct_by_desc', lambda: ST().sort('descending', by='x'))
case('sort/unicode', lambda: pa.array(['\uffff', '\U0001f600', 'a', 'é']).sort())
case('sort/bytes', lambda: pa.array([b'\xff', b'\x00\x01', b'\x00', b'']).sort())
case('sort/uint64', lambda: pa.array([2**64 - 1, 0, 2**63], pa.uint64()).sort())
case('sort/bool_desc', lambda: B().sort('descending'))
case('sort/empty', lambda: pa.array([], pa.int64()).sort())
case('unique/float_signed_zero', lambda: F().unique())
case('value_counts/float', lambda: F().value_counts())
case('value_counts/sliced', lambda: I().slice(2).value_counts())
case('dictionary_encode/bad', lambda: I().dictionary_encode('x'))
case('dictionary_encode/sliced', lambda: S().slice(1).dictionary_encode())
case('fill_null/int_scalar', lambda: I().fill_null(0))
case('fill_null/float_to_int', lambda: I().fill_null(pa.scalar(5, pa.int32())))
case('fill_null/string_to_int', lambda: I().fill_null('x'))
case('fill_null/none', lambda: I().fill_null(None))
case('fill_null/null_scalar', lambda: I().fill_null(pa.scalar(None, pa.int64())))
case('fill_null/array', lambda: I().fill_null(pa.array([9, 8, 7, 6, 5])))
case('fill_null/array_length', lambda: I().fill_null(pa.array([9])))
case('fill_null/dictionary_existing', lambda: DICT().slice(1).fill_null('a'))
case('fill_null/dictionary_new', lambda: DICT().slice(1).fill_null('z'))
case('fill_null/struct_value', lambda: ST().fill_null({'x': 9, 'y': 'z'}))
case('fill_null/sliced', lambda: I().slice(1, 2).fill_null(7))
case('index/start', lambda: I().index(1, start=3))
case('index/start_end', lambda: I().index(1, start=3, end=4))
case('index/missing', lambda: I().index(7))
case('index/null', lambda: I().index(None))
case('index/bad_value', lambda: I().index('x'))
case('index/negative_start', lambda: I().index(1, start=-1))
case('index/end_before_start', lambda: I().index(1, start=2, end=1))
case('index/end_beyond', lambda: I().index(1, end=10))
case('index/other_scalar_type', lambda: I().index(pa.scalar(1, pa.int8())))
case('index/nan', lambda: F().index(NAN))
case('index/negative_zero', lambda: F().index(-0.0))
case('index/sliced', lambda: I().slice(2).index(2))

# Chunked arrays.
case('chunked/take', lambda: C().take([4, 0, None]))
case('chunked/take_chunked', lambda: C().take(pa.chunked_array([[4], [0, 1]])))
case('chunked/take_oob', lambda: C().take([9]))
case('chunked/take_empty', lambda: CE().take(pa.array([], pa.int64())))
case('chunked/filter', lambda: C().filter([True, True, False, True, False]))
case('chunked/filter_chunked', lambda: C().filter(
    pa.chunked_array([[True, True, False], [True, False]])))
case('chunked/filter_emit', lambda: C().filter(
    pa.array([True, None, False, None, False]), null_selection_behavior='emit_null'))
case('chunked/filter_drop_chunk', lambda: C().filter([False, False, True, True, True]))
case('chunked/filter_all', lambda: C().filter([False] * 5))
case('chunked/filter_length', lambda: C().filter([True]))
case('chunked/sort', lambda: C().sort())
case('chunked/sort_desc', lambda: C().sort('descending', null_placement='at_start'))
case('chunked/sort_empty', lambda: CE().sort())
case('chunked/unique', lambda: C().unique())
case('chunked/unique_empty', lambda: CE().unique())
case('chunked/value_counts', lambda: C().value_counts())
case('chunked/dictionary_encode', lambda: C().dictionary_encode())
case('chunked/dictionary_encode_nulls', lambda: C().dictionary_encode('encode'))
case('chunked/dictionary_encode_empty', lambda: CE().dictionary_encode())
case('chunked/fill_null', lambda: C().fill_null(0))
case('chunked/fill_null_array', lambda: C().fill_null(pa.array([0, 0, 0, 0, 0])))
case('chunked/fill_null_chunked', lambda: C().fill_null(pa.chunked_array([[0, 0, 0], [0, 0]])))
case('chunked/fill_null_no_nulls', lambda: pa.chunked_array([[1], [2]]).fill_null(0))
case('chunked/fill_null_empty', lambda: CE().fill_null(0))
case('chunked/drop_null', lambda: C().drop_null())
case('chunked/drop_null_all', lambda: pa.chunked_array([[None], [], [None]], pa.int64()).drop_null())
case('chunked/index', lambda: C().index(1))
case('chunked/index_start', lambda: C().index(1, start=3))
case('chunked/is_nan', lambda: pa.chunked_array([[1.0], [NAN, None]]).is_nan())
case('chunked/flatten_struct', lambda: CS().flatten())
case('chunked/flatten_list', lambda: pa.chunked_array([[[1]], [None]]).flatten())
case('chunked/unify', lambda: CD().unify_dictionaries())
case('chunked/unify_plain', lambda: C().unify_dictionaries())

# Typed accessors.
case('list/offsets', lambda: NL().slice(1, 3).offsets)
case('list/values', lambda: NL().slice(1, 3).values)
case('list/flatten', lambda: NL().slice(1, 3).flatten())
case('list/flatten_full', lambda: NL().flatten())
case('list/value_lengths', lambda: NL().slice(1, 3).value_lengths())
case('list/value_parent_indices', lambda: NL().slice(1, 3).value_parent_indices())
case('large_list/offsets', lambda: LL().offsets)
case('large_list/value_lengths', lambda: LL().value_lengths())
case('large_list/flatten', lambda: LL().slice(2).flatten())
case('list_view/offsets', lambda: LV().slice(1).offsets)
case('list_view/sizes', lambda: LV().slice(1).sizes)
case('list_view/values', lambda: LV().slice(1).values)
case('list_view/flatten', lambda: LV().slice(1).flatten())
case('list_view/value_lengths', lambda: LV().slice(1).value_lengths())
case('list_view/value_parent_indices', lambda: LV().slice(1).value_parent_indices())
case('fixed_list/values', lambda: FL().slice(1).values)
case('fixed_list/flatten', lambda: FL().slice(1).flatten())
case('fixed_list/value_lengths', lambda: FL().slice(1).value_lengths())
case('fixed_list/value_parent_indices', lambda: FL().slice(1).value_parent_indices())
case('map/keys', lambda: M().slice(1).keys)
case('map/items', lambda: M().slice(1).items)
case('map/offsets', lambda: M().slice(1).offsets)
case('map/values', lambda: M().slice(1).values)
case('struct/field_index', lambda: ST().slice(1).field(0))
case('struct/field_name', lambda: ST().slice(1).field('y'))
case('struct/field_negative', lambda: ST().slice(1).field(-1))
case('struct/field_missing', lambda: ST().field('z'))
case('struct/field_out_of_range', lambda: ST().field(9))
case('struct/field_duplicate', lambda: pa.StructArray.from_arrays(
    [pa.array([1]), pa.array([2])], names=['a', 'a']).field('a'))
case('struct/flatten', lambda: ST().slice(1).flatten())
case('dictionary/indices', lambda: DICT().slice(1).indices)
case('dictionary/dictionary', lambda: DICT().slice(1).dictionary)
case('dictionary/decode', lambda: DICT().slice(1).dictionary_decode())
case('ree/run_ends', lambda: REE().slice(1, 4).run_ends)
case('ree/values', lambda: REE().slice(1, 4).values)
case('ree/physical_offset', lambda: REE().slice(1, 4).find_physical_offset())
case('ree/physical_length', lambda: REE().slice(1, 4).find_physical_length())
case('ree/physical_offset_late', lambda: REE().slice(3).find_physical_offset())
case('ree/physical_length_empty', lambda: REE().slice(6).find_physical_length())
# PyArrow 26 ignores the slice offset for UnionArray.type_codes/offsets
# (a bug Dart does not reproduce), so these compare unsliced arrays.
case('union/type_codes', lambda: DU().type_codes)
case('union/offsets', lambda: DU().offsets)
case('union/field_dense', lambda: DU().slice(1).field(0))
case('union/field_sparse', lambda: U().slice(1).field(1))
case('union/field_missing', lambda: DU().field(9))
case('union/sparse_offsets', lambda: U().offsets)
case('binary/total_values_length', lambda: pa.array([b'ab', None, b'c']).slice(1).total_values_length)
case('large_binary/total_values_length', lambda: pa.array([b'ab'], pa.large_binary()).total_values_length)
case('bool/true_count', lambda: B().true_count)
case('bool/false_count', lambda: B().false_count)
case('bool/true_count_sliced', lambda: B().slice(1).true_count)

# from_arrays constructors.
V = lambda: pa.array([1, 2, 3, 4])
case('from_list/basic', lambda: pa.ListArray.from_arrays([0, 2, 4], V()))
case('from_list/null_offsets', lambda: pa.ListArray.from_arrays([0, None, 2, 4], V()))
case('from_list/null_first', lambda: pa.ListArray.from_arrays([None, 2, 4], V()))
case('from_list/null_last', lambda: pa.ListArray.from_arrays([0, 2, None], V()))
case('from_list/mask', lambda: pa.ListArray.from_arrays([0, 2, 4], V(), mask=pa.array([False, True])))
case('from_list/mask_and_nulls', lambda: pa.ListArray.from_arrays(
    [0, None, 4], V(), mask=pa.array([False, True])))
case('from_list/mask_with_null', lambda: pa.ListArray.from_arrays(
    [0, 2, 4], V(), mask=pa.array([False, None])))
case('from_list/empty_offsets', lambda: pa.ListArray.from_arrays(pa.array([], pa.int32()), V()))
case('from_list/single_offset', lambda: pa.ListArray.from_arrays([0], V()))
case('from_list/out_of_bounds', lambda: pa.ListArray.from_arrays([0, 5], V()))
case('from_list/decreasing', lambda: pa.ListArray.from_arrays([2, 0], V()))
case('from_list/negative', lambda: pa.ListArray.from_arrays([-1, 0], V()))
case('from_list/int8_offsets', lambda: pa.ListArray.from_arrays(pa.array([0, 2], pa.int8()), V()))
case('from_list/type', lambda: pa.ListArray.from_arrays(
    [0, 2], V(), type=pa.list_(pa.field('x', pa.int64(), nullable=False))))
case('from_list/type_mismatch', lambda: pa.ListArray.from_arrays([0, 2], V(), type=pa.list_(pa.int32())))
case('from_list/type_large', lambda: pa.ListArray.from_arrays([0, 2], V(), type=pa.large_list(pa.int64())))
case('from_list/sliced_offsets', lambda: pa.ListArray.from_arrays(pa.array([9, 0, 1, 3]).slice(1), V()))
case('from_list/sliced_values', lambda: pa.ListArray.from_arrays([0, 1, 3], V().slice(1)))
case('from_list/list_values', lambda: pa.ListArray.from_arrays([0, 1], [7]))
case('from_large_list/null_offsets', lambda: pa.LargeListArray.from_arrays([0, None, 4], V()))
case('from_list_view/basic', lambda: pa.ListViewArray.from_arrays([0, 1, 0], [2, 0, 4], V()))
case('from_list_view/null_offset', lambda: pa.ListViewArray.from_arrays([0, None, 0], [2, 0, 4], V()))
case('from_list_view/null_size', lambda: pa.ListViewArray.from_arrays([0, 1, 0], [2, None, 4], V()))
case('from_list_view/lengths', lambda: pa.ListViewArray.from_arrays([0, 1], [2, 0, 4], V()))
case('from_list_view/mask', lambda: pa.ListViewArray.from_arrays(
    [0, 1, 0], [2, 0, 4], V(), mask=pa.array([False, True, False])))
case('from_large_list_view/basic', lambda: pa.LargeListViewArray.from_arrays([0], [2], V()))
case('from_map/basic', lambda: pa.MapArray.from_arrays([0, 1, None, 3], ['a', 'b', 'c'], [1, None, 3]))
case('from_map/null_key', lambda: pa.MapArray.from_arrays([0, 1, 3], ['a', None, 'c'], [1, 2, 3]))
case('from_map/lengths', lambda: pa.MapArray.from_arrays([0, 1, 3], ['a', 'b', 'c'], [1, 2]))
case('from_map/mask', lambda: pa.MapArray.from_arrays(
    [0, 1, 3], ['a', 'b', 'c'], [1, 2, 3], mask=pa.array([True, False])))
case('from_map/type', lambda: pa.MapArray.from_arrays(
    [0, 1, 3], ['a', 'b', 'c'], [1, 2, 3], type=pa.map_(pa.string(), pa.int64(), keys_sorted=True)))
case('from_fixed_list/size', lambda: pa.FixedSizeListArray.from_arrays(V(), 2))
case('from_fixed_list/mask', lambda: pa.FixedSizeListArray.from_arrays(V(), 2, mask=pa.array([True, False])))
case('from_fixed_list/both', lambda: pa.FixedSizeListArray.from_arrays(V(), 2, type=pa.list_(pa.int64(), 2)))
case('from_fixed_list/neither', lambda: pa.FixedSizeListArray.from_arrays(V()))
case('from_fixed_list/not_multiple', lambda: pa.FixedSizeListArray.from_arrays(V(), 3))
case('from_fixed_list/zero', lambda: pa.FixedSizeListArray.from_arrays(V(), 0))
case('from_fixed_list/type', lambda: pa.FixedSizeListArray.from_arrays(
    V(), type=pa.list_(pa.field('x', pa.int64()), 2)))
case('from_fixed_list/type_mismatch', lambda: pa.FixedSizeListArray.from_arrays(
    V(), type=pa.list_(pa.int32(), 2)))
case('from_fixed_list/type_not_fixed', lambda: pa.FixedSizeListArray.from_arrays(
    V(), type=pa.list_(pa.int64())))
SA = lambda: pa.array([1, 2])
SB = lambda: pa.array(['x', 'y'])
case('from_struct/names', lambda: pa.StructArray.from_arrays([SA(), SB()], names=['a', 'b']))
case('from_struct/fields', lambda: pa.StructArray.from_arrays([SA(), SB()], fields=[
    pa.field('a', pa.int64(), nullable=False), pa.field('b', pa.string())]))
case('from_struct/fields_mismatch', lambda: pa.StructArray.from_arrays([SA(), SB()], fields=[
    pa.field('a', pa.int32()), pa.field('b', pa.string())]))
case('from_struct/type', lambda: pa.StructArray.from_arrays(
    [SA(), SB()], type=pa.struct([('a', pa.int64()), ('b', pa.string())])))
case('from_struct/both', lambda: pa.StructArray.from_arrays([SA(), SB()], names=['a', 'b'], fields=[
    pa.field('a', pa.int64()), pa.field('b', pa.string())]))
case('from_struct/neither', lambda: pa.StructArray.from_arrays([SA(), SB()]))
case('from_struct/name_count', lambda: pa.StructArray.from_arrays([SA(), SB()], names=['a']))
case('from_struct/lengths', lambda: pa.StructArray.from_arrays([SA(), pa.array([1])], names=['a', 'b']))
case('from_struct/mask', lambda: pa.StructArray.from_arrays(
    [SA(), SB()], names=['a', 'b'], mask=pa.array([True, False])))
case('from_struct/mask_null', lambda: pa.StructArray.from_arrays(
    [SA(), SB()], names=['a', 'b'], mask=pa.array([True, None])))
case('from_struct/empty', lambda: pa.StructArray.from_arrays([], names=[]))
case('from_struct/empty_mask', lambda: pa.StructArray.from_arrays([], names=[], mask=pa.array([True, False])))
case('from_struct/sliced', lambda: pa.StructArray.from_arrays([SA().slice(1), SB().slice(0, 1)], names=['a', 'b']))
case('from_struct/lists', lambda: pa.StructArray.from_arrays([[1, 2], ['x', 'y']], names=['a', 'b']))
case('from_dictionary/arrays', lambda: pa.DictionaryArray.from_arrays(
    pa.array([0, 1, None], pa.int8()), pa.array(['a', 'b'])))
case('from_dictionary/lists', lambda: pa.DictionaryArray.from_arrays([0, 1, 0], ['a', 'b']))
case('from_dictionary/mask', lambda: pa.DictionaryArray.from_arrays([0, 1, 0], ['a', 'b'], mask=[False, True, False]))
case('from_dictionary/mask_array_indices', lambda: pa.DictionaryArray.from_arrays(
    pa.array([0, 1]), ['a', 'b'], mask=[False, True]))
case('from_dictionary/out_of_bounds', lambda: pa.DictionaryArray.from_arrays([0, 5], ['a', 'b']))
case('from_dictionary/negative', lambda: pa.DictionaryArray.from_arrays([0, -1], ['a', 'b']))
case('from_dictionary/float_indices', lambda: pa.DictionaryArray.from_arrays(pa.array([0.0]), ['a', 'b']))
case('from_dictionary/ordered', lambda: pa.DictionaryArray.from_arrays([0], ['a', 'b'], ordered=True))
case('from_dictionary/null_value', lambda: pa.DictionaryArray.from_arrays([0, 1], ['a', None]))
case('from_ree/lists', lambda: pa.RunEndEncodedArray.from_arrays([2, 3], ['a', 'b']))
case('from_ree/type', lambda: pa.RunEndEncodedArray.from_arrays(
    [2, 3], ['a', 'b'], type=pa.run_end_encoded(pa.int16(), pa.string())))
case('from_ree/type_values', lambda: pa.RunEndEncodedArray.from_arrays(
    [2, 3], ['a', 'b'], type=pa.run_end_encoded(pa.int16(), pa.int64())))
case('from_ree/decreasing', lambda: pa.RunEndEncodedArray.from_arrays([3, 2], ['a', 'b']))
case('from_ree/extra_values', lambda: pa.RunEndEncodedArray.from_arrays([3], ['a', 'b']))
case('from_ree/uint8', lambda: pa.RunEndEncodedArray.from_arrays(pa.array([3], pa.uint8()), ['a']))
case('from_ree/zero', lambda: pa.RunEndEncodedArray.from_arrays([0], ['a']))

# view.
for name, ty in [('uint64', pa.uint64()), ('float64', pa.float64()), ('timestamp', pa.timestamp('s')),
                 ('duration', pa.duration('ms')), ('date64', pa.date64()), ('time64', pa.time64('us')),
                 ('int32', pa.int32()), ('null', pa.null()), ('string', pa.string()),
                 ('dictionary', pa.dictionary(pa.int64(), pa.int64())),
                 ('decimal', pa.decimal128(5, 2)), ('fixed_binary', pa.binary(8))]:
    case(f'view/int64_as_{name}', lambda ty=ty: pa.array([1, None, -1]).view(ty))
case('view/sliced', lambda: pa.array([1, None, -1]).slice(1).view(pa.uint64()))
case('view/string_binary', lambda: pa.array(['a', None]).view(pa.binary()))
case('view/string_large', lambda: pa.array(['a']).view(pa.large_string()))
case('view/string_view', lambda: pa.array(['a']).view(pa.string_view()))
case('view/list_child', lambda: pa.array([[1, None]]).view(pa.list_(pa.uint64())))
case('view/struct', lambda: pa.array([{'a': 1}]).view(pa.struct([('b', pa.uint64())])))
case('view/null_as_int', lambda: pa.nulls(2).view(pa.int64()))
case('view/bool_as_uint8', lambda: pa.array([True]).view(pa.uint8()))
case('view/int8_as_uint8', lambda: pa.array([1, -1], pa.int8()).view(pa.uint8()))
case('view/dictionary_indices', lambda: pa.array(['a']).dictionary_encode().view(pa.int32()))
case('view/dictionary', lambda: pa.array(['a']).dictionary_encode().view(
    pa.dictionary(pa.uint32(), pa.binary())))
case('view/interval_decimal', lambda: MDN().slice(0, 1).view(pa.decimal128(38, 0)))
case('view/timezone', lambda: pa.array([1], pa.timestamp('s')).view(pa.timestamp('s', 'UTC')))
case('view/map_as_list', lambda: M().view(pa.list_(pa.struct([
    pa.field('key', pa.string(), nullable=False), pa.field('value', pa.int64())]))))

# diff.
DIFFS = {
    'equal': (lambda: pa.array([1, None]), lambda: pa.array([1, None])),
    'types': (lambda: pa.array([1]), lambda: pa.array([[1]], pa.list_(pa.int32()))),
    'float': (lambda: pa.array([1.5, 1e20, 1 / 3, NAN, math.inf, -0.0, 123456789.0, 1e-5, -2.5e-7]),
              lambda: pa.array([2.0])),
    'nan': (lambda: pa.array([NAN]), lambda: pa.array([NAN])),
    'string': (lambda: pa.array(['a"b\n\\\t\r', 'é', None]), lambda: pa.array(['x'])),
    'binary': (lambda: pa.array([b'\x01\xab']), lambda: pa.array([b'x'])),
    'timestamp': (lambda: pa.array([1, 1500], pa.timestamp('ms', 'UTC')),
                  lambda: pa.array([2], pa.timestamp('ms', 'UTC'))),
    'timestamp_ns': (lambda: pa.array([-1], pa.timestamp('ns')), lambda: pa.array([2], pa.timestamp('ns'))),
    'timestamp_s': (lambda: pa.array([86401], pa.timestamp('s')), lambda: pa.array([-86401], pa.timestamp('s'))),
    'date32': (lambda: pa.array([1, -1], pa.date32()), lambda: pa.array([2], pa.date32())),
    'date64': (lambda: pa.array([86400000], pa.date64()), lambda: pa.array([-1], pa.date64())),
    'time32': (lambda: pa.array([1], pa.time32('ms')), lambda: pa.array([2], pa.time32('ms'))),
    'time64': (lambda: pa.array([3600000001], pa.time64('us')), lambda: pa.array([2], pa.time64('us'))),
    'duration': (lambda: pa.array([1], pa.duration('s')), lambda: pa.array([2], pa.duration('s'))),
    'decimal': (lambda: pa.array([D('1.50'), D('-0.05')]), lambda: pa.array([D('2.25'), D('-0.05')])),
    'list': (lambda: pa.array([[1, None], []]), lambda: pa.array([[1]])),
    'struct': (lambda: pa.array([{'a': 1, 'b': None}, {'a': None, 'b': 2}]),
               lambda: pa.array([{'a': 1, 'b': 3}])),
    'union': (lambda: pa.UnionArray.from_sparse(pa.array([0, 1], pa.int8()), [pa.array([1, 2]), pa.array(['a', None])]),
              lambda: pa.UnionArray.from_sparse(pa.array([0], pa.int8()), [pa.array([5]), pa.array(['z'])])),
    'dictionary': (lambda: pa.array(['a']).dictionary_encode(), lambda: pa.array(['b']).dictionary_encode()),
    'dictionary_indices': (lambda: pa.array(['a', 'b']).dictionary_encode(),
                           lambda: pa.DictionaryArray.from_arrays(pa.array([1, 0], pa.int32()), pa.array(['a', 'b']))),
    'list_view': (lambda: pa.array([[1]], pa.list_view(pa.int64())), lambda: pa.array([[2]], pa.list_view(pa.int64()))),
    'null': (lambda: pa.nulls(2), lambda: pa.nulls(3)),
    'null_equal': (lambda: pa.nulls(2), lambda: pa.nulls(2)),
    'interval': (lambda: pa.array([pa.MonthDayNano([1, 2, 3])]), lambda: pa.array([pa.MonthDayNano([1, 2, 4])])),
    'bool': (lambda: pa.array([True, False]), lambda: pa.array([False])),
    'int8': (lambda: pa.array([1, -2], pa.int8()), lambda: pa.array([3], pa.int8())),
    'uint64': (lambda: pa.array([2**64 - 1], pa.uint64()), lambda: pa.array([3], pa.uint64())),
    'float16': (lambda: pa.array([1.5], pa.float16()), lambda: pa.array([2.5], pa.float16())),
    'float32': (lambda: pa.array([0.1], pa.float32()), lambda: pa.array([2.5], pa.float32())),
    'fixed_binary': (lambda: pa.array([b'ab'], pa.binary(2)), lambda: pa.array([b'cd'], pa.binary(2))),
    'map': (lambda: M().slice(0, 1), lambda: M().slice(1, 2)),
    'run_end': (lambda: pa.RunEndEncodedArray.from_arrays([2], [1]), lambda: pa.RunEndEncodedArray.from_arrays([1], [1])),
    'insert': (lambda: pa.array([1, 2, 3]), lambda: pa.array([0, 1, 2, 3, 4])),
    'mixed': (lambda: pa.array([1, 2, 3, 4, 5]), lambda: pa.array([1, 9, 3, 5, 6])),
    'delete_all': (lambda: pa.array([1, 2]), lambda: pa.array([], pa.int64())),
    'sliced': (lambda: pa.array([0, 1, 2, 3]).slice(1), lambda: pa.array([1, 3])),
    'fixed_list': (lambda: pa.array([[1, 2]], pa.list_(pa.int64(), 2)), lambda: pa.array([[1, 3]], pa.list_(pa.int64(), 2))),
    'string_view': (lambda: pa.array(['a'], pa.string_view()), lambda: pa.array(['b'], pa.string_view())),
    'list_of_duration': (lambda: pa.array([[1]], pa.list_(pa.duration('s'))), lambda: pa.array([[2]], pa.list_(pa.duration('s')))),
    'large_list_nested': (lambda: pa.array([[[1]], [[2, 3]]], pa.large_list(pa.list_(pa.int64()))),
                          lambda: pa.array([[[1]]], pa.large_list(pa.list_(pa.int64())))),
}
for name, (left, right) in DIFFS.items():
    case(f'diff/{name}', lambda left=left, right=right: left().diff(right()))

# Module functions.
case('nulls/default', lambda: pa.nulls(3))
case('nulls/int32', lambda: pa.nulls(2, pa.int32()))
case('nulls/dictionary', lambda: pa.nulls(2, pa.dictionary(pa.int8(), pa.string())))
case('nulls/sparse_union', lambda: pa.nulls(2, pa.sparse_union([pa.field('a', pa.int32())])))
case('nulls/dense_union', lambda: pa.nulls(2, pa.dense_union([pa.field('a', pa.int32())])))
case('nulls/struct', lambda: pa.nulls(2, pa.struct([('a', pa.int32())])))
case('nulls/list', lambda: pa.nulls(2, pa.list_(pa.int32())))
case('nulls/zero', lambda: pa.nulls(0, pa.string()))
case('repeat/int', lambda: pa.repeat(1, 3))
case('repeat/none', lambda: pa.repeat(None, 2))
case('repeat/scalar', lambda: pa.repeat(pa.scalar(1, pa.int8()), 2))
case('repeat/list', lambda: pa.repeat([1, 2], 2))
case('repeat/struct', lambda: pa.repeat({'a': 1}, 2))
case('repeat/negative', lambda: pa.repeat(1, -1))
case('repeat/zero', lambda: pa.repeat('x', 0))
case('repeat/dictionary', lambda: pa.repeat(pa.array(['a']).dictionary_encode()[0], 2))
case('repeat/null_scalar', lambda: pa.repeat(pa.scalar(None, pa.string()), 2))
case('repeat/string', lambda: pa.repeat('ab', 2))


def main():
    cases = []
    for name in CASES:
        try:
            expected = {'ok': output(CASES[name]())}
        except Exception as e:  # noqa: BLE001
            expected = {'error': error_class(e)}
        cases.append({'id': name, 'expected': expected})
    payload = {'producer': {'name': 'pyarrow', 'version': pa.__version__}, 'cases': cases}
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(payload, indent=1, sort_keys=True) + '\n')
    print(f'wrote {len(cases)} cases to {OUT}')


if __name__ == '__main__':
    main()
