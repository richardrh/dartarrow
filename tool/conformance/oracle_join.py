#!/usr/bin/env python3
"""PyArrow 26 oracle for Table.join and Table.join_asof.

Each case holds the two tables and the arguments as base64 Arrow IPC
streams and JSON, and the result table or error class. Join output order is
unspecified in PyArrow, so the test compares join rows unordered.

    .venv/bin/python tool/conformance/oracle_join.py
"""
import base64
import decimal
import json
import math
import random
import sys
from pathlib import Path

import pyarrow as pa

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402
from expressions import E  # noqa: E402

OUT = Path('test/conformance/fixtures/join_pyarrow.json')
NAN = math.nan
D = decimal.Decimal
JOIN_TYPES = ['left semi', 'right semi', 'left anti', 'right anti', 'inner',
              'left outer', 'right outer', 'full outer']


def stream(table):
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return base64.b64encode(sink.getvalue().to_pybytes()).decode()


def normalized(table):
    """Zeros beneath null slots (their bytes vary with the SIMD level), one
    chunk per column."""
    columns = []
    for column in table.columns:
        array = column.combine_chunks() if column.num_chunks else pa.array([], column.type)
        if array.null_count:
            rows = [i if ok else None for i, ok in enumerate(array.is_valid().to_pylist())]
            array = array.take(pa.array(rows, pa.int64()))
        columns.append(array)
    return pa.Table.from_arrays(columns, schema=table.schema)


CASES = []
TABLES = []


def table_id(table):
    """Index of [table] in TABLES; each table is stored once."""
    encoded = stream(table)
    if encoded not in TABLES:
        TABLES.append(encoded)
    return TABLES.index(encoded)


def case(name, kind, left, right, args):
    try:
        if kind == 'join':
            given = dict(args)
            if 'filter_expression' in given:
                given['filter_expression'] = E(given['filter_expression'])
            result = left.join(right, use_threads=False, **given)
        else:
            result = left.join_asof(right, **args)
        expected = {'value': table_id(normalized(result))}
    except Exception as error:
        expected = {'error': error_class(error)}
    CASES.append({'id': name, 'kind': kind, 'left': table_id(left),
                  'right': table_id(right), 'args': args, 'expected': expected})


def A(values, type=None):
    return pa.array(values, type)


UUID = pa.uuid()

