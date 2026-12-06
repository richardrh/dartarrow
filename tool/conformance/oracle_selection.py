#!/usr/bin/env python3
"""PyArrow 26 oracle for Table/RecordBatch take, filter, sort_by, drop_null.

Writes test/conformance/fixtures/selection_pyarrow.json: a list of
{id, input, expected}. `input` describes the table (columns as chunks of
JSON values; float "NaN" is NaN) and the operation, so the Dart test
(test/selection_oracle_test.dart) rebuilds both without sharing code.
`expected` is {"ok": {rows, layout, data, metadata}} or {"error": class}.
"""

import json
import math
import warnings
from pathlib import Path

import pyarrow as pa

from arrow_errors import dart_error_class

OUT = Path(__file__).resolve().parents[2] / 'test/conformance/fixtures/selection_pyarrow.json'

TYPES = {'int64': pa.int64(), 'float64': pa.float64(), 'string': pa.string(),
         'bool': pa.bool_()}


def host(v):
    return math.nan if v == 'NaN' else v


def json_value(v):
    if isinstance(v, float) and math.isnan(v):
        return 'NaN'
    return v


def build(spec):
    columns = [pa.chunked_array([[host(v) for v in chunk] for chunk in c['chunks']],
                                TYPES[c['type']]) for c in spec['columns']]
    names = [c['name'] for c in spec['columns']]
    table = pa.Table.from_arrays(columns, names=names)
    if spec.get('metadata'):
        table = table.replace_schema_metadata(spec['metadata'])
    if spec.get('batch'):
        return table.combine_chunks().to_batches()[0] if table.num_rows else \
            pa.RecordBatch.from_arrays([pa.array([], c.type) for c in columns], names=names)
    return table


def argument(a):
    if isinstance(a, dict) and 'chunks' in a:
        return pa.chunked_array(a['chunks'], TYPES[a['type']])
    if isinstance(a, dict) and 'array' in a:
        return pa.array(a['array'], TYPES[a['type']])
    return a


def run(spec, op):
    t = build(spec)
    kind = op['op']
    if kind == 'take':
        return t.take(argument(op['indices']))
    if kind == 'filter':
        return t.filter(argument(op['mask']),
                        null_selection_behavior=op.get('behavior', 'drop'))
    if kind == 'sort_by':
        sorting = op['sorting']
        if isinstance(sorting, list):
            sorting = [tuple(k) for k in sorting]
        kwargs = {'null_placement': op['placement']} if 'placement' in op else {}
        return t.sort_by(sorting, **kwargs)
    if kind == 'drop_null':
        return t.drop_null()
    raise ValueError(kind)


def normalize(r):
    meta = r.schema.metadata
    return {
        'rows': r.num_rows,
        'layout': [[len(c) for c in col.chunks] for col in r.columns]
        if isinstance(r, pa.Table) else None,
        'data': {k: [json_value(v) for v in vs] for k, vs in r.to_pydict().items()},
        'metadata': None if meta is None else
        {k.decode(): v.decode() for k, v in sorted(meta.items())},
    }


def col(name, type, *chunks):
    return {'name': name, 'type': type, 'chunks': [list(c) for c in chunks]}


T1 = {'columns': [col('a', 'int64', [3, 1, None], [2, 1]),
                  col('b', 'string', ['c'], ['a', None, 'b', 'z'])],
      'metadata': {'k': 'v'}}
T2 = {'columns': [col('a', 'int64', [1, 2, 3, 4], [5, 6]),
                  col('b', 'int64', [1, 2], [3, 4, 5, 6])]}
T3 = {'columns': [col('a', 'int64', [None, None], [1]), col('b', 'int64', [1, 2, 3])]}
TF = {'columns': [col('f', 'float64', ['NaN', 1.0, None, -0.0, 0.0, 'NaN', 2.5]),
                  col('g', 'int64', [1, 2, 3, 4, 5, 6, 7])]}
TK = {'columns': [col('a', 'int64', [1, 1, 1, 2]), col('b', 'int64', [None, 2, 1, None]),
                  col('s', 'string', ['b', 'a', None, 'a'])]}
TE = {'columns': [col('a', 'int64')]}
TDUP = {'columns': [col('a', 'int64', [2, 1]), col('a', 'int64', [1, 2])]}


def batch(spec):
    return {**spec, 'batch': True}


CASES = {}


def case(id, spec, **op):
    CASES[id] = (spec, op)


