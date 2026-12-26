#!/usr/bin/env python3
"""PyArrow 26 oracle for the vector, nested and aggregate functions of
pyarrow.compute that oracle_compute.py leaves out, and for the module
helpers top_k_unstable, bottom_k_unstable, fill_null and index.

Same format as oracle_compute_math.py. `random` is only checked for shape
and range (test/compute_vector_test.dart): its values are seeded per
implementation.

    .venv/bin/python tool/conformance/oracle_compute_vector.py
"""
import decimal
import warnings
import math
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from oracle_compute_math import LIBM, Oracle, TypeTable, write  # noqa: E402

OUT = Path('test/conformance/fixtures/compute_vector_pyarrow.json')
NAN, INF = math.nan, math.inf
D = decimal.Decimal
A = pa.array
S = pa.scalar
LIBM.update({'rank_normal', 'skew', 'kurtosis'})

UNARY = ['drop_null', 'array_sort_indices', 'indices_nonzero', 'unique', 'value_counts',
         'dictionary_encode', 'dictionary_decode', 'run_end_encode', 'run_end_decode',
         'cumulative_sum', 'cumulative_sum_checked', 'cumulative_prod', 'cumulative_prod_checked',
         'cumulative_max', 'cumulative_min', 'cumulative_mean', 'pairwise_diff',
         'pairwise_diff_checked', 'inverse_permutation', 'list_flatten', 'list_parent_indices',
         'list_value_length', 'mode', 'quantile', 'tdigest', 'approximate_median', 'skew',
         'kurtosis', 'first_last', 'rank', 'rank_quantile', 'rank_normal']


def dec(values, t):
    return A([None if v is None else D(v) for v in values], t)


def type_rows(table):
    for f in UNARY:
        table.row(f, f)
    table.row('take', 'take', ['$x', A([0])])
    table.row('take.indices', 'take', [A([1]), '$x'])
    table.row('filter', 'filter', ['$x', A([True])])
    table.row('filter.mask', 'filter', [A([1]), '$x'])
    table.row('sort_indices', 'sort_indices', options=('SortOptions', {'sort_keys': [('', 'ascending')]}))
    table.row('partition_nth_indices', 'partition_nth_indices', options=('PartitionNthOptions', {'pivot': 0}))
    table.row('select_k_unstable', 'select_k_unstable',
              options=('SelectKOptions', {'k': 1, 'sort_keys': [('', 'descending')]}))
    table.row('winsorize', 'winsorize', options=('WinsorizeOptions', {'lower_limit': 0.1, 'upper_limit': 0.9}))
    table.row('scatter', 'scatter', ['$x', A([0])])
    table.row('scatter.indices', 'scatter', [A([1]), '$x'])
    table.row('search_sorted', 'search_sorted', ['$x', '$x'])
    table.row('list_element', 'list_element', ['$x', S(0)])
    table.row('list_element.index', 'list_element', [A([[1]]), '$x'])
    table.row('list_slice', 'list_slice', options=('ListSliceOptions', {'start': 0, 'stop': 1}))
    table.row('make_struct', 'make_struct', ['$x', '$x'], ('MakeStructOptions', {'field_names': ['a', 'b']}))
    table.row('struct_field', 'struct_field', options=('StructFieldOptions', {'indices': [0]}))
    table.row('map_lookup', 'map_lookup', options=('MapLookupOptions', {'query_key': S(1, pa.int8()), 'occurrence': 'first'}))
    table.row('index', 'index', options=('IndexOptions', {'value': S(1)}))
    table.row('pivot_wider', 'pivot_wider', [A(['a']), '$x'], ('PivotWiderOptions', {'key_names': ['a']}))
    table.row('pivot_wider.keys', 'pivot_wider', ['$x', A([1])], ('PivotWiderOptions', {'key_names': ['a']}))


