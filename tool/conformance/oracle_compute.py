#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.compute and Table.group_by.

`types` tabulates the result type (or error class) of every function over
every combination of input types, on one-row all-null arrays. `cases` holds
values: arguments and results travel as base64 Arrow IPC streams, whose
reader is verified separately (arrow_ipc_interop.py).

    .venv/bin/python tool/conformance/oracle_compute.py
"""
import base64
import decimal
import json
import math
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

OUT = Path('test/conformance/fixtures/compute_pyarrow.json')
NAN, INF = math.nan, math.inf
D = decimal.Decimal

BINARY = ['add', 'subtract', 'multiply', 'divide', 'equal', 'less']
LOGIC = ['and_', 'and_kleene', 'or_', 'or_kleene', 'xor', 'and_not', 'and_not_kleene']
COMPARE = ['equal', 'not_equal', 'less', 'less_equal', 'greater', 'greater_equal']
UNARY = ['negate', 'negate_checked', 'abs', 'abs_checked', 'sign', 'invert',
         'is_null', 'is_valid', 'is_nan']
AGGREGATE = ['sum', 'product', 'mean', 'min', 'max', 'min_max', 'count',
             'count_distinct', 'any', 'all', 'variance', 'stddev', 'first', 'last']
GROUPED = AGGREGATE + ['list', 'distinct', 'one']

TYPES = [
    pa.null(), pa.bool_(),
    pa.int8(), pa.int16(), pa.int32(), pa.int64(),
    pa.uint8(), pa.uint16(), pa.uint32(), pa.uint64(),
    pa.float16(), pa.float32(), pa.float64(),
    pa.decimal32(5, 2), pa.decimal64(12, 3), pa.decimal128(5, 2),
    pa.decimal128(7, 3), pa.decimal128(38, 10), pa.decimal128(4, -2),
    pa.decimal256(50, 5),
    pa.date32(), pa.date64(), pa.time32('s'), pa.time32('ms'),
    pa.time64('us'), pa.time64('ns'), pa.timestamp('s'), pa.timestamp('ms'),
    pa.timestamp('ns'), pa.timestamp('s', 'UTC'),
    pa.timestamp('ms', 'Europe/Paris'), pa.duration('s'), pa.duration('ms'),
    pa.duration('ns'), pa.month_day_nano_interval(),
    pa.string(), pa.large_string(), pa.string_view(), pa.binary(),
    pa.large_binary(), pa.binary(2), pa.binary_view(),
    pa.dictionary(pa.int8(), pa.string()), pa.dictionary(pa.int8(), pa.int32()),
    pa.list_(pa.int8()), pa.struct([('a', pa.int8())]),
    pa.run_end_encoded(pa.int32(), pa.int64()), pa.uuid(),
]


def stream(value):
    """[kind, base64 IPC stream] of an Array, ChunkedArray, Scalar or Table."""
    if isinstance(value, pa.Table):
        kind, table = 'table', value
    elif isinstance(value, pa.ChunkedArray):
        kind, table = 'chunked', pa.table([value], names=['c'])
    elif isinstance(value, pa.Scalar):
        kind, table = 'scalar', pa.table([pa.array([value], value.type)], names=['c'])
    else:
        kind, table = 'array', pa.table([value], names=['c'])
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return [kind, base64.b64encode(sink.getvalue().to_pybytes()).decode()]


def normalized(value):
    """`value` with zeros beneath null slots, whose bytes depend on the
    SIMD level PyArrow picks for the CPU (see ARROW_USER_SIMD_LEVEL)."""
    if isinstance(value, pa.Table):
        columns = [normalized(c) for c in value.columns]
        return pa.Table.from_arrays(columns, schema=value.schema)
    if isinstance(value, pa.ChunkedArray):
        return pa.chunked_array([normalized(c) for c in value.chunks], value.type)
    if isinstance(value, pa.Array) and value.null_count:
        rows = [i if ok else None for i, ok in enumerate(value.is_valid().to_pylist())]
        return value.take(pa.array(rows, pa.int64()))
    return value


def attempt(call):
    try:
        return call()
    except Exception as error:
        return {'error': error_class(error)}


def result_type(call):
    result = attempt(lambda: str(call().type))
    return result['error'] if isinstance(result, dict) else result


def type_tables():
    rows = [pa.nulls(1, t) for t in TYPES]
    schema = pa.schema([(str(i), t) for i, t in enumerate(TYPES)])
    names = []

    def compact(results):
        for r in results:
            if r not in names:
                names.append(r)
        return [names.index(r) for r in results]

    binary = {f: [compact([result_type(lambda: getattr(pc, f)(x, y)) for y in rows])
                  for x in rows] for f in BINARY}
    unary = {f: compact([result_type(lambda: getattr(pc, f)(x)) for x in rows])
             for f in UNARY + AGGREGATE}
    # PyArrow 26 segfaults on `distinct` of a null column: no expectation.
    grouped = {f: compact([
        'crash' if f == 'distinct' and x.type == pa.null() else result_type(
            lambda: pa.table({'k': [1], 'v': x}).group_by('k', use_threads=False).aggregate([('v', f)]).column(1))
        for x in rows]) for f in GROUPED}
    return {'schema': stream(schema.empty_table())[1], 'results': names,
            'binary': binary, 'unary': unary, 'grouped': grouped}


CASES = []


def case(name, fn, args, options=None, suffix=''):
    options = options or {}
    result = attempt(lambda: getattr(pc, fn)(*args, **options))
    if isinstance(result, pa.ChunkedArray):
        result = {'value': stream(normalized(result)), 'chunks': [len(c) for c in result.chunks]}
    elif not isinstance(result, dict):
        result = {'value': stream(normalized(result))}
    CASES.append({'id': f'{fn}.{name}', 'fn': fn, 'options': options,
                  'args': [stream(a) for a in args], 'expected': result})


def A(values, type=None):
    return pa.array(values, type)


def value_cases():
    ints = {t: A([None, 0, 1, -1 if s else 1, 7, lo, hi], t) for t, s, lo, hi in [
        (pa.int8(), 1, -128, 127), (pa.uint8(), 0, 0, 255),
        (pa.int32(), 1, -2**31, 2**31 - 1), (pa.uint32(), 0, 0, 2**32 - 1),
        (pa.int64(), 1, -2**63, 2**63 - 1), (pa.uint64(), 0, 0, 2**64 - 1)]}
    for t, x in ints.items():
        for by in (0, 1, 2, 3) + ((-1, -3) if pa.types.is_signed_integer(t) else ()):
            s = pa.scalar(by, t)
            for f in ('add', 'subtract', 'multiply', 'divide'):
                case(f'{t}.{by}', f, [x, s])
                case(f'{t}.{by}.swapped', f, [s, x])
                for i in range(len(x)):
                    case(f'{t}.{by}.{i}', f + '_checked', [x[i], s])
                    case(f'{t}.{by}.{i}.swapped', f + '_checked', [s, x[i]])
        for f in ('negate', 'abs', 'sign'):
            case(str(t), f, [x])
        for i in range(len(x)):
            case(f'{t}.{i}', 'negate_checked', [x[i]])
            case(f'{t}.{i}', 'abs_checked', [x[i]])
        case(f'{t}.square', 'multiply', [x, x])
        for f in ('sum', 'product', 'mean', 'min_max', 'variance', 'count_distinct'):
            case(str(t), f, [x])
        for f in COMPARE:
            case(str(t), f, [x, pa.scalar(1, t)])
    case('int64.uint64', 'add', [A([1]), A([2], pa.uint64())])
    case('int64.uint64.big', 'add', [A([1]), A([2**63], pa.uint64())])
    case('int64.uint64.big', 'equal', [A([1]), A([2**63], pa.uint64())])
    case('int64.float32.inexact', 'add', [A([2**24 + 1]), A([1.0], pa.float32())])
    case('int64.float64.inexact', 'less', [A([2**53 + 1]), A([1.0])])

    for t in (pa.float32(), pa.float64()):
        x = A([0.0, -0.0, 1.5, -2.25, 0.1, NAN, INF, -INF, None], t)
        y = A([0.0, 1.0, -0.0, 3.0, 0.2, 1.0, INF, 2.0, 1.0], t)
        for f in ('add', 'subtract', 'multiply', 'divide'):
            case(str(t), f, [x, y])
            case(f'{t}.zero', f + '_checked', [A([1.0], t), pa.scalar(0.0, t)])
            case(str(t), f + '_checked', [A([1.0, None], t), pa.scalar(4.0, t)])
        for f in COMPARE:
            case(str(t), f, [x, y])
            case(f'{t}.nan', f, [x, pa.scalar(NAN, t)])
        for f in ('negate', 'abs', 'sign', 'is_nan', 'is_null'):
            case(str(t), f, [x])
        case(f'{t}.nan_is_null', 'is_null', [x], {'nan_is_null': True})
        for f in ('sum', 'mean', 'product', 'min_max', 'count_distinct'):
            case(str(t), f, [x])
        z = A([None if i % 11 == 3 else math.sin(i) * 10 ** (i % 7) for i in range(700)], t)
        for f in ('sum', 'mean', 'min', 'max', 'variance', 'stddev'):
            case(f'{t}.long', f, [z])
            case(f'{t}.long.slice', f, [z[5:404]])
            case(f'{t}.long.chunked', f, [pa.chunked_array([z[:100], z[100:101], z[101:]])])
        case(f'{t}.allNan', 'min_max', [A([NAN, None], t)])

    d = lambda values, t: A([None if v is None else D(v) for v in values], t)
    dx = d(['1.50', '-2.25', None, '999.99', '0.01'], pa.decimal128(5, 2))
    dy = d(['3.000', '0.007', '1.000', '-1234.567', '7.000'], pa.decimal128(7, 3))
    for f in ('add', 'subtract', 'multiply', 'divide') + tuple(COMPARE):
        case('decimal', f, [dx, dy])
        case('decimal.swapped', f, [dy, dx])
        case('decimal.int', f, [dx, A([1, 2, 3, 4, 5], pa.int32())])
        case('decimal.double', f, [dx, A([1.5, 2, 3, 4, 5])])
        case('decimal.256', f, [dx, d(['1.5'] * 5, pa.decimal256(50, 5))])
        case('decimal.negativeScale', f, [dx, d(['100'] * 5, pa.decimal128(4, -2))])
    for v in ('0.00', '-1.00'):
        case(f'decimal.{v}', 'divide', [dx, d([v], pa.decimal128(5, 2))[0]])
    for f in ('sum', 'product', 'mean', 'min_max', 'variance', 'stddev', 'negate', 'abs', 'sign'):
        case('decimal', f, [dx])
        case('decimal.allNull', f, [pa.nulls(2, dx.type)])

    ts = pa.timestamp
    times = [
        ('ts.ts', A([10, None, 5], ts('s')), A([9500, 1, 7000], ts('ms'))),
        ('ts.date', A([10**6, 5, None], ts('s')), A([3, 4, 5], pa.date32())),
        ('date.date', A([10, None, -5], pa.date32()), A([3, 4, 5], pa.date32())),
        ('date64.date32', A([86400000, None], pa.date64()), A([3, 4], pa.date32())),
        ('ts.dur', A([10, None, 5], ts('s')), A([1500, 1, -7000], pa.duration('ms'))),
        ('dur.ts', A([1500, 1, -7000], pa.duration('ms')), A([10, None, 5], ts('s'))),
        ('zoned.dur', A([10, None], ts('s', 'Europe/Paris')), A([1, 2], pa.duration('s'))),
        ('zoned.zoned', A([10], ts('s', 'Europe/Paris')), A([7], ts('ms', 'UTC'))),
        ('dur.dur', A([10, None, 7], pa.duration('s')), A([1500, 1, 7000], pa.duration('ms'))),
        ('dur.int', A([10, None, 7], pa.duration('s')), A([3, 1, -2], pa.int32())),
        ('int.dur', A([3, 1, -2]), A([10, None, 7], pa.duration('s'))),
        ('dur.zero', A([10], pa.duration('s')), A([0])),
        ('dur.durZero', A([10], pa.duration('s')), A([0], pa.duration('s'))),
        ('time.time', A([10, None], pa.time32('s')), A([9500, 1], pa.time32('ms'))),
        ('time.dur', A([10, None], pa.time32('s')), A([5, 1], pa.duration('s'))),
        ('time.durOut', A([10], pa.time32('s')), A([-11], pa.duration('s'))),
        ('time64.dur', A([10, None], pa.time64('us')), A([5, 1], pa.duration('ns'))),
        ('date.dur', A([10], pa.date32()), A([5], pa.duration('s'))),
        ('date64.dur', A([86400000], pa.date64()), A([5], pa.duration('ms'))),
        ('ts.overflow', A([2**62], ts('s')), A([1], ts('ms'))),
    ]
    for name, x, y in times:
        for f in ('add', 'subtract', 'multiply', 'divide', 'equal', 'less',
                  'add_checked', 'subtract_checked', 'divide_checked'):
            case(name, f, [x, y])
    for t in (pa.date32(), pa.timestamp('ns', 'UTC'), pa.duration('ms'), pa.time32('s')):
        x = A([3, None, 1, 3], t)
        for f in ('min_max', 'sum', 'mean', 'count_distinct', 'first', 'last', 'negate', 'abs', 'sign'):
            case(str(t), f, [x])

    words = ['b', None, '', 'é', '\U0001f600', 'ab', '\uffee']
    for t in (pa.string(), pa.large_string()):
        x = A(words, t)
        for f in COMPARE:
            case(str(t), f, [x, A(list(reversed(words)))])
            case(f'{t}.scalar', f, [x, pa.scalar('b')])
        for f in ('min_max', 'first', 'last', 'count_distinct', 'count'):
            case(str(t), f, [x])
    raw = A([b'ab', None, b'b\x00', b'\xff'])
    for f in COMPARE:
        case('binary', f, [raw, A([b'ab', b'a', b'b', b'\xff\x00'])])
        case('binary.fixed', f, [raw[:3], A([b'ab', b'aa', b'b\x00'], pa.binary(2))])
        case('dictionary', f, [A(['a', 'b', None]).dictionary_encode(), pa.scalar('b')])
        case('bool', f, [A([True, False, None, True]), A([False, False, True, True])])
    three = A([True, True, True, False, False, False, None, None, None])
    other = A([True, False, None] * 3)
    for f in LOGIC:
        case('table', f, [three, other])
        case('scalarNull', f, [three, pa.scalar(None, pa.bool_())])
        case('scalarTrue', f, [pa.scalar(True), three])
    case('bool', 'invert', [three])
    for f in ('any', 'all', 'sum', 'mean', 'product', 'min_max', 'count_distinct', 'first', 'last',
              'variance'):
        case('bool', f, [three])

    x = A([None, 3, 1, None, 3])
    for f in AGGREGATE:
        base = A([None, True, False]) if f in ('any', 'all') else x
        case('empty', f, [base[:0]])
        case('allNull', f, [base[:1]])
        case('slice', f, [base[1:]])
        case('chunked', f, [pa.chunked_array([base[:2], base[:0], base[2:]])])
        case('noChunks', f, [pa.chunked_array([], base.type)])
        if f in ('count', 'count_distinct'):
            for mode in ('only_valid', 'only_null', 'all', 'bad'):
                case(mode, f, [x], {'mode': mode})
            continue
        for skip in (True, False):
            for count in (0, 1, 2, 9):
                extra = {'skip_nulls': skip, 'min_count': count}
                case(f'skip{skip}.min{count}', f, [base], extra)
                case(f'skip{skip}.min{count}.empty', f, [base[:0]], extra)
        case('noNulls', f, [base.drop_null()], {'skip_nulls': False})
    for f in ('variance', 'stddev'):
        for ddof in (0, 1, 2, 3):
            case(f'ddof{ddof}', f, [x], {'ddof': ddof})

    left = pa.chunked_array([[1], [2, None]])
    case('chunked.chunked', 'add', [left, pa.chunked_array([[1, 2], [3]])])
    case('chunked.array', 'add', [left, A([1, 2, 3])])
    case('chunked.scalar', 'add', [left, pa.scalar(1)])
    case('chunked.noChunks', 'add', [pa.chunked_array([], pa.int64()), pa.scalar(1)])
    case('chunked.mismatch', 'add', [left, A([1, 2])])
    case('chunked.sameChunks', 'equal', [left, left])
    case('chunked', 'is_null', [left])
    case('chunked', 'negate', [left])
    case('chunked', 'invert', [pa.chunked_array([[True], [None, False]])])
    case('mismatch', 'add', [A([1, 2]), A([1])])
    case('empty', 'add', [A([], pa.int8()), A([], pa.int8())])
    case('scalars', 'add', [pa.scalar(1), pa.scalar(2)])
    case('scalarNull', 'add', [A([1, 2]), pa.scalar(None)])
    case('nullNull', 'add', [pa.nulls(2), pa.nulls(2)])
    case('slices', 'add', [A([9, 1, None, 3])[1:], A([9, 9, 10, 20, 30])[2:]])


GROUPS = []


def group_case(name, table, keys, aggregations):
    """Aggregations are [columns, function, option kind, options]."""
    kinds = {'count': pc.CountOptions, 'scalar': pc.ScalarAggregateOptions,
             'variance': pc.VarianceOptions}
    spec = [(c, f, kinds[k](**o)) if k else (c, f) for c, f, k, o in aggregations]
    result = attempt(lambda: table.group_by(keys, use_threads=False).aggregate(spec))
    if isinstance(result, pa.Table):
        result = {'value': stream(normalized(result))}
    GROUPS.append({'id': name, 'table': stream(table), 'keys': keys,
                   'aggregations': aggregations, 'expected': result})


def groups():
    n = 60
    pick = lambda values, step: [values[(i * step + i // 7) % len(values)] for i in range(n)]
    table = pa.table({
        'k': A(pick(['a', 'b', None, 'c'], 3)),
        'j': A(pick([1, None, 2], 5), pa.int32()),
        'i': A(pick([1, None, -7, 12, 5], 2)),
        'u': A(pick([1, 255, None], 2), pa.uint8()),
        'f': A(pick([1.5, None, NAN, -2.25, 0.1, 7.0], 5)),
        'b': A(pick([True, None, False], 4)),
        's': A(pick(['x', 'yy', None, 'é'], 7)),
        't': A(pick([5, None, 9], 2), pa.timestamp('ms', 'UTC')),
        'd': A(pick([D('1.25'), None, D('-3.10')], 2), pa.decimal128(6, 2)),
        'dict': A(pick(['p', None, 'q'], 2)).dictionary_encode(),
    })
    none = lambda c, f: [c, f, None, {}]
    skip = {'skip_nulls': False, 'min_count': 1}
    for column in 'iufbstd':
        for f in GROUPED:
            group_case(f'{column}.{f}', table, ['k'], [none(column, f)])
            if f in ('count', 'count_distinct', 'distinct'):
                for mode in ('only_null', 'all'):
                    group_case(f'{column}.{f}.{mode}', table, ['k'],
                               [[column, f, 'count', {'mode': mode}]])
            elif f in ('variance', 'stddev'):
                group_case(f'{column}.{f}.ddof', table, ['k', 'j'],
                           [[column, f, 'variance', {'ddof': 1, 'min_count': 3}]])
            elif f not in ('list', 'one'):
                group_case(f'{column}.{f}.keepNulls', table, ['k'],
                           [[column, f, 'scalar', skip]])
                group_case(f'{column}.{f}.minCount', table, ['k', 'j'],
                           [[column, f, 'scalar', {'skip_nulls': True, 'min_count': 5}]])
    many = [none('i', 'sum'), none('f', 'mean'), none('s', 'max'), none([], 'count_all')]
    for keys in ('k', 'j', 'b', 'f', 't', 'd', 'dict', ['k', 'j'], ['j', 'b', 's']):
        group_case(f'keys.{keys}', table, keys, many)
    group_case('noAggregations', table, ['k', 'j'], [])
    group_case('empty', table[:0], ['k'], many)
    group_case('noKeys', table, [], many)
    group_case('chunked', pa.concat_tables([table[:7], table[7:9], table[9:]]), ['k', 'j'], many)
    group_case('duplicate', table, ['k'], [none('i', 'sum'), none('i', 'sum')])
    group_case('aggregateKey', table, ['k'], [none('k', 'count')])
    group_case('unknownFunction', table, ['k'], [none('i', 'nope')])
    group_case('unknownColumn', table, ['k'], [none('zz', 'sum')])
    group_case('unknownKey', table, ['zz'], [none('i', 'sum')])
    group_case('floatKeys', pa.table({'k': [0.0, -0.0, NAN, None, NAN], 'v': [1, 2, 3, 4, 5]}),
               ['k'], [none('v', 'list')])


def main():
    value_cases()
    groups()
    document = {'types': type_tables(), 'cases': CASES, 'groups': GROUPS}
    lines = [f'"types": {json.dumps(document["types"])}']
    for name in ('cases', 'groups'):
        rows = ',\n'.join(json.dumps(c) for c in document[name])
        lines.append(f'"{name}": [\n{rows}\n]')
    OUT.write_text('{\n' + ',\n'.join(lines) + '\n}\n')
    print(f'{OUT}: {len(CASES)} cases, {len(GROUPS)} groupings, {len(TYPES)} types')


if __name__ == '__main__':
    main()