for name, spec in {'t1': T1, 'b1': batch(T1), 't2': T2, 'tk': TK, 'bk': batch(TK)}.items():
    n = sum(len(c) for c in spec['columns'][0]['chunks'])
    case(f'{name}.take.list', spec, op='take', indices=[n - 1, 0, None])
    case(f'{name}.take.array', spec, op='take', indices={'array': [1, 0], 'type': 'int64'})
    case(f'{name}.take.chunked', spec, op='take',
         indices={'chunks': [[0, 1], [2]], 'type': 'int64'})
    case(f'{name}.take.oob', spec, op='take', indices=[n])
    case(f'{name}.take.negative', spec, op='take', indices=[-1])
    case(f'{name}.take.float', spec, op='take', indices={'array': [0.0], 'type': 'float64'})
    case(f'{name}.filter.list', spec, op='filter', mask=[True, False, None] + [True] * (n - 3))
    case(f'{name}.filter.emit', spec, op='filter', mask=[True, False, None] + [True] * (n - 3),
         behavior='emit_null')
    case(f'{name}.filter.none', spec, op='filter', mask=[False] * n)
    case(f'{name}.filter.all', spec, op='filter', mask=[True] * n)
    case(f'{name}.filter.chunked', spec, op='filter',
         mask={'chunks': [[True], [False, True] + [True] * (n - 3)], 'type': 'bool'})
    case(f'{name}.filter.badlen', spec, op='filter', mask=[True])
    case(f'{name}.filter.badbehavior', spec, op='filter', mask=[True] * n, behavior='x')
    case(f'{name}.filter.intmask', spec, op='filter', mask={'array': [1] * n, 'type': 'int64'})
    case(f'{name}.drop_null', spec, op='drop_null')
    case(f'{name}.sort.name', spec, op='sort_by', sorting='a')
    case(f'{name}.sort.desc', spec, op='sort_by', sorting=[['a', 'descending']])
    case(f'{name}.sort.start', spec, op='sort_by', sorting=[['a', 'ascending', 'at_start']])
    case(f'{name}.sort.kw', spec, op='sort_by', sorting=[['a', 'ascending']], placement='at_start')
    case(f'{name}.sort.kw_overrides', spec, op='sort_by',
         sorting=[['a', 'ascending', 'at_end']], placement='at_start')
    case(f'{name}.sort.two', spec, op='sort_by', sorting=[['b', 'descending'], ['a', 'ascending']])
    case(f'{name}.sort.empty', spec, op='sort_by', sorting=[])
    case(f'{name}.sort.missing', spec, op='sort_by', sorting='q')
    case(f'{name}.sort.badorder', spec, op='sort_by', sorting=[['a', 'up']])
    case(f'{name}.sort.badplacement', spec, op='sort_by', sorting=[['a', 'ascending', 'mid']])
    case(f'{name}.sort.index', spec, op='sort_by', sorting=[[1, 'descending']])

for keys in (
    [['a', 'ascending', 'at_end'], ['b', 'ascending', 'at_start']],
    [['a', 'ascending', 'at_start'], ['b', 'ascending', 'at_end']],
    [['a', 'ascending'], ['b', 'descending', 'at_start'], ['s', 'descending']],
    [['s', 'ascending', 'at_start'], ['b', 'descending']],
):
    case('tk.sort.keys.' + '_'.join(k[0] + k[1][0] + (k[2][3] if len(k) > 2 else '') for k in keys),
         TK, op='sort_by', sorting=keys)

for order in ('ascending', 'descending'):
    for placement in ('at_end', 'at_start'):
        case(f'tf.sort.{order}.{placement}', TF, op='sort_by', sorting=[['f', order, placement]])
case('tf.drop_null', TF, op='drop_null')
case('tf.filter', TF, op='filter', mask=[True, None, True, False, True, True, None])
case('t2.filter.misaligned', T2, op='filter',
     mask={'chunks': [[True, True, True], [True, True, True]], 'type': 'bool'})
case('t2.drop_null.unchanged', T2, op='drop_null')
case('t3.drop_null.empty_segment', T3, op='drop_null')
case('te.sort', TE, op='sort_by', sorting='a')
case('te.filter', TE, op='filter', mask={'array': [], 'type': 'bool'})
case('te.drop_null', TE, op='drop_null')
case('tdup.sort', TDUP, op='sort_by', sorting='a')


def main():
    warnings.simplefilter('ignore', FutureWarning)
    out = []
    for id, (spec, op) in CASES.items():
        try:
            expected = {'ok': normalize(run(spec, op))}
        except Exception as e:  # noqa: BLE001 - classified below
            expected = {'error': dart_error_class(e)}
        out.append({'id': id, 'input': {'table': spec, **op}, 'expected': expected})
    OUT.write_text(json.dumps(out, indent=1, sort_keys=True) + '\n')
    print(f'{len(out)} cases -> {OUT}')


if __name__ == '__main__':
    main()