def selection_cases(o):
    x = A([5, None, 1, 3, 1, None, 7])
    values = {
        'int': x,
        'float': A([1.5, NAN, None, -0.0, 0.0, INF, -INF]),
        'string': A(['b', None, 'a', '', 'é', 'b', 'aa']),
        'bool': A([True, None, False, True, False, None, True]),
        'decimal': dec(['1.5', None, '-2', '0', '3', '1.5', None], pa.decimal128(5, 2)),
        'dictionary': A(['b', None, 'a', 'c', 'a', None, 'b']).dictionary_encode(),
        'struct': A([{'a': 1, 'b': 'x'}, None, {'a': 1, 'b': 'a'}, {'a': None, 'b': 'y'}, {'a': 0, 'b': None}, {'a': 1, 'b': 'x'}, {'a': 2, 'b': 'b'}]),
        'list': A([[1], None, [], [2, 3], [1], None, [4]]),
        'timestamp': A([5, None, 1, 3, 1, None, 7], pa.timestamp('ms', 'UTC')),
        'null': pa.nulls(7),
        'fixed': A([b'ab', None, b'aa', b'zz', b'aa', None, b'ba'], pa.binary(2)),
        'large_string': A(['b', None, 'a', '', 'é', 'b', 'aa'], pa.large_string()),
    }
    for name, v in values.items():
        o.case(name, 'take', [v, A([6, 0, None, 2])])
        o.case(name, 'filter', [v, A([True, False, None, True, True, False, True])])
        o.case(f'{name}.emit', 'filter', [v, A([True, False, None, True, True, False, True])],
               ('FilterOptions', {'null_selection_behavior': 'emit_null'}))
        o.case(name, 'drop_null', [v])
        o.case(name, 'unique', [v])
        o.case(name, 'value_counts', [v])
        o.case(name, 'dictionary_encode', [v])
        o.case(f'{name}.encodeNulls', 'dictionary_encode', [v], ('DictionaryEncodeOptions', {'null_encoding': 'encode'}))
        o.case(name, 'run_end_encode', [v])
        for order in ('ascending', 'descending'):
            for np in ('at_start', 'at_end'):
                o.case(f'{name}.{order}.{np}', 'array_sort_indices', [v],
                       ('ArraySortOptions', {'order': order, 'null_placement': np}))
                o.case(f'{name}.{order}.{np}', 'sort_indices', [v],
                       ('SortOptions', {'sort_keys': [('', order)], 'null_placement': np}))
                o.case(f'{name}.{order}.{np}', 'rank', [v],
                       ('RankOptions', {'sort_keys': order, 'null_placement': np}))
                o.case(f'{name}.{order}.{np}', 'rank_quantile', [v],
                       ('RankQuantileOptions', {'sort_keys': order, 'null_placement': np}))
                o.case(f'{name}.{order}.{np}', 'rank_normal', [v],
                       ('RankQuantileOptions', {'sort_keys': order, 'null_placement': np}))
            for k in (0, 3, 9):
                o.case(f'{name}.{order}.{k}', 'select_k_unstable', [v],
                       ('SelectKOptions', {'k': k, 'sort_keys': [('', order)]}))
        for tie in ('min', 'max', 'first', 'dense'):
            o.case(f'{name}.{tie}', 'rank', [v], ('RankOptions', {'tiebreaker': tie}))
        o.case(name, 'index', [v], ('IndexOptions', {'value': v[2]}))
        o.case(f'selection.{name}', 'mode', [v])
        o.case(f'selection.{name}', 'first_last', [v])
    for name in ('int', 'float', 'string', 'bool', 'decimal', 'timestamp', 'null'):
        v = values[name]
        for f in ('array_take', 'take'):
            o.case(f'{name}.chunked', f, [pa.chunked_array([v[:3], v[3:3], v[3:]]), A([6, 0, None, 2])])
        o.case(f'{name}.chunkedIndices', 'take', [v, pa.chunked_array([[6, 0], [None, 2]])])
        o.case(f'{name}.chunked', 'filter', [pa.chunked_array([v[:3], v[3:]]), A([True, False, None, True, True, False, True])])
        o.case(f'{name}.chunkedMask', 'filter', [v, pa.chunked_array([[True, False, None], [True, True, False, True]])])
        o.case(f'{name}.chunked', 'drop_null', [pa.chunked_array([v[:2], v[2:]])])
        o.case(f'{name}.chunked', 'unique', [pa.chunked_array([v[:2], v[2:]])])
        o.case(f'{name}.chunked', 'value_counts', [pa.chunked_array([v[:2], v[2:]])])
        o.case(f'{name}.chunked', 'dictionary_encode', [pa.chunked_array([v[:2], [], v[2:]], v.type)])
        o.case(f'{name}.chunked', 'sort_indices', [pa.chunked_array([v[:2], v[2:]])],
               ('SortOptions', {'sort_keys': [('', 'descending')]}))
        o.case(f'{name}.chunked', 'array_sort_indices', [pa.chunked_array([v[:2], v[2:]])])
        o.case(f'{name}.chunked', 'rank', [pa.chunked_array([v[:2], v[2:]])])
        o.case(f'{name}.slice', 'take', [v[2:], A([0, 3])])
        o.case(f'{name}.slice', 'sort_indices', [v[1:5]])
        o.case(f'{name}.slice', 'rank', [v[1:5]])
        o.case(f'{name}.chunked', 'run_end_encode', [pa.chunked_array([v[:2], v[2:]])])
        o.case(f'{name}.chunked', 'select_k_unstable', [pa.chunked_array([v[:2], v[2:]])],
               ('SelectKOptions', {'k': 2, 'sort_keys': [('', 'ascending')]}))
        o.case(f'{name}.chunked', 'index', [pa.chunked_array([v[:2], v[2:]])], ('IndexOptions', {'value': v[3]}))
    o.case('outOfBounds', 'take', [x, A([7])])
    o.case('negative', 'take', [x, A([-1])])
    o.case('uint8Indices', 'take', [x, A([1, 0], pa.uint8())])
    o.case('floatIndices', 'take', [x, A([1.0])])
    o.case('scalarIndex', 'take', [x, S(1)])
    o.case('scalarValue', 'take', [S(1), A([0])])
    o.case('noBoundscheck', 'take', [x, A([0])], ('TakeOptions', {'boundscheck': False}))
    o.case('empty', 'take', [x, A([], pa.int32())])
    o.case('dictionaryIndices', 'take', [x, A([1, 0]).dictionary_encode()])
    o.case('mismatch', 'filter', [x, A([True])])
    o.case('notBool', 'filter', [x, A([1] * 7)])
    o.case('scalarMask', 'filter', [x, S(True)])
    o.case('scalarMaskFalse', 'filter', [x, S(False)])
    o.case('scalarMaskNull', 'filter', [x, S(None, pa.bool_())], ('FilterOptions', {'null_selection_behavior': 'emit_null'}))
    o.case('badBehavior', 'filter', [x, A([True] * 7)], ('FilterOptions', {'null_selection_behavior': 'nope'}))
    o.case('scalar', 'drop_null', [S(None, pa.int64())])
    o.case('scalarValid', 'drop_null', [S(1)])
    o.case('badOrder', 'array_sort_indices', [x], ('ArraySortOptions', {'order': 'up'}))
    o.case('noKeys', 'sort_indices', [x])
    o.case('twoKeys', 'sort_indices', [x], ('SortOptions', {'sort_keys': [('', 'ascending'), ('', 'descending')]}))
    t = pa.table({'a': A([2, 1, None, 1, 2]), 'b': A(['x', 'y', 'z', None, 'a'])})
    o.case('table', 'sort_indices', [t], ('SortOptions', {'sort_keys': [('a', 'ascending'), ('b', 'descending')]}))
    o.case('table.atStart', 'sort_indices', [t], ('SortOptions', {'sort_keys': [('a', 'descending'), ('b', 'ascending')], 'null_placement': 'at_start'}))
    o.case('table.unknown', 'sort_indices', [t], ('SortOptions', {'sort_keys': [('zz', 'ascending')]}))
    o.case('table.noKeys', 'sort_indices', [t])
    o.case('table', 'select_k_unstable', [t], ('SelectKOptions', {'k': 3, 'sort_keys': [('a', 'descending'), ('b', 'ascending')]}))
    o.case('table', 'rank', [t])
    o.case('table', 'take', [t, A([1, 0])])
    o.case('table', 'filter', [t, A([True, False, True, None, True])])
    o.case('table', 'drop_null', [t])
    o.case('struct', 'sort_indices', [values['struct']],
           ('SortOptions', {'sort_keys': [('b', 'ascending')]}))
    for k in (-1, 0):
        o.case(f'k{k}', 'select_k_unstable', [x], ('SelectKOptions', {'k': k, 'sort_keys': [('', 'ascending')]}))
    o.case('noSortKeys', 'select_k_unstable', [x], ('SelectKOptions', {'k': 1, 'sort_keys': []}))
    for pivot in (0, 1, 3, 6, 7, 8, -1):
        for np in ('at_start', 'at_end'):
            o.case(f'{pivot}.{np}', 'partition_nth_indices', [x], ('PartitionNthOptions', {'pivot': pivot, 'null_placement': np}))
    o.case('float', 'partition_nth_indices', [values['float']], ('PartitionNthOptions', {'pivot': 3}))
    o.case('string', 'partition_nth_indices', [values['string']], ('PartitionNthOptions', {'pivot': 3}))
    o.case('chunked', 'partition_nth_indices', [pa.chunked_array([x])], ('PartitionNthOptions', {'pivot': 3}))
    o.case('noOptions', 'partition_nth_indices', [x])
    o.case('badTiebreaker', 'rank', [x], ('RankOptions', {'tiebreaker': 'nope'}))
    o.case('dictionary', 'dictionary_decode', [values['dictionary']])
    o.case('plain', 'dictionary_decode', [x])
    o.case('chunked', 'dictionary_decode', [pa.chunked_array([values['dictionary'][:2], values['dictionary'][2:]])])
    o.case('alreadyEncoded', 'dictionary_encode', [values['dictionary']])
    o.case('badEncoding', 'dictionary_encode', [x], ('DictionaryEncodeOptions', {'null_encoding': 'nope'}))
    for t in (pa.int16(), pa.int32(), pa.int64(), pa.int8(), pa.uint32()):
        o.case(f'{t}', 'run_end_encode', [x], ('RunEndEncodeOptions', {'run_end_type': t}))
    o.case('overflow', 'run_end_encode', [A(list(range(200)))], ('RunEndEncodeOptions', {'run_end_type': pa.int8()}))
    ree = pc.run_end_encode(A([1, 1, None, None, 2, 2, 2]))
    o.case('ree', 'run_end_decode', [ree])
    o.case('reeSlice', 'run_end_decode', [ree[1:5]])
    o.case('reeChunked', 'run_end_decode', [pa.chunked_array([ree[:3], ree[3:]])])
    o.case('plain', 'run_end_decode', [x])
    o.case('ree', 'run_end_encode', [ree])
    o.case('empty', 'run_end_encode', [x[:0]])
    o.case('nonzero', 'indices_nonzero', [A([0, 1, None, 2, -3])])
    o.case('bool', 'indices_nonzero', [A([True, False, None, True])])
    o.case('float', 'indices_nonzero', [A([0.0, -0.0, NAN, 1.5, None])])
    o.case('decimal', 'indices_nonzero', [dec(['0', '1.5', None], pa.decimal128(5, 2))])
    o.case('chunked', 'indices_nonzero', [pa.chunked_array([[0, 1], [], [2, 0, 3]])])
    o.case('slice', 'indices_nonzero', [A([1, 0, 1, 1])[1:]])
    o.case('string', 'indices_nonzero', [A(['a'])])
    o.case('null', 'indices_nonzero', [pa.nulls(2)])
    for name, v in (('int', A([3, 1, 2])), ('int32', A([0, 3, 1, 1], pa.int32())), ('nulls', A([None, 0, 1], pa.int8())),
                    ('negative', A([-1, 0])), ('outOfRange', A([0, 5])), ('empty', A([], pa.int64())),
                    ('chunked', pa.chunked_array([[2, 0], [1]])), ('uint', A([0, 1], pa.uint8()))):
        o.case(name, 'inverse_permutation', [v])
        o.case(f'{name}.max5', 'inverse_permutation', [v], ('InversePermutationOptions', {'max_index': 5}))
        o.case(f'{name}.int8', 'inverse_permutation', [v], ('InversePermutationOptions', {'output_type': pa.int8()}))
        o.case(name, 'scatter', [A([10, 20, 30, 40])[:len(v)] if len(v) <= 4 else A([1] * len(v)), v])
        o.case(f'{name}.max5', 'scatter', [A(['a', 'b', 'c', 'd'])[:len(v)], v], ('ScatterOptions', {'max_index': 5}))
    o.case('lengthMismatch', 'scatter', [A([1, 2]), A([0])])
    o.case('struct', 'scatter', [values['struct'][:3], A([2, 0, 1])])
    o.case('string.uint', 'inverse_permutation', [A([1, 0])], ('InversePermutationOptions', {'output_type': pa.string()}))


