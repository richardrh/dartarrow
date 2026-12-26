#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.parquet reading.

Each case holds a Parquet file, how to read it and what PyArrow reads, as an
Arrow IPC stream. Files come from PyArrow itself, over types, encodings,
compression, page formats and random nesting, and from other writers
(fixtures/parquet_testing, see its README).

    .venv/bin/python tool/conformance/oracle_parquet.py
"""
import base64
import decimal
import io
import json
import math
import random
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

OUT = Path('test/conformance/fixtures/parquet_pyarrow.json')
FOREIGN = Path('test/conformance/fixtures/parquet_testing')
D = decimal.Decimal
decimal.getcontext().prec = 80  # The default rounds decimal128's maximum.
CASES = []
FILES = []


def stream(table):
    sink = io.BytesIO()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table.combine_chunks())
    return base64.b64encode(sink.getvalue()).decode()


def write(table, **options):
    sink = io.BytesIO()
    pq.write_table(table, sink, **options)
    return sink.getvalue()


def file(data):
    """The index of a file in the fixture, or the path of a stored one."""
    if isinstance(data, Path):
        return data.as_posix()
    encoded = base64.b64encode(data).decode()
    if encoded not in FILES:
        FILES.append(encoded)
    return FILES.index(encoded)


def read_file(source, arguments):
    f = pq.ParquetFile(source, read_dictionary=arguments.get('readDictionary'))
    columns = arguments.get('columns')
    try:
        return f.read(columns=columns)
    except pa.ArrowNotImplementedError as e:
        # PyArrow reads nested dictionaries only one row group at a time.
        if 'Nested data conversions' not in str(e):
            raise
        return pa.concat_tables(
            f.read_row_group(i, columns=columns) for i in range(f.num_row_groups))


READ = {
    'file': read_file,
    'groups': lambda b, a: pq.ParquetFile(b).read_row_groups(
        a['rowGroups'], columns=a.get('columns')),
    'batches': lambda b, a: list(pq.ParquetFile(b).iter_batches(
        a['batchSize'], row_groups=a.get('rowGroups'), columns=a.get('columns'))),
    'table': lambda b, a: pq.read_table(
        b, columns=a.get('columns'),
        filters=conditions(a['filters']) if 'filters' in a else None),
}


def conditions(filters):
    if filters and isinstance(filters[0][0], list):
        return [conditions(f) for f in filters]
    return [tuple(f) for f in filters]


def case(name, data, how='file', **arguments):
    try:
        source = data if isinstance(data, Path) else io.BytesIO(data)
        result = READ[how](source, arguments)
        if how == 'batches':
            schema = pq.ParquetFile(source).schema_arrow
            lengths = [len(b) for b in result]
            table = pa.Table.from_batches(result) if result else schema.empty_table()
            expected = {'value': stream(table), 'lengths': lengths}
        else:
            expected = {'value': stream(result), 'rows': result.num_rows}
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    CASES.append({'id': name, 'file': file(data), 'how': how,
                  'arguments': arguments, 'expected': expected})


# ---------------------------------------------------------------- types

NAN, INF = math.nan, math.inf
INTS = {8: [-128, 127], 16: [-2**15, 2**15 - 1], 32: [-2**31, 2**31 - 1], 64: [-2**63, 2**63 - 1]}
TEXT = ['', 'a', 'héllo', 'a longer value than twelve bytes', '日本', 'a']


def values(t):
    """Distinctive valid values of a primitive type."""
    if pa.types.is_null(t):
        return [None]
    if pa.types.is_boolean(t):
        return [True, False]
    if pa.types.is_signed_integer(t):
        return [0, 1, -1] + INTS[t.bit_width]
    if pa.types.is_unsigned_integer(t):
        return [0, 1, 2**t.bit_width - 1, 2**(t.bit_width - 1)]
    if pa.types.is_floating(t):
        return [0.0, -0.0, 1.5, -2.25, INF, -INF, NAN]
    if pa.types.is_decimal(t):
        top = D(10**t.precision - 1).scaleb(-t.scale)
        unit = D(1).scaleb(-t.scale)
        return [D(0), unit, -unit, top, -top, unit * 1234]
    if pa.types.is_string(t) or pa.types.is_large_string(t) or pa.types.is_string_view(t):
        return TEXT
    if pa.types.is_fixed_size_binary(t):
        return [bytes([i]) * t.byte_width for i in (0, 1, 255)]
    if pa.types.is_binary(t) or pa.types.is_large_binary(t) or pa.types.is_binary_view(t):
        return [x.encode() + b'\xff\x00' for x in TEXT] + [b'']
    raise TypeError(t)


def column(t, seed=0, n=40, nulls=0.25):
    """`n` rows of type `t`; temporal types are reinterpreted integers."""
    rng = random.Random(f'{t}{seed}')
    if isinstance(t, pa.DictionaryType):
        encoded = column(t.value_type, seed, n, nulls).dictionary_encode()
        return pa.DictionaryArray.from_arrays(
            encoded.indices.cast(t.index_type), encoded.dictionary, ordered=t.ordered)
    if isinstance(t, pa.BaseExtensionType):
        return pa.ExtensionArray.from_storage(t, column(t.storage_type, seed, n, nulls))
    if pa.types.is_temporal(t):
        storage = pa.int32() if t.bit_width == 32 else pa.int64()
        day = {'s': 86400, 'ms': 86400000, 'us': 86400000000, 'ns': 86400000000000}
        if pa.types.is_time(t):
            pool = [0, 1, day[t.unit] - 1]
        elif pa.types.is_date64(t):
            pool = [0, 86400000, -86400000 * 3]
        elif pa.types.is_date32(t):
            pool = [0, 1, -1, 20000, 2**31 - 1]
        else:
            pool = [0, 1, -1, 1700000000123, -(10**12)]
        raw = [None if rng.random() < nulls else rng.choice(pool) for _ in range(n)]
        return pa.array(raw, storage).cast(t)
    pool = values(t)
    return pa.array([None if rng.random() < nulls else rng.choice(pool) for _ in range(n)], t)


ZONES = [None, 'UTC', 'Europe/Oslo', '+02:00']
PRIMITIVE = [
    pa.null(), pa.bool_(), pa.int8(), pa.uint8(), pa.int16(), pa.uint16(),
    pa.int32(), pa.uint32(), pa.int64(), pa.uint64(), pa.float16(),
    pa.float32(), pa.float64(), pa.decimal32(5, 2), pa.decimal64(12, 3),
    pa.decimal128(5, 2), pa.decimal128(20, 4), pa.decimal128(38, 0),
    pa.decimal256(50, 5), pa.decimal256(9, 2), pa.string(), pa.large_string(),
    pa.string_view(), pa.binary(), pa.large_binary(), pa.binary_view(),
    pa.binary(3), pa.date32(), pa.date64(), pa.time32('s'), pa.time32('ms'),
    pa.time64('us'), pa.time64('ns'),
    *[pa.timestamp(u, z) for u in ('s', 'ms', 'us', 'ns') for z in ZONES],
    *[pa.duration(u) for u in ('s', 'ms', 'us', 'ns')],
    pa.dictionary(pa.int8(), pa.string()),
    pa.dictionary(pa.int64(), pa.string(), ordered=True),
    pa.dictionary(pa.uint16(), pa.large_string()),
    pa.dictionary(pa.int32(), pa.binary()),
    pa.dictionary(pa.int32(), pa.int64()),
    pa.uuid(), pa.json_(), pa.bool8(),
]
VARIANTS = {
    'default': {},
    'bare': {'store_schema': False, 'compression': 'none'},
    'v2': {'data_page_version': '2.0', 'compression': 'zstd'},
    'plain': {'use_dictionary': False, 'compression': 'none', 'row_group_size': 17},
}
for t in PRIMITIVE:
    nullable = pa.table({'c': column(t)})
    for label, options in VARIANTS.items():
        case(f'type {t} {label}', write(nullable, **options))
    if not pa.types.is_null(t):
        required = pa.table([column(t, nulls=0)], schema=pa.schema([pa.field('c', t, False)]))
        case(f'type {t} required', write(required))
    empty = pa.table({'c': column(t, n=0)})
    case(f'type {t} empty', write(empty))
    case(f'type {t} all null', write(pa.table({'c': pa.nulls(5, t)})))

# ------------------------------------------------------------ encodings

ENCODINGS = {
    'RLE': [pa.bool_()],
    'DELTA_BINARY_PACKED': [pa.int8(), pa.int32(), pa.uint32(), pa.int64(), pa.timestamp('us')],
    'DELTA_LENGTH_BYTE_ARRAY': [pa.string(), pa.binary(), pa.large_string()],
    'DELTA_BYTE_ARRAY': [pa.string(), pa.binary(), pa.binary(3), pa.decimal128(20, 4)],
    'BYTE_STREAM_SPLIT': [pa.int32(), pa.int64(), pa.float16(), pa.float32(), pa.float64(),
                          pa.binary(3), pa.decimal128(20, 4)],
}
for encoding, types in ENCODINGS.items():
    for t in types:
        for nulls in (0, 0.3):
            table = pa.table({'c': column(t, n=300, nulls=nulls)})
            for version in ('1.0', '2.0'):
                case(f'encoding {encoding} {t} nulls={nulls} v{version}',
                     write(table, use_dictionary=False, column_encoding={'c': encoding},
                           data_page_version=version, data_page_size=256, write_batch_size=50))
rng = random.Random(1)
steps = {
    'constant': [7] * 1000,
    'increasing': list(range(0, 5000, 5)),
    'random': [rng.randrange(-2**63, 2**63) for _ in range(1000)],
    'widths': [rng.randrange(-2**(i % 63), 2**(i % 63)) for i in range(1000)],
    'one': [-5],
}
for name, numbers in steps.items():
    case(f'delta int64 {name}', write(
        pa.table({'c': numbers}), use_dictionary=False,
        column_encoding={'c': 'DELTA_BINARY_PACKED'}))

for codec in ('none', 'snappy', 'gzip', 'zstd', 'lz4', 'brotli'):
    table = pa.table({'i': column(pa.int64(), n=500), 's': column(pa.string(), n=500)})
    for version in ('1.0', '2.0'):
        case(f'codec {codec} v{version}', write(table, compression=codec, data_page_version=version))

# Dictionaries that overflow into plain pages part way, and wide indices.
words = pa.table({'c': [None if i % 7 == 0 else f'word{i % 230}' for i in range(900)]})
overflow = write(words, dictionary_pagesize_limit=400, data_page_size=300, write_batch_size=40)
case('dictionary overflow', overflow)
case('dictionary overflow as dictionary', overflow, readDictionary=['c'])
case('dictionary as dictionary', write(words, row_group_size=400), readDictionary=['c'])
case('dictionary of numbers ignored', write(pa.table({'c': [1, 1]})), readDictionary=['c'])
case('dictionary overflow stored', write(
    pa.table({'c': words['c'].dictionary_encode()}),
    dictionary_pagesize_limit=400, data_page_size=300, write_batch_size=40))
for t in (pa.decimal128(5, 2), pa.decimal128(15, 2), pa.decimal256(9, 2), pa.decimal32(5, 2)):
    case(f'integer decimal {t}', write(
        pa.table({'c': column(t)}), store_decimal_as_integer=True))
runs = [i // 40 % 3 if i % 400 < 200 else i % 5 for i in range(1200)]
case('mixed runs', write(pa.table({'c': [None if r == 2 else r for r in runs]})))

# Legacy timestamps.
nanos = pa.table({'c': pa.array([0, 1, -1, None, 1700000000123456789], pa.timestamp('ns'))})
case('int96', write(nanos, use_deprecated_int96_timestamps=True))
case('version 1.0', write(pa.table({
    'u32': column(pa.uint32()), 'ns': nanos['c'].take(list(range(5)) * 8),
    'time': column(pa.time64('ns'))}), version='1.0', store_schema=False,
    allow_truncated_timestamps=True, coerce_timestamps='us'))

# --------------------------------------------------------------- nested

LEAVES = [pa.int32(), pa.string(), pa.bool_(), pa.float64(), pa.dictionary(pa.int32(), pa.string()),
          pa.decimal128(9, 2)]


def random_type(rng, depth):
    if depth == 0 or rng.random() < 0.2:
        return rng.choice(LEAVES)
    inner = lambda: random_type(rng, depth - 1)  # noqa: E731
    nullable = rng.random() < 0.8
    kind = rng.randrange(7)
    if kind < 2:
        return pa.list_(pa.field('item', inner(), nullable))
    if kind == 2:
        return rng.choice([pa.large_list, pa.list_view, pa.large_list_view])(inner())
    if kind == 3:
        return pa.map_(rng.choice([pa.string(), pa.int32()]), inner())
    if kind == 4:
        return pa.list_(pa.field('item', inner(), nullable), 2)
    # PyArrow fails on required fixed-size lists inside null structs.
    fields = [(inner(), rng.random() < 0.7) for _ in range(rng.randrange(1, 4))]
    return pa.struct([pa.field(f'f{i}', t, null or pa.types.is_fixed_size_list(t))
                      for i, (t, null) in enumerate(fields)])


def random_value(rng, t, nullable=True):
    if nullable and rng.random() < 0.2:
        return None
    if isinstance(t, pa.DictionaryType):
        t = t.value_type
    if pa.types.is_fixed_size_list(t):
        return [random_value(rng, t.value_type, t.value_field.nullable) for _ in range(t.list_size)]
    if pa.types.is_map(t):
        size = rng.choice([0, 1, 1, 2, 3])
        return [(random_value(rng, t.key_type, False), random_value(rng, t.item_type))
                for _ in range(size)]
    if pa.types.is_nested(t) and not pa.types.is_struct(t):
        size = rng.choice([0, 1, 2, 5])
        return [random_value(rng, t.value_type, t.value_field.nullable) for _ in range(size)]
    if pa.types.is_struct(t):
        return {f.name: random_value(rng, f.type, f.nullable) for f in t}
    return rng.choice([v for v in values(t) if v == v])


def random_nested(seed, n=30):
    rng = random.Random(seed)
    t = random_type(rng, 1 + seed % 4)
    nullable = rng.random() < 0.8
    rows = [random_value(rng, t, nullable) for _ in range(n)]
    return pa.table([pa.array(rows, t)], schema=pa.schema([pa.field('c', t, nullable)]))


def nested_cases(seeds):
    for seed in seeds:
        try:
            table = random_nested(seed)
            table.validate(full=True)
            data = write(table, row_group_size=13 if seed % 3 else 100,
                         data_page_size=64 if seed % 2 else 2**20, write_batch_size=4,
                         data_page_version='2.0' if seed % 5 == 0 else '1.0',
                         store_schema=seed % 4 != 0)
        except (pa.ArrowNotImplementedError, pa.ArrowInvalid):
            continue
        case(f'nested {seed} {table.schema.field(0).type}', data)


nested_cases(range(160))

# ------------------------------------------------------------ selection

shape = pa.table({
    'a': pa.array(range(10)),
    's': [None if i == 3 else {'x': i, 'y': {'z': str(i), 'w': None if i % 2 else i}}
          for i in range(10)],
    'l': [None if i == 4 else [{'p': i, 'q': 2}] * (i % 3) for i in range(10)],
    'd.e': pa.array([1.5, None] * 5),
    'k': ['x', 'y', None, 'z', 'x'] * 2,
}, metadata={'made': 'by hand'})
data = write(shape, row_group_size=4)
for columns in (['a'], ['k', 'a'], ['s'], ['s.x'], ['s.y'], ['s.y.z', 'a'], ['s.x', 's.y.w'],
                ['l'], ['d.e'], ['a', 'a'], [], ['zz'], ['d'], ['l.p'], ['s.zz'], ['a.b']):
    for how in ('file', 'table'):
        if how == 'file' and columns in (['a', 'a'],):
            continue
        case(f'columns {columns} {how}', data, how, columns=columns)
for groups in ([], [0], [2, 0], [1, 1], [3], [-1]):
    case(f'row groups {groups}', data, 'groups', rowGroups=groups)
case('row groups and columns', data, 'groups', rowGroups=[1], columns=['k', 's.x'])
for size in (1, 3, 4, 6, 10, 100):
    case(f'batches {size}', data, 'batches', batchSize=size)
case('batches of a selection', data, 'batches', batchSize=5, rowGroups=[2, 0], columns=['a'])
case('batches size 0', data, 'batches', batchSize=0)
for filters in (
        [['a', '>', 5]], [['a', '<=', 2], ['k', '=', 'x']], [['a', '==', 3]], [['a', '!=', 3]],
        [['k', 'in', ['x', 'z']]], [['k', 'not in', ['x', 'z']]], [['a', 'in', []]],
        [['k', '>=', 'y']], [['a', '>', 100]], [['zz', '=', 1]],
        [[['a', '<', 1]], [['a', '>', 8], ['k', '=', 'x']], [['k', '=', 'z']]]):
    case(f'filter {filters}', data, 'table', filters=filters)
case('filter and columns', data, 'table', filters=[['a', '>', 6]], columns=['k', 's.x'])

ids = pa.schema([
    pa.field('a', pa.int32(), False, {'PARQUET:field_id': '7', 'note': 'n'}),
    pa.field('b', pa.struct([pa.field('c', pa.string(), metadata={'PARQUET:field_id': '9'})])),
], {'k': 'v'})
for store in (True, False):
    case(f'field ids store={store}', write(
        pa.table({'a': [1], 'b': [{'c': 'x'}]}, schema=ids), store_schema=store))

# ----------------------------------------------------- broken and foreign

for name, broken in {
    'empty': b'', 'short': b'PAR1', 'not parquet': b'hello, this is not parquet',
    'encrypted footer': data[:-4] + b'PARE', 'cut': data[:len(data) // 2],
    'footer too long': data[:-8] + (2**31).to_bytes(4, 'little') + b'PAR1',
}.items():
    case(f'broken {name}', broken)
for path in sorted(FOREIGN.glob('*.parquet')):
    case(f'foreign {path.stem}', path)


def describe(data):
    meta = pq.ParquetFile(io.BytesIO(data)).metadata
    return {
        'file': file(data), 'createdBy': meta.created_by, 'numRows': meta.num_rows,
        'numRowGroups': meta.num_row_groups, 'numColumns': meta.num_columns,
        'formatVersion': meta.format_version, 'serializedSize': meta.serialized_size,
        'rowGroups': [{
            'numRows': group.num_rows, 'totalByteSize': group.total_byte_size,
            'columns': [{
                'pathInSchema': c.path_in_schema, 'physicalType': c.physical_type,
                'numValues': c.num_values, 'compression': c.compression,
                'encodings': sorted(set(c.encodings)),
                'totalCompressedSize': c.total_compressed_size,
                'totalUncompressedSize': c.total_uncompressed_size,
                'dataPageOffset': c.data_page_offset,
                'dictionaryPageOffset': c.dictionary_page_offset,
            } for c in map(group.column, range(group.num_columns))],
        } for group in map(meta.row_group, range(meta.num_row_groups))],
    }


if __name__ == '__main__':
    METADATA = [describe(data), describe(write(shape, compression='none', version='1.0'))]
    OUT.write_text(
        '{"pyarrow": "%s",\n"files": [\n%s\n],\n"metadata": %s,\n"cases": [\n%s\n]}\n' % (
            pa.__version__, ',\n'.join(map(json.dumps, FILES)), json.dumps(METADATA),
            ',\n'.join(json.dumps(c, ensure_ascii=False) for c in CASES)))
    print(len(CASES), 'cases', len(FILES), 'files', OUT.stat().st_size, 'bytes')