# Key columns: (name, left values, right values); keys overlap partially and
# repeat, with nulls on both sides.
KEYS = [
    ('int8', A([1, 2, None, 3, 2, -4], pa.int8()), A([2, None, 3, 3, 7], pa.int8())),
    ('int64', A([1, 2, None, 3, 2, -4]), A([2, None, 3, 3, 7])),
    ('uint64', A([1, 2**64 - 1, None, 3], pa.uint64()), A([2**64 - 1, None, 3, 9], pa.uint64())),
    ('float64', A([1.5, NAN, None, 0.0, -0.0, 2.0]), A([NAN, -0.0, None, 0.0, 1.5, 3.0])),
    ('float32', A([1.5, NAN, None, 0.0, -0.0], pa.float32()), A([NAN, -0.0, 0.0, 1.5], pa.float32())),
    ('float16', A([1.5, NAN, None, 0.0, -0.0]).cast(pa.float16()), A([NAN, -0.0, 1.5]).cast(pa.float16())),
    ('bool', A([True, None, False, True]), A([None, True, True])),
    ('string', A(['a', 'é', None, 'b', 'a']), A(['b', None, 'é', 'c', 'b'])),
    ('large_string', A(['a', None, 'b'], pa.large_string()), A(['b', 'c', None], pa.large_string())),
    ('binary', A([b'a', b'\x00', None]), A([b'\x00', b'z', None])),
    ('large_binary', A([b'a', None, b'b'], pa.large_binary()), A([b'b', None], pa.large_binary())),
    ('fixed_size_binary', A([b'ab', None, b'cd'], pa.binary(2)), A([b'cd', b'ab', None], pa.binary(2))),
    ('decimal128', A([D('1.5'), None, D('-2.0')], pa.decimal128(5, 1)), A([D('-2.0'), D('9.9'), None], pa.decimal128(5, 1))),
    ('decimal32', A([D('1.5'), None, D('-2.0')], pa.decimal32(5, 1)), A([D('-2.0'), D('9.9'), None], pa.decimal32(5, 1))),
    ('decimal64', A([D('1.5'), None], pa.decimal64(12, 1)), A([D('1.5'), D('3.0')], pa.decimal64(12, 1))),
    ('decimal256', A([D('1.5'), None], pa.decimal256(50, 1)), A([D('1.5'), D('3.0')], pa.decimal256(50, 1))),
    ('date32', A([1, 2, None], pa.int32()).cast(pa.date32()), A([2, 5, None], pa.int32()).cast(pa.date32())),
    ('date64', A([0, 86400000, None], pa.date64()), A([86400000, None], pa.date64())),
    ('timestamp', A([1, 2, None], pa.timestamp('ms', 'UTC')), A([2, 3], pa.timestamp('ms', 'UTC'))),
    ('time32', A([1, 2, None], pa.time32('s')), A([2, 3], pa.time32('s'))),
    ('time64', A([1, 2, None], pa.time64('ns')), A([2, 3], pa.time64('ns'))),
    ('duration', A([1, 2, None], pa.duration('s')), A([2, 3], pa.duration('s'))),
    ('interval', A([(1, 2, 3), None, (0, 0, 1)], pa.month_day_nano_interval()), A([(0, 0, 1), (1, 2, 3)], pa.month_day_nano_interval())),
    ('dictionary', A(['a', 'b', None, 'a']).dictionary_encode(), A(['b', 'c', 'a', None]).dictionary_encode()),
    ('dictionary_int', A([1, 2, None]).dictionary_encode(), A([2, 5, 2]).dictionary_encode()),
    ('uuid', pa.ExtensionArray.from_storage(UUID, A([b'0' * 16, None, b'1' * 16], pa.binary(16))),
     pa.ExtensionArray.from_storage(UUID, A([b'1' * 16, b'2' * 16], pa.binary(16)))),
]

PAYLOADS = [
    A([1, None, 3], pa.int16()), A([1.5, None, NAN]), A([True, None, False]),
    A(['x', None, 'yy']), A([b'x', None, b''], pa.large_binary()),
    A([D('1.25'), None, D('3')], pa.decimal128(6, 2)), A([1, None, 5], pa.timestamp('s')),
    A(['p', None, 'q']).dictionary_encode(), A([(1, 2, 3), None, (0, 0, 0)], pa.month_day_nano_interval()),
    A([b'ab', None, b'cd'], pa.binary(2)),
    pa.ExtensionArray.from_storage(UUID, A([b'0' * 16, None, b'1' * 16], pa.binary(16))),
]

# PyArrow refuses these payloads; this package takes them (see the test).
NESTED = [
    ('null', pa.nulls(3)), ('list', A([[1], None, [2, 3]])),
    ('struct', A([{'a': 1}, None, {'a': 2}])), ('string_view', A(['a', None, 'b'], pa.string_view())),
    ('map', A([[('a', 1)], None, []], pa.map_(pa.string(), pa.int64()))),
    ('fixed_size_list', A([[1, 2], None, [3, 4]], pa.list_(pa.int64(), 2))),
]


def tables(left_key, right_key):
    n, m = len(left_key), len(right_key)
    left = pa.table({'k': left_key, 'a': A(list(range(n))), 's': A([f'l{i}' for i in range(n)])})
    right = pa.table({'k': right_key, 'b': A(list(range(100, 100 + m))), 's': A([f'r{i}' for i in range(m)])})
    return left, right