def cumulative_cases(o):
    ints = {t: A([None, 1, 2, -3 if pa.types.is_signed_integer(t) else 3, lo, hi, None, 5], t)
            for t, lo, hi in [(pa.int8(), -128, 127), (pa.int32(), -2**31, 2**31 - 1),
                              (pa.int64(), -2**63, 2**63 - 1), (pa.uint8(), 0, 255),
                              (pa.uint64(), 0, 2**64 - 1)]}
    data = {str(t): x for t, x in ints.items()}
    data['float64'] = A([1.5, None, NAN, -2.0, INF, 0.5])
    data['float32'] = A([1.5, None, -2.0, 0.25], pa.float32())
    data['small'] = A([2, None, 3, -1, 4])
    for f in ('cumulative_sum', 'cumulative_sum_checked', 'cumulative_prod', 'cumulative_prod_checked',
              'cumulative_max', 'cumulative_min', 'cumulative_mean'):
        for name, x in data.items():
            o.case(name, f, [x])
            for skip in (False, True):
                o.case(f'{name}.skip{skip}', f, [x], ('CumulativeOptions', {'skip_nulls': skip}))
        o.case('start', f, [data['small']], ('CumulativeOptions', {'start': 10, 'skip_nulls': True}))
        o.case('startFloat', f, [data['small']], ('CumulativeOptions', {'start': 0.5}))
        o.case('startScalar', f, [data['small']], ('CumulativeOptions', {'start': S(10, pa.int8())}))
        o.case('startNull', f, [data['small']], ('CumulativeOptions', {'start': S(None, pa.int64())}))
        o.case('chunked', f, [pa.chunked_array([[1, None], [], [2, 3]])])
        o.case('chunked.skip', f, [pa.chunked_array([[1, None], [], [2, 3]])], ('CumulativeOptions', {'skip_nulls': True}))
        o.case('empty', f, [A([], pa.int64())])
        o.case('noChunks', f, [pa.chunked_array([], pa.int64())])
        o.case('scalar', f, [S(4)])
        o.case('slice', f, [data['small'][1:4]])
        o.case('decimal', f, [dec(['1.5', '2', None], pa.decimal128(5, 2))])
        o.case('string', f, [A(['a'])])
        o.case('bool', f, [A([True])])
    for f in ('pairwise_diff', 'pairwise_diff_checked'):
        for name, x in data.items():
            o.case(name, f, [x])
        for p in (-3, -1, 0, 2, 3, 10):
            o.case(f'period{p}', f, [data['small']], ('PairwiseOptions', {'period': p}))
        for name, x in (('date', A([1, None, 5], pa.date32())), ('timestamp', A([1, 5, 2], pa.timestamp('ms', 'UTC'))),
                        ('time', A([1, 5, 2], pa.time32('s'))), ('duration', A([1, 5, 2], pa.duration('us'))),
                        ('decimal', dec(['1.5', '2', None, '-3'], pa.decimal128(5, 2))),
                        ('decimal256', dec(['1.5', '2'], pa.decimal256(40, 2))),
                        ('date64', A([86400000, 0], pa.date64()))):
            o.case(name, f, [x])
        o.case('chunked', f, [pa.chunked_array([[1, 4], [], [9]])])
        o.case('empty', f, [A([], pa.int64())])
        o.case('null', f, [pa.nulls(3)])
        o.case('scalar', f, [S(1)])
        o.case('string', f, [A(['a'])])


