#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.dataset and pyarrow.compute.Expression.

The fixture holds trees of files written by PyArrow, which the Dart side
unpacks into a temporary directory (`$` in paths), and cases:

- `expr`: how an expression prints, and what filtering a table by it gives;
- `read`: a dataset over a tree and one operation on it;
- `write`: a table and the arguments of write_dataset, with the files made,
  their rows and their row groups;
- `partitioning`: parse and format of one partitioning.

Expressions are lists; see expressions.py.

    .venv/bin/python tool/conformance/oracle_dataset.py
"""
import base64
import json
import shutil
import sys
import tempfile
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.csv
import pyarrow.dataset as ds
import pyarrow.feather
import pyarrow.fs as fs
import pyarrow.orc
import pyarrow.parquet as pq

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class  # noqa: E402
from expressions import E  # noqa: E402

OUT = Path('test/conformance/fixtures/dataset_pyarrow.json')
BASE = tempfile.mkdtemp()
TABLES, TREES, CASES = [], {}, []


def error_class(e):
    if isinstance(e, OSError):  # raised by the file system, not by a format
        return 'FileSystemException'
    return dart_error_class(e)


def stream(table):
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return base64.b64encode(sink.getvalue().to_pybytes()).decode()


def table_id(table):
    """Index of `table`, with one chunk per column and zeros under nulls."""
    columns = []
    for column in table.columns:
        if pa.types.is_dictionary(column.type):  # Chunks may have other dictionaries.
            column = pa.chunked_array([pa.array(column.to_pylist(), column.type)])
        array = column.combine_chunks() if column.num_chunks else pa.array([], column.type)
        if isinstance(array, pa.ChunkedArray):
            array = array.chunk(0) if array.num_chunks else pa.array([], column.type)
        if array.null_count and not pa.types.is_dictionary(array.type):
            rows = [i if ok else None for i, ok in enumerate(array.is_valid().to_pylist())]
            array = array.take(pa.array(rows, pa.int64()))
        columns.append(array)
    rows = table.num_rows
    table = pa.Table.from_arrays(columns, schema=table.schema)
    if not columns:
        return {'rows': rows}
    encoded = stream(table)
    if encoded not in TABLES:
        TABLES.append(encoded)
    return TABLES.index(encoded)


def strip(value):
    return value.replace(BASE, '$') if isinstance(value, str) else value


def add(kind, name, call, **spec):
    try:
        expected = {'value': call()}
    except Exception as error:
        expected = {'error': error_class(error)}
    CASES.append({'id': f'{kind} {name}', 'kind': kind, **spec, 'expected': expected})


# ---------------------------------------------------------- expressions --

F = lambda *path: ['field', *path]  # noqa: E731
S = lambda *value: ['scalar', *value]  # noqa: E731
a, b, c, bo, st = F('a'), F('b'), F('c'), F('bo'), F('st', 'x')

ROWS = pa.table({
    'a': pa.chunked_array([[1, 2, None], [4]]),
    'b': ['x', 'y', None, 'x'],
    'c': [1.5, float('nan'), None, -0.0],
    'bo': [True, False, None, True],
    'st': pa.array([{'x': 1}, None, {'x': None}, {'x': 4}], pa.struct([('x', pa.int64())])),
    'ts': pa.array([0, 1000, None, 86400000], pa.timestamp('ms')),
    'd': pa.array(['p', None, 'q', 'p']).dictionary_encode(),
})
EXPRESSIONS = [
    a, F(0), st, F('st', 0), F('zz'), F(9), F(-1), F('a', 'x'), bo, F('d'),
    S(1), S('x'), S('a"b'), S(None), S(1.5), S(2.0), S(True), S(False), S(1, 'int8'), S('q', 'dict'),
    S(0, 'timestamp'), S(0, 'date32'),
    ['==', a, S(1)], ['!=', a, S(1)], ['<', a, S(2)], ['<=', a, S(2)], ['>', a, S(1)], ['>=', a, S(2)],
    ['==', a, a], ['==', a, S(1.5)], ['==', a, S('x')], ['==', a, S(None)], ['==', a, S(1, 'int8')],
    ['==', b, S('x')], ['>', b, S('x')], ['==', F('d'), S('p')], ['==', F('ts'), S(1000, 'timestamp')],
    ['>', st, S(1)], ['==', c, S(0.0)], ['!=', c, S(0.0)], ['is_nan', c], ['is_nan', a], ['is_nan', b],
    ['is_null', a, False], ['is_null', c, True], ['is_null', b, False], ['is_valid', a], ['is_valid', st],
    ['&', bo, ['>', a, S(1)]], ['|', bo, ['>', a, S(1)]], ['~', bo], ['~', a], ['&', bo, S(True)],
    ['&', bo, S(None)], ['~', ['&', ['is_valid', a], ['|', bo, ['==', b, S('y')]]]],
    ['isin', a, [1, 4]], ['isin', a, [1, None]], ['isin', b, ['x', 'q']], ['isin', a, [1.0]], ['isin', a, ['x']],
    ['isin', a, []], ['~', ['isin', a, [1]]],
    ['==', ['+', a, S(1)], S(3)], ['>', ['-', a, S(0.5)], S(1)], ['<', ['*', a, a], S(5)], ['==', ['/', a, S(0)], S(1)],
    ['==', ['cast', a, 'string', True], S('2')], ['cast', a, 'bool', True], ['==', ['cast', c, 'int64', True], S(1)],
    ['==', ['cast', ['*', a, S(1.5)], 'int64', False], S(3)],
    ['==', ['call', 'add', a, S(1)], S(3)], ['call', 'and_kleene', bo, bo], ['call', 'invert', bo],
    ['==', ['call', 'negate', a], S(-2)], ['call', 'equal', a, F('c')], ['>', ['call', 'sum', a], S(1)],
    ['==', ['call', 'coalesce', a, S(9)], S(9)], ['==', ['call', 'utf8_upper', b], S('X')],
    ['==', ['call', 'if_else', bo, a, S(7)], S(7)], ['==', ['call', 'year', F('ts')], S(1970)],
]
for tree in EXPRESSIONS:
    add('expr', json.dumps(tree), lambda: {'text': str(E(tree))}, tree=tree, op='print')
    add('expr', 'filter ' + json.dumps(tree),
        lambda: table_id(ROWS.filter(E(tree))), tree=tree, op='filter', table=table_id(ROWS))
add('expr', 'duplicate names', lambda: table_id(pa.table([[1], [2]], ['a', 'a']).filter(E(['>', a, S(1)]))),
    tree=['>', a, S(1)], op='filter', table=table_id(pa.table([[1], [2]], ['a', 'a'])))
add('expr', 'empty', lambda: table_id(ROWS.slice(0, 0).filter(E(['>', a, S(1)]))),
    tree=['>', a, S(1)], op='filter', table=table_id(ROWS.slice(0, 0)))

# Functions with options, by the key under which the test builds them.
f = pc.field('a')
for key, value in {
    'round': pc.round(f, 2), 'round_to_multiple': pc.round_to_multiple(f, 0.5),
    'min_element_wise': pc.min_element_wise(f, 1, skip_nulls=False),
    'is_in': pc.is_in(f, value_set=pa.array([1]), skip_nulls=True),
    'index_in': pc.index_in(f, value_set=pa.array(['a'])), 'list_slice': pc.list_slice(f, 1, 3),
    'list_slice_open': pc.list_slice(f, 1, None, 2, True), 'make_struct': pc.make_struct(f, field_names=['x']),
    'struct_field': pc.struct_field(f, [0, 1]), 'struct_field_name': pc.struct_field(f, 'x'),
    'struct_field_names': pc.struct_field(f, ['x', 'y']), 'map_lookup': pc.map_lookup(f, pa.scalar('k'), 'first'),
    'utf8_lpad': pc.utf8_lpad(f, 5, 'x'), 'utf8_trim': pc.utf8_trim(f, 'x'),
    'utf8_slice_codeunits': pc.utf8_slice_codeunits(f, 1), 'utf8_replace_slice': pc.utf8_replace_slice(f, 1, 2, 'z'),
    'match_substring': pc.match_substring(f, 'a', ignore_case=True), 'replace_substring': pc.replace_substring(f, 'a', 'b'),
    'split_pattern': pc.split_pattern(f, ',', max_splits=1, reverse=True), 'extract_regex': pc.extract_regex(f, '(?P<x>a)'),
    'utf8_normalize': pc.utf8_normalize(f, 'NFC'), 'utf8_zero_fill': pc.utf8_zero_fill(f, 4),
    'binary_join_element_wise': pc.binary_join_element_wise(f, f, '-', null_handling='skip', null_replacement='z'),
    'assume_timezone': pc.assume_timezone(f, 'UTC'), 'strptime': pc.strptime(f, '%Y', 'ns', error_is_null=True),
    'ceil_temporal': pc.ceil_temporal(f, 2, 'month', week_starts_monday=False),
    'cast': f.cast(pa.timestamp('ms')), 'power': pc.power(f, 2), 'if_else': pc.if_else(f, 1, 2),
}.items():
    add('options', key, lambda: str(value))

# ------------------------------------------------------------- the trees --


def tree(name, files):
    """Stores `files`, a map from paths to tables or bytes, as a tree."""
    stored = {}
    for path, data in files.items():
        full = Path(BASE, name, path)
        full.parent.mkdir(parents=True, exist_ok=True)
        options = {}
        if isinstance(data, tuple):
            data, options = data
        if isinstance(data, bytes):
            full.write_bytes(data)
        elif path.endswith('.csv'):
            pa.csv.write_csv(data, full)
        elif path.endswith('.arrow'):
            with pa.ipc.new_file(full, data.schema) as writer:
                writer.write_table(data, **options)
        elif path.endswith('.feather'):
            pa.feather.write_feather(data, full, **options)
        elif path.endswith('.orc'):
            pa.orc.write_table(data, full, **options)
        else:
            pq.write_table(data, full, **{'compression': 'none', 'store_schema': False, **options})
        stored[path] = base64.b64encode(full.read_bytes()).decode()
    TREES[name] = stored


T = pa.table
tree('plain', {'a.parquet': T({'v': [1, 2, 3], 's': ['x', None, 'z']}), 'b.parquet': T({'v': [4], 's': ['w']})})
tree('hive', {f'y={y}/s={s}/{n}.parquet': T({'v': [i, i + 10]}) for i, (y, s, n) in enumerate([
    (2020, 'a', 'p'), (2020, 'b%2Fc', 'p'), (2021, 'a', 'p'), (2021, 'a', 'q'),
    ('__HIVE_DEFAULT_PARTITION__', '__HIVE_DEFAULT_PARTITION__', 'p')])})
tree('dirs', {'2020/a/p.parquet': T({'v': [1]}), '2021/b%20c/p.parquet': T({'v': [2]}), '2021/p.parquet': T({'v': [3]})})
tree('names', {'2020_a_p.parquet': T({'v': [1]}), '2021_b_p.parquet': T({'v': [2]})})
tree('groups', {'a.parquet': (T({'v': list(range(10)), 'w': [None] * 4 + list('cdefgh'), 'f': [float('nan')] * 4 + [1.0] * 6}),
                              {'row_group_size': 4}), 'b.parquet': T({'v': list(range(10, 13)), 'w': ['x', 'y', None], 'f': [None, 2.0, 3.0]})})
tree('both', {'y=5/a.parquet': T({'v': [1, 2], 'y': pa.array([7, 8], pa.int32())})})
tree('mixed', {'y=1/a.parquet': T({'v': [1]}), 'y=x/a.parquet': T({'v': [2]}), 'b.parquet': T({'v': [3]}), 'z=q/c.parquet': T({'v': [4]})})
tree('odd', {'y=3000000000/a.parquet': T({'v': [1]}), 'y=-3/a.parquet': T({'v': [2]})})
tree('text', {'y=/a.parquet': T({'v': [1]}), 'y=007/a.parquet': T({'v': [2]}), 'y=%zz/a.parquet': T({'v': [3]})})
tree('hidden', {'_a/x.parquet': T({'v': [1]}), 'a/_x.parquet': T({'v': [2]}), 'a/.x/y.parquet': T({'v': [3]}), 'ok.parquet': T({'v': [5]})})
tree('types', {'a.parquet': T({'v': [1], 'q': ['1']}), 'b.parquet': T({'v': [2.5], 'q': [2]})})
tree('widen', {'a.parquet': T({'v': [1.5]}), 'b.parquet': T({'v': pa.array([2], pa.int32()), 'extra': ['e']})})
tree('nested', {'a.parquet': T({'st': [{'x': 1, 'y': {'z': 'a'}}, None], 'l': [[1, 2], []], 'st.k': [7, 8]})})
tree('ipc', {'1/a.arrow': (T({'v': list(range(5)), 's': list('abcde')}), {'max_chunksize': 2}), '2/a.arrow': T({'v': [9], 's': ['z']})})
tree('feather', {'a.feather': (T({'v': [1, 2]}), {'compression': 'uncompressed'}), 'b.feather': (T({'v': [3]}), {'compression': 'lz4'})})
tree('csv', {'a.csv': T({'v': [1, 2], 's': ['x', 'y']}), 'b.csv': T({'v': [3], 's': ['z']})})
tree('json', {'a.json': b'{"v": 1, "s": "x"}\n{"v": 2}\n', 'b.json': b'{"v": 3, "s": "z"}\n'})
tree('orc', {'a.orc': T({'v': [1, 2], 's': ['x', None]}), 'b.orc': T({'v': [3], 's': ['z']})})
tree('invalid', {'a.parquet': T({'v': [1]}), 'z.txt': b'hi'})

SCHEMAS = {
    'narrow': pa.schema([('v', pa.int8())]),
    'text': pa.schema([('v', pa.string()), ('n', pa.float64())]),
    'date': pa.schema([('v', pa.date32())]),
    'part': pa.schema([('y', pa.int64()), ('s', pa.string())]),
    'part16': pa.schema([('y', pa.int16())]),
    'part_string': pa.schema([('y', pa.string())]),
    'reordered': pa.schema([('q', pa.int8()), ('v', pa.int64())]),
    'required': pa.schema([pa.field('zz', pa.int8(), nullable=False)]),
    'retyped': pa.schema([('v', pa.string())]),
}


def P(spec):
    """A partitioning: None, a flavor or names, or a map of arguments."""
    if not isinstance(spec, dict):
        return spec
    spec = dict(spec)
    schema = SCHEMAS[spec.pop('schema')] if 'schema' in spec else None
    if spec.pop('discover', False):
        kind = ds.HivePartitioning if spec.pop('flavor', None) == 'hive' else ds.DirectoryPartitioning
        return kind.discover(**spec, **({'schema': schema} if schema else {}))
    if 'null_fallback' in spec:
        return ds.HivePartitioning(schema, null_fallback=spec['null_fallback'])
    if 'segment_encoding' in spec:
        return ds.DirectoryPartitioning(schema, segment_encoding=spec['segment_encoding'])
    return ds.partitioning(schema, **spec)


def opened(name, options):
    options = dict(options)
    paths = options.pop('paths', None)
    if 'schema' in options:
        options['schema'] = SCHEMAS[options['schema']]
    if 'partitioning' in options:
        options['partitioning'] = P(options['partitioning'])
    source = [f'{BASE}/{name}/{p}' for p in paths] if isinstance(paths, list) else f'{BASE}/{name}' + (f'/{paths}' if paths else '')
    if options.pop('subtree', False):
        options['filesystem'] = fs.SubTreeFileSystem(BASE, fs.LocalFileSystem())
        source = name
    if options.pop('uri', False):
        source = Path(source).as_uri()
    return ds.dataset(source, **options)


def columns_of(columns):
    return {k: E(v) for k, v in columns.items()} if isinstance(columns, dict) else columns


def operate(d, op, args):
    args = dict(args)
    if 'columns' in args:
        args['columns'] = columns_of(args['columns'])
    if 'filter' in args:
        args['filter'] = E(args['filter'])
    if op == 'schema':
        return table_id(d.schema.empty_table())
    if op == 'files':
        return [strip(f) for f in d.files]
    if op == 'fragments':
        return [[strip(f.path), str(f.partition_expression)] for f in d.get_fragments(**args)]
    if op == 'row_groups':
        return [[g.id for g in f.subset(args['filter']).row_groups] for f in d.get_fragments()]
    if op == 'split':
        return [[g.id for g in s.row_groups] for f in d.get_fragments() for s in f.split_by_row_group(**args)]
    if op == 'table':
        return table_id(d.to_table(use_threads=False, **args))
    if op == 'batches':
        return [batch.num_rows for batch in d.to_batches(use_threads=False, **args)]
    if op == 'count':
        return d.count_rows(**args)
    if op == 'head':
        return table_id(d.head(args.pop('n'), use_threads=False, **args))
    if op == 'take':
        return table_id(d.take(args.pop('indices'), use_threads=False, **args))
    if op == 'filtered':
        return table_id(d.filter(E(args.pop('where'))).to_table(use_threads=False, **args))
    if op == 'filtered_fragments':
        return len(list(d.filter(args['filter']).get_fragments()))
    if op == 'sort':
        return table_id(d.sort_by([tuple(s) for s in args['by']]).to_table())
    if op == 'replace':
        return table_id(d.replace_schema(SCHEMAS[args['schema']]).to_table(use_threads=False))
    if op == 'dictionaries':
        return [None if x is None else x.to_pylist() for x in d.partitioning.dictionaries]
    raise AssertionError(op)


def read(name, options=None, op='table', **args):
    options = options or {}
    add('read', f'{name} {json.dumps(options)} {op} {json.dumps(args)}',
        lambda: operate(opened(name, options), op, args),
        tree=name, options=options, op=op, args=args)


v, y = F('v'), F('y')
HIVE = {'partitioning': 'hive'}
for name, options in [('plain', {}), ('hive', {}), ('hive', HIVE), ('hive', {'partitioning': {'schema': 'part', 'flavor': 'hive'}}),
                      ('hive', {'partitioning': {'schema': 'part16', 'flavor': 'hive'}}),
                      ('hive', {'partitioning': {'schema': 'part_string', 'flavor': 'hive'}}),
                      ('hive', {'partitioning': {'discover': True, 'flavor': 'hive', 'infer_dictionary': True}}),
                      ('hive', {'partitioning': {'discover': True, 'flavor': 'hive', 'null_fallback': 'a'}}),
                      ('dirs', {'partitioning': ['y', 's']}), ('dirs', {'partitioning': ['y']}), ('dirs', {'partitioning': ['a', 'b', 'c']}),
                      ('dirs', {'partitioning': {'schema': 'part'}}), ('dirs', {'partitioning': {'schema': 'part', 'segment_encoding': 'none'}}),
                      ('names', {'partitioning': {'schema': 'part', 'flavor': 'filename'}}),
                      ('names', {'partitioning': {'field_names': ['y', 's'], 'flavor': 'filename'}}),
                      ('groups', {}), ('both', HIVE), ('both', {}), ('mixed', HIVE), ('mixed', {'partitioning': ['a']}), ('odd', HIVE), ('text', HIVE),
                      ('hidden', {}), ('hidden', {'ignore_prefixes': []}), ('hidden', {'ignore_prefixes': ['ok', 'a']}),
                      ('types', {}), ('widen', {}), ('nested', {}), ('ipc', {'format': 'ipc'}), ('ipc', {'format': 'arrow', 'partitioning': ['k']}),
                      ('feather', {'format': 'feather'}), ('csv', {'format': 'csv'}), ('json', {'format': 'json'}), ('orc', {'format': 'orc'}),
                      ('invalid', {}), ('invalid', {'exclude_invalid_files': True}), ('csv', {}), ('plain', {'format': 'ipc'}), ('plain', {'format': 'zz'}),
                      ('plain', {'schema': 'narrow'}), ('plain', {'schema': 'text'}), ('plain', {'schema': 'date'}), ('plain', {'schema': 'required'}),
                      ('plain', {'paths': 'a.parquet'}), ('plain', {'paths': ['b.parquet', 'a.parquet']}), ('plain', {'paths': ['a.parquet', 'no']}),
                      ('plain', {'paths': 'no'}), ('hive', {'paths': ['y=2021/s=a/p.parquet'], 'partitioning': 'hive'}),
                      ('hive', {'paths': 'y=2020', 'partitioning': 'hive'}),
                      ('dirs', {'partitioning': ['q'], 'partition_base_dir': BASE}),
                      ('plain', {'subtree': True}), ('plain', {'uri': True}), ('plain', {'partitioning': 'zz'}), ('plain', {'partitioning': ['a']})]:
    for op in ('schema', 'files', 'table', 'count', 'fragments'):
        read(name, options, op)
read('hive', HIVE, 'dictionaries')
for where in [['==', y, S(2020)], ['>', y, S(2020)], ['>=', y, S(2020.5)], ['isin', y, [2021]], ['isin', y, [2021, None]], ['is_null', y, False],
              ['is_valid', y], ['~', ['==', y, S(2020)]], ['|', ['==', y, S(2020)], ['==', F('s'), S('a')]],
              ['&', ['==', y, S(2021)], ['>', v, S(5)]], ['==', ['+', y, S(1)], S(2021)], ['==', v, S(3)], ['==', F('zz'), S(1)],
              ['==', y, S('x')], S(False), S(True), ['==', y, S(None)], ['!=', y, S(2020)], ['==', S(2020), y], ['<', S(2020), y], v]:
    read('hive', HIVE, 'fragments', filter=where)
    read('hive', HIVE, 'table', filter=where)
    read('hive', HIVE, 'count', filter=where)
for where in [['>', v, S(8)], ['<', v, S(4)], ['==', v, S(5)], ['==', v, S(5.5)], ['isin', v, [0, 11]], ['isin', v, []], ['is_null', F('w'), False], ['is_valid', F('w')],
              ['==', F('w'), S('d')], ['>', F('w'), S('g')], ['==', F('f'), S(1.0)], ['!=', F('f'), S(1.0)], ['is_nan', F('f')], ['>', F('f'), S(2.5)],
              ['~', ['<', v, S(4)]], ['&', ['>', v, S(3)], ['<', v, S(8)]], ['|', ['==', v, S(0)], ['==', v, S(12)]], ['==', ['+', v, S(1)], S(3)]]:
    read('groups', {}, 'table', filter=where)
    read('groups', {}, 'count', filter=where)
for where in [['>', v, S(8)], ['<', v, S(4)], ['==', v, S(5)], ['is_null', F('w'), False], ['==', F('w'), S('d')], ['~', ['<', v, S(4)]], ['==', v, S(50)]]:
    read('groups', {}, 'row_groups', filter=where)
    read('groups', {}, 'split', filter=where)
read('groups', {}, 'split')
read('groups', {}, 'batches')
read('groups', {}, 'batches', batch_size=3)
read('groups', {}, 'batches', batch_size=3, filter=['>', v, S(4)])
read('groups', {}, 'batches', batch_size=0)
for columns in [['v'], ['w', 'v'], ['v', 'v'], [], {}, ['zz'], {'z': ['*', v, S(2)], 'k': S(1)}, {'v': F('w')}, {'a': F('zz')},
                ['v', '__batch_index', '__fragment_index', '__last_in_fragment'], {'a': F('__batch_index')}, {'a': ['call', 'sum', v]}]:
    read('groups', {}, 'table', columns=columns)
    read('groups', {}, 'table', columns=columns, filter=['>', v, S(5)], batch_size=3)
for columns in [['st'], ['st.x'], ['st.y.z'], ['st.k'], ['st.q'], ['l', 'st.y'], {'x': F('st', 'y', 'z')}, {'l': ['is_valid', F('st', 'x')]}]:
    read('nested', {}, 'table', columns=columns)
read('nested', {}, 'table', filter=['==', F('st', 'x'), S(1)])
for columns in [['y'], ['s', 'v'], ['v'], {'k': ['+', y, v]}]:
    read('hive', HIVE, 'table', columns=columns)
    read('hive', HIVE, 'table', columns=columns, filter=['==', y, S(2021)])
for name, options in [('ipc', {'format': 'ipc'}), ('csv', {'format': 'csv'}), ('json', {'format': 'json'}), ('orc', {'format': 'orc'}), ('feather', {'format': 'feather'})]:
    read(name, options, 'table', columns=['v'], filter=['>=', v, S(2)])
    read(name, options, 'table', columns=[])
    read(name, options, 'count', filter=['==', v, S(3)])
for n in (0, 1, 5, 100):
    read('groups', {}, 'head', n=n)
    read('groups', {}, 'head', n=n, columns=['v'], filter=['>', v, S(7)])
for indices in ([], [0], [12, 0, 4, 0], [13], [-1]):
    read('groups', {}, 'take', indices=indices)
read('groups', {}, 'take', indices=[2, 0], filter=['>', v, S(7)])
read('groups', {}, 'filtered', where=['>', v, S(3)], filter=['<', v, S(6)])
read('groups', {}, 'filtered', where=['>', v, S(3)])
read('groups', {}, 'filtered_fragments', filter=['>', v, S(3)])
read('groups', {}, 'sort', by=[['v', 'descending']])
read('groups', {}, 'sort', by=[['zz', 'ascending']])
for schema in ('reordered', 'required', 'retyped'):
    read('groups', {}, 'replace', schema=schema)

def read_table(name, paths=None, **args):
    def call():
        given = dict(args)
        given['columns'] = given.get('columns')
        if 'filters' in given:
            given['filters'] = E(given['filters'][1]) if given['filters'][0] == 'expression' else [
                [tuple(c) for c in f] if isinstance(f[0], list) else tuple(f) for f in given['filters']]
        if 'schema' in given:
            given['schema'] = SCHEMAS[given['schema']]
        source = [f'{BASE}/{name}/{p}' for p in paths] if isinstance(paths, list) else f'{BASE}/{name}' + (f'/{paths}' if paths else '')
        return table_id(pq.read_table(source, use_threads=False, **given))
    add('read_table', f'{name} {paths} {json.dumps(args)}', call, tree=name, paths=paths, args=args)


for args in [{}, {'columns': ['v']}, {'columns': ['s', 'v']}, {'filters': [['y', '=', 2021]]}, {'filters': [['y', '>', 2020], ['v', '<', 5]]},
             {'filters': [[['y', '=', 2020]], [['v', '=', 13]]]}, {'filters': [['s', 'in', ['a']]], 'columns': ['v']}, {'filters': [['s', 'not in', ['a']]]},
             {'filters': ['expression', ['>', v, S(2)]]}, {'partitioning': None}, {'schema': 'narrow'}, {'columns': ['zz']}, {'filters': [['zz', '=', 1]]},
             {'filters': [['v', '~', 1]]}]:
    read_table('hive', **args)
read_table('hive', 'y=2021/s=a/p.parquet')
read_table('hive', ['y=2021/s=a/p.parquet', 'y=2020/s=a/p.parquet'])
read_table('plain', 'a.parquet', filters=['expression', ['==', ['call', 'utf8_upper', F('s')], S('Z')]])
read_table('plain', 'a.parquet', schema='text')
read_table('plain', 'no.parquet')
read_table('hidden')
read_table('hidden', ignore_prefixes=['ok'])

# --------------------------------------------------------- partitioning --

for spec in [{'schema': 'part'}, {'schema': 'part', 'flavor': 'hive'}, {'schema': 'part', 'flavor': 'filename'},
             {'schema': 'part', 'segment_encoding': 'none'}, {'schema': 'part', 'null_fallback': 'N'}]:
    for path in ['', '/2020', '/2020/a', '/2020/a/x.parquet', '/x/a/f', '/1/a%20b/c/f', 'y=1/s=a%20b/f', 'y=1/s=%zz/a', 'a/y=1', 'Y=1/f', 'y=1/y=2/f',
                 's=a/q=3/f', 'y=__HIVE_DEFAULT_PARTITION__/f', 'y=N/f', 'y=q/f', 'y=1=2/f', '2020_a_', '/q/2020_a_x.parquet', '2020_', '2020', '_a_x', '2020_a_b_x']:
        add('partitioning', f'{json.dumps(spec)} parse {path}', lambda: str(P(spec).parse(path)), spec=spec, op='parse', path=path)
    for e in [['&', ['==', y, S(2020)], ['==', F('s'), S('a b/c')]], ['==', y, S(1)], ['==', F('s'), S('a')], ['>', y, S(1)], ['is_null', y, False],
              ['&', ['==', y, S(1)], ['is_null', F('s'), False]], ['&', ['==', y, S(1)], ['==', v, S(3)]], ['==', y, S('x')], ['==', y, S(1, 'int8')], ['==', y, S('7')],
              ['==', S(4), y], S(True), ['|', ['==', y, S(1)], ['==', F('s'), S('a')]], ['&', ['==', F('s'), S("!*'()~é")], ['==', y, S(-1)]]]:
        add('partitioning', f'{json.dumps(spec)} format {json.dumps(e)}', lambda: list(P(spec).format(E(e))), spec=spec, op='format', tree=e)
for spec in [{}, {'flavor': 'filename'}, {'flavor': 'zz'}, {'schema': 'part', 'field_names': ['a']}, {'flavor': 'hive', 'field_names': ['a']}]:
    add('partitioning', f'{json.dumps(spec)} make', lambda: type(P(spec)).__name__, spec=spec, op='make')

# -------------------------------------------------------------- writing --

SALES = T({'y': [1, 2, 1, None, 2], 's': ['a', 'b', 'a', 'c/d', None], 'v': [1, 2, 3, 4, 5]})
KEYS = {
    'float': T({'k': [1.5, 2.0], 'v': [1, 2]}),
    'timestamp': T({'k': pa.array([0, 86400000], pa.timestamp('ms')), 'v': [1, 2]}),
    'date': T({'k': pa.array([0, 1], pa.date32()), 'v': [1, 2]}),
    'bool': T({'k': [True, False], 'v': [1, 2]}),
    'dict': T({'k': pa.array(['a', 'b']).dictionary_encode(), 'v': [1, 2]}),
    'list': T({'k': [[1]], 'v': [1]}),
    'struct': T({'k': [{'a': 1}], 'v': [1]}),
    'text': T({'k': ['a/b', 'c d', 'é', '%', "!*'()", '~'], 'v': list(range(6))}),
    'empty_text': T({'k': ['', 'a'], 'v': [1, 2]}),
    'decimal': T({'k': pa.array(['1.50', '2.00']).cast(pa.decimal128(10, 2)), 'v': [1, 2]}),
    'only': T({'k': [1, 2]}),
}
TEN = T({'v': list(range(10))})


def wrote(table, args, before):
    target = tempfile.mkdtemp(dir=BASE)
    for path in before:
        full = Path(target, path)
        full.parent.mkdir(parents=True, exist_ok=True)
        full.write_bytes(b'old')
    args = dict(args)
    if 'partitioning' in args:
        args['partitioning'] = P(args['partitioning'])
    ds.write_dataset(table, target, **args)
    out = {}
    for path in sorted(p.relative_to(target).as_posix() for p in Path(target).rglob('*') if p.is_file()):
        full = Path(target, path)
        if full.read_bytes() == b'old':
            out[path] = 'old'
        elif args.get('format') == 'parquet':
            meta = pq.read_metadata(full)
            out[path] = {'rows': table_id(pq.ParquetFile(full).read()),
                         'groups': [meta.row_group(i).num_rows for i in range(meta.num_row_groups)]}
        elif args.get('format') == 'csv':
            out[path] = full.read_text()
        else:
            out[path] = {'rows': table_id(pa.ipc.open_file(full).read_all())}
    return out


def write(name, table, before=(), **args):
    args = {'format': 'parquet', **args}
    add('write', f'{name} {json.dumps(args)}', lambda: wrote(table, args, before),
        table=table_id(table), args=args, before=list(before))


for flavor in (None, 'hive', 'filename'):
    extra = {'partitioning_flavor': flavor} if flavor else {}
    write('sales', SALES, partitioning=['y'], **extra)
    write('sales', SALES, partitioning=['y', 's'], **extra)
    write('sales', SALES.slice(0, 3), partitioning=['y', 's'], **extra)
    for name, table in KEYS.items():
        write(name, table, partitioning=['k'], **extra)
write('sales', SALES, partitioning={'schema': 'part', 'flavor': 'hive'})
write('sales', SALES, partitioning={'schema': 'part16', 'flavor': 'hive'})
write('sales', SALES, partitioning={'schema': 'part', 'null_fallback': 'N'})
write('sales', SALES, partitioning={'schema': 'part', 'flavor': 'hive'}, partitioning_flavor='hive')
write('sales', SALES, partitioning=['zz'])
write('sales', SALES, partitioning=['y'], max_partitions=2)
write('sales', SALES, partitioning=['y'], partitioning_flavor='zz')
write('ten', TEN)
write('ten', TEN.slice(0, 0))
for args in [{'max_rows_per_group': 4}, {'max_rows_per_group': 4, 'min_rows_per_group': 4}, {'max_rows_per_file': 4, 'max_rows_per_group': 4},
             {'max_rows_per_file': 5, 'max_rows_per_group': 2}, {'max_rows_per_file': 4}, {'min_rows_per_group': 5, 'max_rows_per_group': 4},
             {'basename_template': 'x{i}y'}, {'basename_template': 'xy'}, {'basename_template': 'a/{i}'}, {'create_dir': False},
             {'existing_data_behavior': 'zz'}, {'format': 'ipc'}, {'format': 'arrow'}, {'format': 'feather'}, {'format': 'csv'}, {'format': 'json'}, {'format': 'orc'}, {'format': 'zz'}]:
    write('ten', TEN, **args)
OLD = ['part-0.parquet', 'other.parquet', '1/old.parquet', '9/old.parquet']
for behavior in ('error', 'overwrite_or_ignore', 'delete_matching'):
    write('old', SALES, OLD, existing_data_behavior=behavior)
    write('old', SALES.slice(0, 3), OLD, partitioning=['y'], existing_data_behavior=behavior)

shutil.rmtree(BASE)
text = json.dumps({'pyarrow': pa.__version__, 'tables': TABLES, 'trees': TREES,
                   'schemas': {k: stream(s.empty_table()) for k, s in SCHEMAS.items()},
                   'cases': CASES}, indent=0, ensure_ascii=False)
OUT.write_text(text.replace(BASE, '$') + '\n')
print(f'{OUT}: {len(CASES)} cases, {OUT.stat().st_size} bytes')