def key_cases():
    for name, lk, rk in KEYS:
        left, right = tables(lk, rk)
        for join_type in JOIN_TYPES:
            for coalesce in (True, False):
                case(f'key.{name}.{join_type}.{coalesce}', 'join', left, right,
                     {'keys': 'k', 'join_type': join_type, 'coalesce_keys': coalesce,
                      'right_suffix': '_r'})
    # Dictionary keys against plain ones and against other dictionaries.
    d = A(['a', 'b', None]).dictionary_encode()
    s = A(['b', 'z', 'a'])
    d8 = pa.DictionaryArray.from_arrays(A([0, 1], pa.int8()), A(['b', 'c']))
    for lname, lk, rname, rk in [('dict', d, 'string', s), ('string', s, 'dict', d),
                                 ('dict', d, 'dict8', d8), ('dict_int', A([1, 2]).dictionary_encode(), 'int', A([2, 3])),
                                 ('dict_int8', A([1, 2], pa.int8()).dictionary_encode(), 'int', A([2, 3])),
                                 ('string', s, 'large_string', A(['a'], pa.large_string())),
                                 ('int32', A([1], pa.int32()), 'int64', A([1])),
                                 ('timestamp_s', A([1], pa.timestamp('s')), 'timestamp_ms', A([1], pa.timestamp('ms'))),
                                 ('decimal32', A([D(1)], pa.decimal32(5, 1)), 'decimal128', A([D(1)], pa.decimal128(5, 1))),
                                 ('binary', A([b'a']), 'string', A(['a'])),
                                 ('uuid', pa.ExtensionArray.from_storage(UUID, A([b'0' * 16], pa.binary(16))),
                                  'fixed_size_binary', A([b'0' * 16], pa.binary(16)))]:
        left, right = tables(lk, rk)
        for join_type in ('inner', 'left outer', 'right outer', 'full outer'):
            case(f'mixed.{lname}.{rname}.{join_type}', 'join', left, right,
                 {'keys': 'k', 'join_type': join_type, 'right_suffix': '_r'})
    for name, values in [('null', pa.nulls(2)), ('list', A([[1], [2]])), ('struct', A([{'a': 1}, {'a': 2}])),
                         ('string_view', A(['a', 'b'], pa.string_view())),
                         ('run_end_encoded', pa.RunEndEncodedArray.from_arrays([2], [1]))]:
        left, right = tables(values, values)
        case(f'badKey.{name}', 'join', left, right, {'keys': 'k', 'join_type': 'inner'})


def reversed_(values):
    return pa.concat_arrays([values[2:], values[:2]])


def payload_cases():
    left = pa.table({'k': A([1, 2, None])})
    right = pa.table({'k': A([2, 3, 2])})
    for i, values in enumerate(PAYLOADS):
        for join_type in JOIN_TYPES:
            case(f'payload.{values.type}.{join_type}', 'join', left.append_column('p', values),
                 right.append_column('q', reversed_(values)), {'keys': 'k', 'join_type': join_type})
    for name, values in NESTED:
        for join_type in ('inner', 'full outer', 'left semi'):
            case(f'nested.{name}.{join_type}', 'join', left.append_column('p', values),
                 right.append_column('q', reversed_(values)), {'keys': 'k', 'join_type': join_type})