def nested_cases(o):
    lists = {
        'list': A([[1, 2], None, [], [3, None, 4]]),
        'large_list': A([[1, 2], None, [], [3, None, 4]], pa.large_list(pa.int64())),
        'fixed': A([[1, 2], None, [3, None], [5, 6]], pa.list_(pa.int64(), 2)),
        'list_view': A([[1, 2], None, [], [3, None, 4]], pa.list_view(pa.int64())),
        'nested': A([[[1], [2, 3]], None, [[]], [None, [4]]]),
        'strings': A([['a', 'b'], ['c'], None]),
        'map': A([[(1, 'a'), (2, 'b')], None, [], [(1, 'c')]], pa.map_(pa.int64(), pa.string())),
    }
    for name, x in lists.items():
        for f in ('list_flatten', 'list_parent_indices', 'list_value_length'):
            # PyArrow 26 aborts on list_parent_indices of a map: no expectation.
            if name == 'map' and f == 'list_parent_indices':
                continue
            o.case(name, f, [x])
            o.case(f'{name}.slice', f, [x[1:]])
            o.case(f'{name}.chunked', f, [pa.chunked_array([x[:1], x[1:]])])
        o.case(f'{name}.recursive', 'list_flatten', [x], ('ListFlattenOptions', {'recursive': True}))
        for i in (0, 1, 2, -1):
            o.case(f'{name}.{i}', 'list_element', [x, S(i)])
        o.case(f'{name}.array', 'list_element', [x, A([0, 0, 0, 1])])
        o.case(f'{name}.int8', 'list_element', [x, S(1, pa.int8())])
        o.case(f'{name}.nullIndex', 'list_element', [x, S(None, pa.int64())])
        for start, stop, step, fixed in ((0, 1, 1, None), (1, None, 1, None), (0, 3, 2, None),
                                        (0, 2, 1, True), (1, 5, 1, True), (0, 2, 1, False),
                                        (2, 1, 1, None), (-1, None, 1, None), (0, None, 0, None),
                                        (0, None, 1, True)):
            o.case(f'{name}.{start}.{stop}.{step}.{fixed}', 'list_slice', [x],
                   ('ListSliceOptions', {'start': start, 'stop': stop, 'step': step, 'return_fixed_size_list': fixed}))
    o.case('notList', 'list_flatten', [A([1])])
    o.case('scalar', 'list_value_length', [S([1, 2])])
    o.case('scalar', 'list_element', [S([1, 2]), S(1)])
    o.case('chunked', 'list_element', [pa.chunked_array([lists['list'][:2], lists['list'][2:]]), S(0)])
    o.case('mismatch', 'list_element', [lists['list'], A([0])])
    o.case('float', 'list_element', [lists['list'], S(0.0)])
    s = A([{'a': 1, 'b': {'c': 'x', 'd': [1]}}, None, {'a': None, 'b': None}, {'a': 4, 'b': {'c': None, 'd': None}}])
    for idx in ([0], [1], [1, 0], [1, 1], [], [2], [1, 2], ['a'], ['b', 'c'], ['zz'], [-1]):
        o.case(f'{idx}', 'struct_field', [s], ('StructFieldOptions', {'indices': idx}))
    o.case('slice', 'struct_field', [s[1:]], ('StructFieldOptions', {'indices': [1, 0]}))
    o.case('chunked', 'struct_field', [pa.chunked_array([s[:1], s[1:]])], ('StructFieldOptions', {'indices': [0]}))
    o.case('scalar', 'struct_field', [s[0]], ('StructFieldOptions', {'indices': [1, 0]}))
    o.case('notStruct', 'struct_field', [A([1])], ('StructFieldOptions', {'indices': [0]}))
    o.case('notStruct.empty', 'struct_field', [A([1])], ('StructFieldOptions', {'indices': []}))
    o.case('union', 'struct_field', [pa.UnionArray.from_sparse(A([0, 1], pa.int8()), [A([1, 2]), A(['a', 'b'])])], ('StructFieldOptions', {'indices': [1]}))
    o.case('dense_union', 'struct_field', [pa.UnionArray.from_dense(A([0, 1], pa.int8()), A([0, 0], pa.int32()), [A([1]), A(['b'])])], ('StructFieldOptions', {'indices': [0]}))
    o.case('arrays', 'make_struct', [A([1, None]), A(['a', 'b'])], ('MakeStructOptions', {'field_names': ['x', 'y']}))
    o.case('scalars', 'make_struct', [S(1), S('a')], ('MakeStructOptions', {'field_names': ['x', 'y']}))
    o.case('mixed', 'make_struct', [A([1, None]), S('a')], ('MakeStructOptions', {'field_names': ['x', 'y']}))
    o.case('nullable', 'make_struct', [A([1, 2]), A(['a', 'b'])],
           ('MakeStructOptions', {'field_names': ['x', 'y'], 'field_nullability': [False, True]}))
    o.case('metadata', 'make_struct', [A([1, 2])],
           ('MakeStructOptions', {'field_names': ['x'], 'field_metadata': [{'k': 'v'}]}))
    o.case('noNames', 'make_struct', [A([1, 2])])
    o.case('wrongNames', 'make_struct', [A([1, 2])], ('MakeStructOptions', {'field_names': ['x', 'y']}))
    o.case('none', 'make_struct', [], ('MakeStructOptions', {'field_names': []}))
    o.case('chunked', 'make_struct', [pa.chunked_array([[1], [2]]), A([3, 4])], ('MakeStructOptions', {'field_names': ['x', 'y']}))
    o.case('mismatch', 'make_struct', [A([1, 2]), A([1])], ('MakeStructOptions', {'field_names': ['x', 'y']}))
    m = A([[(1, 'a'), (2, 'b'), (1, 'c')], None, [], [(2, None), (3, 'd')]], pa.map_(pa.int64(), pa.string()))
    for occ in ('first', 'last', 'all'):
        for k in (S(1), S(2), S(9), S(1, pa.int8())):
            o.case(f'{occ}.{k.type}.{k.as_py()}', 'map_lookup', [m], ('MapLookupOptions', {'query_key': k, 'occurrence': occ}))
        o.case(f'{occ}.slice', 'map_lookup', [m[2:]], ('MapLookupOptions', {'query_key': S(2), 'occurrence': occ}))
        o.case(f'{occ}.chunked', 'map_lookup', [pa.chunked_array([m[:1], m[1:]])], ('MapLookupOptions', {'query_key': S(1), 'occurrence': occ}))
        o.case(f'{occ}.scalar', 'map_lookup', [m[0]], ('MapLookupOptions', {'query_key': S(1), 'occurrence': occ}))
    sm = A([[('a', 1)], [('b', 2), ('a', 3)]], pa.map_(pa.string(), pa.int64()))
    o.case('string', 'map_lookup', [sm], ('MapLookupOptions', {'query_key': S('a'), 'occurrence': 'all'}))
    o.case('badOccurrence', 'map_lookup', [m], ('MapLookupOptions', {'query_key': S(1), 'occurrence': 'nope'}))
    o.case('nullKey', 'map_lookup', [m], ('MapLookupOptions', {'query_key': S(None, pa.int64()), 'occurrence': 'first'}))
    o.case('wrongType', 'map_lookup', [m], ('MapLookupOptions', {'query_key': S('a'), 'occurrence': 'first'}))
    o.case('notMap', 'map_lookup', [A([1])], ('MapLookupOptions', {'query_key': S(1), 'occurrence': 'first'}))


def aggregate_cases(o):
    data = {
        'int': A([3, 1, None, 2, 1, 3, 3]),
        'int8': A([3, 1, None, 2, 1, -128, 127], pa.int8()),
        'uint64': A([2**64 - 1, 1, None, 1], pa.uint64()),
        'float': A([1.5, NAN, None, -0.0, 0.0, 1.5, INF]),
        'float32': A([1.5, None, 2.5, 1.5], pa.float32()),
        'decimal': dec(['1.5', None, '2.25', '1.5'], pa.decimal128(5, 2)),
        'decimal256': dec(['1.5', None, '2.25', '1.5'], pa.decimal256(40, 2)),
        'bool': A([True, None, False, True]),
        'empty': A([], pa.int64()),
        'allNull': A([None, None], pa.int64()),
        'long': A([((i * 7919) % 1000) / 7 if i % 13 else None for i in range(300)]),
        'longInt': A([(i * 7919) % 101 - 50 for i in range(250)]),
    }
    for name, x in data.items():
        for f in ('mode', 'quantile', 'tdigest', 'approximate_median', 'skew', 'kurtosis', 'first_last'):
            o.case(name, f, [x])
        o.case(f'{name}.chunked', 'quantile', [pa.chunked_array([x[:2], x[2:]])])
        for n in (0, 2, 10):
            o.case(f'{name}.n{n}', 'mode', [x], ('ModeOptions', {'n': n}))
        for interp in ('linear', 'lower', 'higher', 'nearest', 'midpoint'):
            o.case(f'{name}.{interp}', 'quantile', [x],
                   ('QuantileOptions', {'q': [0.0, 0.1, 0.25, 0.5, 0.75, 0.99, 1.0], 'interpolation': interp}))
        for skip in (True, False):
            for mc in (0, 3, 100):
                kw = {'skip_nulls': skip, 'min_count': mc}
                o.case(f'{name}.skip{skip}.min{mc}', 'mode', [x], ('ModeOptions', kw))
                o.case(f'{name}.skip{skip}.min{mc}', 'quantile', [x], ('QuantileOptions', kw))
                o.case(f'{name}.skip{skip}.min{mc}', 'tdigest', [x], ('TDigestOptions', kw))
                o.case(f'{name}.skip{skip}.min{mc}', 'skew', [x], ('SkewOptions', kw))
                o.case(f'{name}.skip{skip}.min{mc}', 'kurtosis', [x], ('SkewOptions', kw))
                o.case(f'{name}.skip{skip}.min{mc}', 'approximate_median', [x], ('ScalarAggregateOptions', kw))
                o.case(f'{name}.skip{skip}.min{mc}', 'first_last', [x], ('ScalarAggregateOptions', kw))
        for biased in (True, False):
            o.case(f'{name}.biased{biased}', 'skew', [x], ('SkewOptions', {'biased': biased}))
            o.case(f'{name}.biased{biased}', 'kurtosis', [x], ('SkewOptions', {'biased': biased}))
        o.case(f'{name}.q', 'tdigest', [x], ('TDigestOptions', {'q': [0.1, 0.5, 0.9]}))
    big = A([((i * 2654435761) % 100003) / 3 for i in range(3000)])
    for q in (0.001, 0.25, 0.5, 0.9, 0.999):
        o.case(f'big.{q}', 'tdigest', [big], ('TDigestOptions', {'q': q}))
    o.case('big.delta10', 'tdigest', [big], ('TDigestOptions', {'q': [0.1, 0.5], 'delta': 10, 'buffer_size': 50}))
    o.case('big', 'approximate_median', [big])
    o.case('big.chunked', 'tdigest', [pa.chunked_array([big[:1000], big[1000:]])], ('TDigestOptions', {'q': [0.3]}))
    o.case('badQ', 'quantile', [data['int']], ('QuantileOptions', {'q': 1.5}))
    o.case('badInterpolation', 'quantile', [data['int']], ('QuantileOptions', {'interpolation': 'nope'}))
    o.case('negativeN', 'mode', [data['int']], ('ModeOptions', {'n': -1}))
    o.case('chunked', 'mode', [pa.chunked_array([[1, 2], [2, None]])])
    o.case('chunked', 'first_last', [pa.chunked_array([[None, 2], [], [3, None]])])
    o.case('chunked', 'skew', [pa.chunked_array([[1, 2], [2, 9]])])
    o.case('string', 'first_last', [A(['b', None, 'a'])])
    o.case('timestamp', 'first_last', [A([1, None, 3], pa.timestamp('ms'))])
    o.case('scalar', 'mode', [S(3)])
    o.case('scalar', 'quantile', [S(3)])
    o.case('constant', 'skew', [A([2.0, 2.0, 2.0])])
    o.case('constant', 'kurtosis', [A([2.0, 2.0, 2.0])])
    o.case('two', 'kurtosis', [A([1.0, 2.0])], ('SkewOptions', {'biased': False}))
    o.case('three', 'kurtosis', [A([1.0, 2.0, 4.0])], ('SkewOptions', {'biased': False}))
    o.case('three', 'skew', [A([1.0, 2.0, 4.0])], ('SkewOptions', {'biased': False}))
    o.case('none', 'count_all', [])
    o.case('one', 'count_all', [A([1])])
    keys = A(['b', 'a', None, 'c', 'a'])
    vals = A([1, 2, 3, 4, 5])
    for behavior in ('ignore', 'raise'):
        for names in (['a', 'b'], ['b', 'a', 'z'], [], ['a', 'c', 'b']):
            o.case(f'{behavior}.{"".join(names)}', 'pivot_wider', [keys, vals],
                   ('PivotWiderOptions', {'key_names': names, 'unexpected_key_behavior': behavior}))
    o.case('noDuplicates', 'pivot_wider', [A(['a', 'b']), A([1.5, None])], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    o.case('nullValue', 'pivot_wider', [A(['b', 'a']), A([1, None])], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    o.case('binaryKeys', 'pivot_wider', [A([b'a', b'b']), A([1, 2])], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    o.case('intKeys', 'pivot_wider', [A([1, 2]), A([1, 2])], ('PivotWiderOptions', {'key_names': ['1', '2']}))
    o.case('dictKeys', 'pivot_wider', [A(['a', 'b']).dictionary_encode(), A([1, 2])], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    o.case('chunked', 'pivot_wider', [pa.chunked_array([['a'], ['b']]), pa.chunked_array([[1, 2]])], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    o.case('scalars', 'pivot_wider', [S('a'), S(1)], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    o.case('duplicateNames', 'pivot_wider', [A(['a']), A([1])], ('PivotWiderOptions', {'key_names': ['a', 'a']}))
    o.case('badBehavior', 'pivot_wider', [A(['a']), A([1])], ('PivotWiderOptions', {'key_names': ['a'], 'unexpected_key_behavior': 'nope'}))
    o.case('structValues', 'pivot_wider', [A(['a', 'b']), A([{'x': 1}, {'x': 2}])], ('PivotWiderOptions', {'key_names': ['a', 'b']}))
    x = A([3, 1, None, 1])
    for v in (S(1), S(1.0), S(None, pa.int64()), S('a'), S(9), S(1, pa.int8())):
        o.case(f'{v.type}.{v.as_py()}', 'index', [x], ('IndexOptions', {'value': v}))
    o.case('chunked', 'index', [pa.chunked_array([[3], [], [1, None]])], ('IndexOptions', {'value': S(1)}))
    o.case('float.nan', 'index', [A([1.0, NAN])], ('IndexOptions', {'value': S(NAN)}))
    o.case('noOptions', 'index', [x])


def search_and_winsorize_cases(o):
    v = A([1, 1, 3, 5, 8])
    for side in ('left', 'right'):
        o.case(f'int.{side}', 'search_sorted', [v, A([0, 1, 4, 8, 9, None])], ('SearchSortedOptions', {'side': side}))
        o.case(f'scalar.{side}', 'search_sorted', [v, S(3)], ('SearchSortedOptions', {'side': side}))
        o.case(f'nullsFirst.{side}', 'search_sorted', [A([None, None, 2, 3, 3]), A([3, 0, None])], ('SearchSortedOptions', {'side': side}))
        o.case(f'nullsLast.{side}', 'search_sorted', [A([2, 3, 3, None]), A([3, 4])], ('SearchSortedOptions', {'side': side}))
        o.case(f'strings.{side}', 'search_sorted', [A(['a', 'b', 'b', 'd']), A(['b', 'c', ''])], ('SearchSortedOptions', {'side': side}))
        o.case(f'float.{side}', 'search_sorted', [A([-INF, -0.0, 0.0, 1.5, NAN]), A([0.0, NAN, 2.0])], ('SearchSortedOptions', {'side': side}))
        o.case(f'chunked.{side}', 'search_sorted', [pa.chunked_array([[1, 2], [], [2, 5]]), pa.chunked_array([[2], [5, 6]])], ('SearchSortedOptions', {'side': side}))
    o.case('mixed', 'search_sorted', [v, A([1.5])])
    o.case('mixedInt', 'search_sorted', [v, A([3], pa.int8())])
    o.case('nullsMiddle', 'search_sorted', [A([1, None, 2]), A([1])])
    o.case('empty', 'search_sorted', [A([], pa.int64()), A([1])])
    o.case('allNull', 'search_sorted', [A([None, None], pa.int64()), A([1])])
    o.case('badSide', 'search_sorted', [v, A([1])], ('SearchSortedOptions', {'side': 'middle'}))
    o.case('timestamp', 'search_sorted', [A([1, 5], pa.timestamp('s')), A([3], pa.timestamp('s'))])
    o.case('decimal', 'search_sorted', [dec(['1', '2'], pa.decimal128(5, 2)), dec(['1.5'], pa.decimal128(5, 2))])
    x = A([5.0, 1.0, None, 3.0, 9.0, 2.0, 7.0, NAN, 4.0, 6.0, 8.0])
    for lo, hi in ((0.0, 1.0), (0.1, 0.9), (0.2, 0.5), (0.5, 0.5), (0.0, 0.0), (0.6, 0.4), (-0.1, 1.0), (0.0, 1.1)):
        o.case(f'float.{lo}.{hi}', 'winsorize', [x], ('WinsorizeOptions', {'lower_limit': lo, 'upper_limit': hi}))
        o.case(f'int.{lo}.{hi}', 'winsorize', [A([5, 1, None, 3, 9, 2, 7, 4, 6, 8])],
               ('WinsorizeOptions', {'lower_limit': lo, 'upper_limit': hi}))
    o.case('decimal', 'winsorize', [dec(['1', '5', None, '3'], pa.decimal128(5, 2))], ('WinsorizeOptions', {'lower_limit': 0.3, 'upper_limit': 0.7}))
    o.case('chunked', 'winsorize', [pa.chunked_array([[1, 9], [], [5, 3]])], ('WinsorizeOptions', {'lower_limit': 0.3, 'upper_limit': 0.7}))
    o.case('empty', 'winsorize', [A([], pa.float64())], ('WinsorizeOptions', {'lower_limit': 0.3, 'upper_limit': 0.7}))
    o.case('allNull', 'winsorize', [A([None], pa.float64())], ('WinsorizeOptions', {'lower_limit': 0.3, 'upper_limit': 0.7}))
    o.case('noOptions', 'winsorize', [x])


def helper_cases(o):
    x = A([5, None, 1, 3, 1, None, 7])
    t = pa.table({'a': A([2, 1, None, 1, 2]), 'b': A(['x', 'y', 'z', None, 'a'])})
    for f in ('top_k_unstable', 'bottom_k_unstable'):
        for k in (0, 2, 5, 9):
            o.helper(f'array.{k}', f, [x], {'k': k})
        o.helper('chunked', f, [pa.chunked_array([x[:2], x[2:]])], {'k': 3})
        o.helper('table', f, [t], {'k': 2, 'sort_keys': ['a', 'b']})
        o.helper('noKeys', f, [t], {'k': 2})
        o.helper('string', f, [A(['b', None, 'a', 'c'])], {'k': 2})
        o.helper('atStart', f, [t], {'k': 2, 'sort_keys': [('a', 'ascending')], 'null_placements': 'at_start'})
    for name, (v, fill) in {
        'int': (x, 0), 'intScalar': (x, S(9, pa.int8())), 'float': (A([1.5, None]), 2),
        'string': (A(['a', None]), 'z'), 'array': (x, A([0, 1, 2, 3, 4, 5, 6])),
        'chunked': (pa.chunked_array([x[:2], x[2:]]), 0), 'nullFill': (x, None),
        'badFill': (x, 'a'), 'dictionary': (A(['a', None]).dictionary_encode(), 'a'),
        'scalar': (S(None, pa.int64()), 3), 'mismatch': (x, A([1, 2])),
    }.items():
        o.helper(name, 'fill_null', [v], {'fill_value': fill})
    for name, (data, value, start, end) in {
        'basic': (x, 1, None, None), 'start': (x, 1, 3, None), 'end': (x, 1, None, 2),
        'range': (x, 3, 1, 4), 'missing': (x, 42, None, None), 'chunked': (pa.chunked_array([x[:3], x[3:]]), 3, 1, None),
        'nullValue': (x, None, None, None), 'string': (A(['a', 'b']), 'b', None, None),
        'badStart': (x, 1, -1, None), 'emptyRange': (x, 1, 4, 2),
    }.items():
        o.helper(name, 'index', [data], {'value': value, 'start': start, 'end': end})


def main():
    # null_placement in SortOptions and RankOptions is deprecated, still valid.
    warnings.simplefilter('ignore', FutureWarning)
    o = Oracle()
    selection_cases(o)
    cumulative_cases(o)
    nested_cases(o)
    aggregate_cases(o)
    search_and_winsorize_cases(o)
    helper_cases(o)
    table = TypeTable()
    type_rows(table)
    write(OUT, table.document(['take', 'filter']), o.cases)


if __name__ == '__main__':
    main()