def naming_cases():
    left = pa.table({'k': [1, 2, 3], 'y': [1, 2, 9], 'x': [5, 6, 7], 'a': [3, 4, 5]})
    right = pa.table({'k': [2, 3, 4], 'y': [5, 6, 2], 'x': [7, 8, 9], 'b': [7, 8, 0]})
    for join_type in JOIN_TYPES:
        for coalesce in (True, False):
            for ls, rs in [(None, None), ('_l', None), (None, '_r'), ('_l', '_r'), ('_s', '_s')]:
                for keys, right_keys in [('k', None), (['k', 'x'], None), ('k', 'y'),
                                         (['y', 'k'], ['k', 'y'])]:
                    args = {'keys': keys, 'join_type': join_type, 'coalesce_keys': coalesce}
                    if right_keys is not None:
                        args['right_keys'] = right_keys
                    if ls:
                        args['left_suffix'] = ls
                    if rs:
                        args['right_suffix'] = rs
                    case(f'names.{join_type}.{coalesce}.{ls}.{rs}.{keys}.{right_keys}', 'join',
                         left, right, args)
    dup = pa.table([[1], [2], [3]], names=['k', 'a', 'a'])
    other = pa.table([[1], [2]], names=['k', 'b'])
    for join_type in ('inner', 'left semi', 'right semi', 'full outer'):
        for coalesce in (True, False):
            case(f'duplicate.{join_type}.{coalesce}', 'join', dup, other,
                 {'keys': 'k', 'join_type': join_type, 'coalesce_keys': coalesce})
            case(f'duplicateRight.{join_type}.{coalesce}', 'join', other, dup,
                 {'keys': 'k', 'join_type': join_type, 'coalesce_keys': coalesce})
    case('duplicateKey', 'join', pa.table([[1], [1]], names=['k', 'k']), other, {'keys': 'k'})
    case('badJoinType', 'join', left, right, {'keys': 'k', 'join_type': 'cross'})
    case('missingLeft', 'join', left, right, {'keys': 'z'})
    case('missingRight', 'join', left, right, {'keys': 'a'})
    case('sizeMismatch', 'join', left, right, {'keys': ['k', 'x'], 'right_keys': ['k']})
    case('emptyKeys', 'join', left, right, {'keys': []})
    case('emptyLeft', 'join', left[:0], right, {'keys': 'k', 'join_type': 'full outer'})
    case('emptyRight', 'join', left, right[:0], {'keys': 'k', 'join_type': 'full outer'})
    case('emptyBoth', 'join', left[:0], right[:0], {'keys': 'k', 'join_type': 'inner'})
    case('chunked', 'join', pa.concat_tables([left[:1], left[1:]]),
         pa.concat_tables([right[:2], right[2:2], right[2:]]), {'keys': 'k', 'join_type': 'full outer'})
    case('sliced', 'join', left[1:], right[:2], {'keys': 'k', 'join_type': 'full outer'})


def random_cases():
    rng = random.Random(7)
    for i in range(24):
        n, m = rng.randint(0, 60), rng.randint(0, 40)
        width = rng.choice([3, 8, 30])

        def keys(count):
            return [None if rng.random() < 0.1 else rng.randrange(width) for _ in range(count)]

        left = pa.table({'k': A(keys(n)), 'j': A([rng.choice(['a', 'b', None]) for _ in range(n)]),
                         'v': A([rng.random() for _ in range(n)])})
        right = pa.table({'k': A(keys(m)), 'j': A([rng.choice(['a', 'b', 'c']) for _ in range(m)]),
                          'w': A([rng.randrange(1000) for _ in range(m)])})
        join_type = JOIN_TYPES[i % len(JOIN_TYPES)]
        keys_arg = ['k', 'j'] if i % 3 == 0 else 'k'
        case(f'random.{i}', 'join', left, right,
             {'keys': keys_arg, 'join_type': join_type, 'coalesce_keys': i % 2 == 0,
              'left_suffix': '_l', 'right_suffix': '_r'})


def asof_cases():
    left = pa.table({'t': [1, 3, 5, 7, 9], 'g': ['a', 'a', 'b', 'b', 'a'], 'x': [10, 20, 30, 40, 50]})
    right = pa.table({'t': [0, 2, 3, 6, 8], 'g': ['a', 'b', 'a', 'b', 'a'], 'y': [1, 2, 3, 4, 5]})
    for tol in (0, 1, 2, 10, -1, -2, -10):
        case(f'asof.tol{tol}', 'asof', left, right, {'on': 't', 'by': 'g', 'tolerance': tol})
        case(f'asof.noBy.tol{tol}', 'asof', left.drop(['g']), right.drop(['g']),
             {'on': 't', 'by': [], 'tolerance': tol})
    dups = pa.table({'t': [1, 1, 3, 3], 'y': [1, 2, 3, 4]})
    for tol in (5, 0, -5):
        case(f'asof.duplicates.tol{tol}', 'asof', left.drop(['g']), dups, {'on': 't', 'by': [], 'tolerance': tol})
    renamed = right.rename_columns(['u', 'h', 'y'])
    case('asof.rightOn', 'asof', left, renamed, {'on': 't', 'by': 'g', 'tolerance': 2, 'right_on': 'u', 'right_by': 'h'})
    case('asof.collision', 'asof', left, right, {'on': 't', 'by': [], 'tolerance': 2})
    case('asof.unsortedLeft', 'asof', pa.table({'t': [3, 1, 4], 'x': [1, 2, 3]}), right.drop(['g']),
         {'on': 't', 'by': [], 'tolerance': 2})
    case('asof.unsortedRight', 'asof', left.drop(['g']), pa.table({'t': [3, 1, 4], 'y': [1, 2, 3]}),
         {'on': 't', 'by': [], 'tolerance': 2})
    case('asof.missingBy', 'asof', left, right, {'on': 't', 'by': 'zz', 'tolerance': 2})
    case('asof.onMismatch', 'asof', left.drop(['g']), pa.table({'t': A([1], pa.int32()), 'y': [1]}),
         {'on': 't', 'by': [], 'tolerance': 2})
    case('asof.byMismatch', 'asof', left, pa.table({'t': [1], 'g': [1], 'y': [1]}), {'on': 't', 'by': 'g', 'tolerance': 2})
    case('asof.multiBy', 'asof',
         pa.table({'t': [1, 3, 4], 'g': ['a', 'b', 'a'], 'h': [1, 1, 2], 'x': [1, 2, 3]}),
         pa.table({'t': [0, 1, 2, 3], 'g': ['a', 'b', 'a', 'b'], 'h': [1, 1, 2, 1], 'y': [5, 6, 7, 8]}),
         {'on': 't', 'by': ['g', 'h'], 'tolerance': -5})
    case('asof.byNull', 'asof', pa.table({'t': [1, 3], 'g': ['a', None], 'x': [1, 2]}),
         pa.table({'t': [0, 1], 'g': [None, 'a'], 'y': [5, 6]}), {'on': 't', 'by': 'g', 'tolerance': -5})
    case('asof.emptyRight', 'asof', left, right[:0], {'on': 't', 'by': 'g', 'tolerance': -5})
    case('asof.emptyLeft', 'asof', left[:0], right, {'on': 't', 'by': 'g', 'tolerance': -5})
    case('asof.unsigned', 'asof', pa.table({'t': A([1, 2**64 - 1], pa.uint64()), 'x': [1, 2]}),
         pa.table({'t': A([0, 2**63], pa.uint64()), 'y': [1, 2]}), {'on': 't', 'by': [], 'tolerance': -2**63 + 1})
    case('asof.minTolerance', 'asof', pa.table({'t': [0, 2**63 - 1], 'x': [1, 2]}),
         pa.table({'t': [0, 1], 'y': [1, 2]}), {'on': 't', 'by': [], 'tolerance': -2**63})
    case('asof.chunked', 'asof', pa.concat_tables([left[:2], left[2:]]), pa.concat_tables([right[:1], right[1:]]),
         {'on': 't', 'by': 'g', 'tolerance': -3})
    on_types = [pa.int8(), pa.uint16(), pa.int32(), pa.uint64(), pa.date32(), pa.date64(), pa.time32('s'),
                pa.time64('us'), pa.timestamp('s', 'UTC'), pa.float64(), pa.float16(), pa.duration('s'),
                pa.string(), pa.bool_(), pa.decimal128(20, 0)]
    for ty in on_types:
        def cast(values):
            ints = A(values, pa.int32() if ty in (pa.date32(), pa.time32('s')) else pa.int64())
            if ty == pa.string():
                return A([str(v) for v in values])
            if ty == pa.bool_():
                return A([v > 1 for v in values])
            if ty in (pa.date32(), pa.date64(), pa.time32('s'), pa.time64('us'), pa.duration('s')) or \
                    isinstance(ty, pa.TimestampType):
                return ints.view(ty)
            return ints.cast(ty)
        lt, rt = cast([1, 3, 5]), cast([0, 3, 4])
        case(f'asof.on.{ty}', 'asof', pa.table({'t': lt, 'x': [1, 2, 3]}),
             pa.table({'t': rt, 'y': [7, 8, 9]}), {'on': 't', 'by': [], 'tolerance': -1})
        case(f'asof.by.{ty}', 'asof', pa.table({'t': [1, 3, 5], 'g': lt, 'x': [1, 2, 3]}),
             pa.table({'t': [0, 3, 4], 'g': rt, 'y': [7, 8, 9]}), {'on': 't', 'by': 'g', 'tolerance': -10})
        case(f'asof.data.{ty}', 'asof', pa.table({'t': [1, 3, 5], 'x': lt}),
             pa.table({'t': [0, 3, 4], 'y': rt}), {'on': 't', 'by': [], 'tolerance': -1})
    for name, values in [('float32', A([1, None, 2], pa.float32())), ('large_string', A(['a', None, 'b'], pa.large_string())),
                         ('binary', A([b'a', None, b'b'])), ('dictionary', A(['a', None, 'b']).dictionary_encode()),
                         ('null', pa.nulls(3)), ('list', A([[1], None, []])), ('fixed_size_binary', A([b'a', None, b'b'], pa.binary(1)))]:
        case(f'asof.payload.{name}', 'asof', pa.table({'t': [1, 3, 5], 'x': [1, 2, 3]}),
             pa.table({'t': [0, 3, 4], 'y': values}), {'on': 't', 'by': [], 'tolerance': -1})
    rng = random.Random(11)
    for i in range(8):
        n, m = rng.randint(0, 50), rng.randint(0, 50)
        lt, rt = sorted(rng.randrange(100) for _ in range(n)), sorted(rng.randrange(100) for _ in range(m))
        case(f'asof.random.{i}', 'asof',
             pa.table({'t': lt, 'g': [rng.choice('ab') for _ in range(n)], 'x': list(range(n))}),
             pa.table({'t': rt, 'g': [rng.choice('abc') for _ in range(m)], 'y': list(range(m))}),
             {'on': 't', 'by': 'g', 'tolerance': rng.choice([-20, -3, 0, 3, 20])})


def filter_cases():
    left = pa.table({'k': [1, 1, 2, 3, None], 'a': [1, 2, 3, 4, 5]})
    right = pa.table({'q': [1, 1, 2, 4, None], 'b': [1, 5, 9, 0, 7], 's': ['x', 'y', None, 'x', 'x']})
    a, b, k, q, s = (['field', n] for n in 'abkqs')
    filters = {
        'greater': ['>', b, a], 'left': ['>', a, ['scalar', 1]], 'right': ['==', s, ['scalar', 'y']],
        'keys': ['&', ['==', k, q], ['>', b, ['scalar', 1]]], 'true': ['scalar', True], 'false': ['scalar', False],
        'null': ['>', b, ['scalar', None]], 'isnull': ['is_null', s, False], 'computed': ['==', ['+', a, b], ['scalar', 7]],
        'missing': ['>', ['field', 'zz'], ['scalar', 1]], 'number': a, 'nulltype': ['scalar', None],
    }
    for name, tree in filters.items():
        for join_type in JOIN_TYPES:
            for coalesce in (True, False):
                case(f'filter.{name}.{join_type}.{coalesce}', 'join', left, right,
                     {'keys': 'k', 'right_keys': 'q', 'join_type': join_type, 'coalesce_keys': coalesce, 'filter_expression': tree})
    same = pa.table({'k': [1, 2], 'a': [0, 9]})
    for name, tree in {'ambiguous': ['>', a, ['scalar', 1]], 'key': ['>', k, ['scalar', 1]], 'suffixed': ['>', ['field', 'a_r'], ['scalar', 1]]}.items():
        case(f'filter.{name}', 'join', left, same, {'keys': 'k', 'right_suffix': '_r', 'filter_expression': tree})


def main():
    key_cases()
    payload_cases()
    naming_cases()
    random_cases()
    asof_cases()
    filter_cases()
    rows = ',\n'.join(json.dumps(c) for c in CASES)
    tables = ',\n'.join(json.dumps(t) for t in TABLES)
    OUT.write_text('{"tables": [\n' + tables + '\n],\n"cases": [\n' + rows + '\n]}\n')
    print(f'{OUT}: {len(CASES)} cases')


if __name__ == '__main__':
    main()
