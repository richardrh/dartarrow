#!/usr/bin/env python3
"""PyArrow checks the Parquet files that dartarrow writes.

    .venv/bin/python tool/conformance/parquet_interop.py prepare DIR [--random N]
    dart run tool/conformance/parquet_interop.dart DIR
    .venv/bin/python tool/conformance/parquet_interop.py verify DIR

`prepare` writes each case's table as an Arrow IPC stream and its writer
options to DIR/cases.json; the Dart tool writes DIR/<id>.parquet with them
(or DIR/<id>.error naming the error class). `verify` has PyArrow read every
file with full validation and page checksums, and compares values, Arrow and
Parquet schemas, key-value metadata, row groups, encodings, statistics,
dictionary pages, page indexes and Bloom filters against the file PyArrow
writes from the same table and options. `--random N` adds N random nested
tables.
"""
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

D = decimal.Decimal
decimal.getcontext().prec = 80
CASES = {}

# Deliberate differences: what PyArrow writes but this package refuses.
DART_ERRORS = {
    'codec brotli': 'ArrowNotImplementedError',  # No pure-Dart Brotli.
    'error codec foo': 'ArgumentError',  # PyArrow's ArrowException has no class.
}


def case(name, table, **options):
    assert name not in CASES, name
    CASES[name] = (table, options)


# ---------------------------------------------------------------- tables

NAN, INF = math.nan, math.inf
INTS = {8: [-128, 127], 16: [-2**15, 2**15 - 1], 32: [-2**31, 2**31 - 1], 64: [-2**63, 2**63 - 1]}
TEXT = ['', 'a', 'héllo', 'a longer value than twelve bytes', '日本', 'a', 'zz']


def values(t):
    if pa.types.is_null(t):
        return [None]
    if pa.types.is_boolean(t):
        return [True, False]
    if pa.types.is_signed_integer(t):
        return [0, 1, -1, 7] + INTS[t.bit_width]
    if pa.types.is_unsigned_integer(t):
        return [0, 1, 2**t.bit_width - 1, 2**(t.bit_width - 1), 5]
    if pa.types.is_floating(t):
        return [0.0, -0.0, 1.5, -2.25, INF, -INF, NAN, 3.0]
    if pa.types.is_decimal(t):
        top = D(10**t.precision - 1).scaleb(-t.scale)
        unit = D(1).scaleb(-t.scale)
        return [D(0), unit, -unit, top, -top, unit * 1234]
    if pa.types.is_string(t) or pa.types.is_large_string(t) or pa.types.is_string_view(t):
        return TEXT
    if pa.types.is_fixed_size_binary(t):
        return [bytes([i]) * t.byte_width for i in (0, 1, 255, 128)]
    if pa.types.is_binary(t) or pa.types.is_large_binary(t) or pa.types.is_binary_view(t):
        return [x.encode() + b'\xff\x00' for x in TEXT] + [b'']
    raise TypeError(t)


def column(t, seed=0, n=40, nulls=0.25):
    rng = random.Random(f'{t}{seed}{n}')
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
            pool = [0, 1, day[t.unit] - 1, 1000]
        elif pa.types.is_date64(t):
            pool = [0, 86400000, -86400000 * 3]
        elif pa.types.is_date32(t):
            pool = [0, 1, -1, 20000, 2**31 - 1]
        else:
            pool = [0, 1000000, -1000000, 1700000000123000, -(10**12)]
        raw = [None if rng.random() < nulls else rng.choice(pool) for _ in range(n)]
        return pa.array(raw, storage).cast(t)
    pool = values(t)
    return pa.array([None if rng.random() < nulls else rng.choice(pool) for _ in range(n)], t)


ZONES = [None, 'UTC', '+02:00']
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
    'plain': {'use_dictionary': False, 'compression': 'gzip', 'row_group_size': 17},
    'v1.0': {'version': '1.0', 'store_schema': False},
    'v2.4': {'version': '2.4'},
}
for t in PRIMITIVE:
    table = pa.table({'c': column(t)})
    for label, options in VARIANTS.items():
        case(f'type {t} {label}', table, **options)
    if not pa.types.is_null(t):
        required = pa.table([column(t, nulls=0)], schema=pa.schema([pa.field('c', t, False)]))
        case(f'type {t} required', required)
        case(f'type {t} sliced', pa.table({'c': column(t, n=60).slice(7, 30)}))
        chunks = pa.chunked_array([column(t, 1, 20), column(t, 2, 0), column(t, 3, 30)], t)
        case(f'type {t} chunked', pa.table({'c': chunks}), row_group_size=25)
    case(f'type {t} empty', pa.table({'c': column(t, n=0)}))
    case(f'type {t} all null', pa.table({'c': pa.nulls(5, t)}))
    case(f'type {t} page index', table, write_page_index=True, data_page_size=64,
         write_batch_size=8)

for t in (pa.month_day_nano_interval(), pa.struct([]),
          pa.dictionary(pa.int8(), pa.list_(pa.int8())),
          pa.run_end_encoded(pa.int32(), pa.int8()), pa.dense_union([pa.field('a', pa.int8())])):
    case(f'error type {t}', pa.table({'c': pa.nulls(1, t) if not pa.types.is_struct(t)
                                      else pa.array([{}], t)}))

# ------------------------------------------------------------ encodings

ENCODINGS = {
    'PLAIN': [pa.bool_(), pa.int32(), pa.float64(), pa.string(), pa.binary(3), pa.decimal128(20, 4)],
    'RLE': [pa.bool_(), pa.int32()],
    'DELTA_BINARY_PACKED': [pa.int8(), pa.int32(), pa.uint32(), pa.int64(), pa.uint64(),
                            pa.timestamp('us'), pa.string()],
    'DELTA_LENGTH_BYTE_ARRAY': [pa.string(), pa.binary(), pa.large_string(), pa.int32()],
    'DELTA_BYTE_ARRAY': [pa.string(), pa.binary(), pa.binary(3), pa.decimal128(20, 4)],
    'BYTE_STREAM_SPLIT': [pa.int32(), pa.int64(), pa.float16(), pa.float32(), pa.float64(),
                          pa.binary(3), pa.decimal128(20, 4), pa.string()],
}
for encoding, types in ENCODINGS.items():
    for t in types:
        for nulls in (0, 0.3):
            table = pa.table({'c': column(t, n=300, nulls=nulls)})
            for version in ('1.0', '2.0'):
                case(f'encoding {encoding} {t} nulls={nulls} v{version}', table,
                     use_dictionary=False, column_encoding={'c': encoding},
                     data_page_version=version, data_page_size=256, write_batch_size=50)
rng = random.Random(1)
for name, numbers in {
    'constant': [7] * 1000,
    'increasing': list(range(0, 5000, 5)),
    'random': [rng.randrange(-2**63, 2**63) for _ in range(1000)],
    'widths': [rng.randrange(-2**(i % 63), 2**(i % 63)) for i in range(1000)],
    'one': [-5],
    'extremes': [-2**63, 2**63 - 1] * 70,
}.items():
    case(f'delta int64 {name}', pa.table({'c': numbers}), use_dictionary=False,
         column_encoding='DELTA_BINARY_PACKED')
for options in ({'use_dictionary': True, 'column_encoding': 'PLAIN'},
                {'use_dictionary': False, 'column_encoding': 'RLE_DICTIONARY'},
                {'use_dictionary': False, 'column_encoding': 'FOO'},
                {'use_dictionary': False, 'column_encoding': 'PLAIN', 'use_byte_stream_split': True},
                {'version': '2.0'}, {'data_page_version': '3.0'}, {'coerce_timestamps': 'ns'},
                {'row_group_size': 0},
                {'compression': 'snappy', 'compression_level': 3},
                {'bloom_filter_options': {'c': {'fpp': 2.0}}},
                {'bloom_filter_options': {'c': {'ndv': 0}}}):
    case(f'error option {options}', pa.table({'c': [1, 2]}), **options)
case('error codec foo', pa.table({'c': [1]}), compression='foo')

# ---------------------------------------------------------- compression

table = pa.table({'i': column(pa.int64(), n=500), 's': column(pa.string(), n=500)})
for codec in ('none', 'snappy', 'gzip', 'zstd', 'lz4', 'lz4_raw', 'brotli'):
    for version in ('1.0', '2.0'):
        case(f'codec {codec} v{version}', table, compression=codec, data_page_version=version)
case('codec per column', table, compression={'i': 'gzip', 's': 'zstd'})
case('codec level', table, compression='zstd', compression_level=7)
case('codec level per column', table, compression='gzip', compression_level={'i': 1})

# ---------------------------------------------------------------- options

words = pa.table({'c': [None if i % 7 == 0 else f'word{i % 230}' for i in range(900)]})
case('dictionary overflow', words, dictionary_pagesize_limit=400, data_page_size=300,
     write_batch_size=40)
case('dictionary overflow v1.0', words, dictionary_pagesize_limit=400, version='1.0')
case('dictionary overflow v2 pages', words, dictionary_pagesize_limit=400,
     data_page_version='2.0', write_batch_size=40)
case('dictionary limit 0', words, dictionary_pagesize_limit=0)
case('dictionary stored', pa.table({'c': words['c'].dictionary_encode()}))
case('dictionary sliced', pa.table({'c': pa.DictionaryArray.from_arrays([0, 0, 2], ['b', 'a', 'c'])}))
two = pa.table({'a': column(pa.int64(), n=100), 'b': column(pa.string(), n=100),
                'c': column(pa.float64(), n=100)})
case('dictionary list', two, use_dictionary=['b'])
case('statistics list', two, write_statistics=['a', 'c'])
case('statistics off', two, write_statistics=False)
case('byte stream split', two, use_byte_stream_split=True)
case('byte stream split no dictionary', two, use_byte_stream_split=True, use_dictionary=False)
case('byte stream split list', two, use_byte_stream_split=['c'], use_dictionary=['b'])
case('page index', two, write_page_index=True, data_page_size=100, write_batch_size=10)
case('page index v2', two, write_page_index=True, data_page_version='2.0', max_rows_per_page=13)
case('checksums', two, write_page_checksum=True, data_page_size=100)
case('checksums v2', two, write_page_checksum=True, data_page_version='2.0')
case('sorting', two, sorting_columns=[[1, True, False], [0, False, True]])
case('bloom', two, bloom_filter_options={'a': True, 'b': {'ndv': 10, 'fpp': 0.1},
                                         'c': {'ndv': 5000}})
case('bloom unknown column', two, bloom_filter_options={'zz': True})
case('rows per page', two, max_rows_per_page=7)
case('small pages', two, data_page_size=1, write_batch_size=3)
case('row groups', two, row_group_size=33)
case('row group negative', two, row_group_size=-1)
case('compliant nested off', pa.table({
    'l': [[1, 2], None, []],
    'm': pa.array([[('a', 1)], None, []], pa.map_(pa.string(), pa.int64()))}),
     use_compliant_nested_type=False)
case('time adjusted', pa.table({'t': pa.array([1, 2], pa.time64('us')),
                                't2': pa.array([1, 2], pa.time32('ms'))}),
     write_time_adjusted_to_utc=True)
nanos = pa.table({'c': pa.array([0, 1, -1, None, 1700000000123456789], pa.timestamp('ns')),
                  's': pa.array([0, 1, -1, None, 5], pa.timestamp('s', 'UTC'))})
case('int96', nanos, use_deprecated_int96_timestamps=True)
case('int96 v1.0', nanos, use_deprecated_int96_timestamps=True, version='1.0')
case('coerce ms', nanos, coerce_timestamps='ms', allow_truncated_timestamps=True)
case('coerce us lossy', nanos, coerce_timestamps='us')
case('coerce us truncated', nanos, coerce_timestamps='us', allow_truncated_timestamps=True)
case('implicit us lossy', nanos, version='2.4')
whole = pa.table({'c': pa.array([0, 1000, -2000, None], pa.timestamp('ns'))})
case('implicit us', whole, version='1.0')
case('coerce ms from s', pa.table({'c': pa.array([1, None], pa.timestamp('s'))}), coerce_timestamps='us')
for t in (pa.decimal128(5, 2), pa.decimal128(15, 2), pa.decimal256(9, 2), pa.decimal32(5, 2),
          pa.decimal128(30, 2)):
    case(f'integer decimal {t}', pa.table({'c': column(t)}), store_decimal_as_integer=True)
case('long values', pa.table({'c': ['a' * 5000, 'b'], 'd': ['a' * 3000, 'b' * 5000]}))
case('nan', pa.table({'c': [NAN, 1.0, -0.0, None], 'd': [NAN, NAN, None, None],
                      'e': [0.0, 1.0, None, None], 'f': [-1.0, -0.0, None, None]}))
case('half nan', pa.table({'c': pa.array([NAN, 1.0, -0.0, None, 0.0], pa.float16())}))
case('metadata', pa.table({'c': [1]}, metadata={'a': 'b'}))
case('metadata bare', pa.table({'c': [1]}, metadata={'a': 'b'}), store_schema=False)
ids = pa.schema([
    pa.field('a', pa.int32(), False, {'PARQUET:field_id': '7', 'note': 'n'}),
    pa.field('b', pa.struct([pa.field('c', pa.string(), metadata={'PARQUET:field_id': '9'})])),
], {'k': 'v'})
for store in (True, False):
    case(f'field ids store={store}', pa.table({'a': [1], 'b': [{'c': 'x'}]}, schema=ids),
         store_schema=store)
case('no columns', pa.table({}))
case('no rows', pa.table({'a': pa.array([], pa.int64()), 'l': pa.array([], pa.list_(pa.int8()))}))
case('wide rows', pa.table({f'c{i}': [i, None] for i in range(40)}))
case('large', pa.table({'i': list(range(100000)), 's': [f'v{i % 1000}' for i in range(100000)],
                        'f': [i / 7 for i in range(100000)]}),
     row_group_size=30000)

# --------------------------------------------------------------- nested

LEAVES = [pa.int32(), pa.string(), pa.bool_(), pa.float64(), pa.dictionary(pa.int32(), pa.string()),
          pa.decimal128(9, 2), pa.int8(), pa.uint64(), pa.large_binary(), pa.binary(2),
          pa.timestamp('ms', 'UTC'), pa.date32(), pa.float16(), pa.string_view(), pa.null()]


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
        return pa.list_(pa.field('item', inner(), nullable), rng.choice([1, 2]))
    fields = [(inner(), rng.random() < 0.7) for _ in range(rng.randrange(1, 4))]
    return pa.struct([pa.field(f'f{i}', t, null or pa.types.is_fixed_size_list(t)
                               or pa.types.is_null(t))
                      for i, (t, null) in enumerate(fields)])


def random_value(rng, t, nullable=True):
    if nullable and rng.random() < 0.2:
        return None
    if isinstance(t, pa.DictionaryType):
        t = t.value_type
    if pa.types.is_null(t):
        return None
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
    if pa.types.is_timestamp(t):
        return rng.choice([0, 1000, -5000, 1700000000123])
    if pa.types.is_date(t):
        return rng.choice([0, 1, -1, 20000])
    return rng.choice([v for v in values(t) if v == v])


def random_table(seed):
    rng = random.Random(seed)
    columns = []
    for c in range(rng.randrange(1, 4)):
        t = random_type(rng, 1 + seed % 4)
        nullable = rng.random() < 0.8 or pa.types.is_null(t)
        n = rng.choice([0, 1, 5, 30, 100])
        rows = [random_value(rng, t, nullable) for _ in range(n)]
        columns.append((pa.field(f'c{c}', t, nullable), rows))
    n = min(len(rows) for _, rows in columns)
    schema = pa.schema([f for f, _ in columns])
    table = pa.table([pa.array(rows[:n], f.type) for f, rows in columns], schema=schema)
    if n > 4 and seed % 3 == 0:
        table = table.slice(2, n - 3)
    options = {
        'row_group_size': rng.choice([None, 7, 50]),
        'data_page_size': rng.choice([None, 64]),
        'write_batch_size': rng.choice([None, 3]),
        'data_page_version': rng.choice(['1.0', '2.0']),
        'store_schema': rng.random() < 0.8,
        'use_dictionary': rng.random() < 0.7,
        'compression': rng.choice(['none', 'snappy', 'zstd']),
        'write_page_index': rng.random() < 0.3,
        'max_rows_per_page': rng.choice([None, 5]),
    }
    return table, {k: v for k, v in options.items() if v is not None}


def add_random(count):
    for seed in range(count):
        try:
            table, options = random_table(seed)
            table.validate(full=True)
        except (pa.ArrowNotImplementedError, pa.ArrowInvalid, pa.ArrowTypeError, ValueError):
            continue
        case(f'random {seed}', table, **options)


# ----------------------------------------------------------------- files

def python_options(options):
    options = dict(options)
    if 'sorting_columns' in options:
        options['sorting_columns'] = [pq.SortingColumn(i, descending=d, nulls_first=n)
                                      for i, d, n in options['sorting_columns']]
    return options


def write(table, options):
    sink = io.BytesIO()
    pq.write_table(table, sink, **python_options(options))
    return sink.getvalue()


def read(data):
    """What PyArrow reads, validated, the slow way round as for nested dictionaries."""
    f = pq.ParquetFile(io.BytesIO(data), page_checksum_verification=True)
    try:
        table = f.read()
    except pa.ArrowNotImplementedError as e:
        if 'Nested data conversions' not in str(e):
            raise
        table = pa.concat_tables(f.read_row_group(i) for i in range(f.num_row_groups))
    table.validate(full=True)
    return table


def summary(data):
    f = pq.ParquetFile(io.BytesIO(data))
    meta = f.metadata
    groups = []
    for g in range(meta.num_row_groups):
        group = meta.row_group(g)
        columns = []
        for i in range(group.num_columns):
            c = group.column(i)
            bloom = None
            if c.bloom_filter_offset is not None:
                at = c.bloom_filter_offset
                bloom = data[at:at + c.bloom_filter_length].hex()
            columns.append({
                'path': c.path_in_schema, 'physical': c.physical_type,
                'values': c.num_values, 'compression': c.compression,
                'encodings': sorted(set(c.encodings)),
                'statistics': statistics(c.statistics) if c.is_stats_set else None,
                'dictionary': c.has_dictionary_page,
                'column index': c.has_column_index, 'offset index': c.has_offset_index,
                'bloom': bloom,
            })
        groups.append({'rows': group.num_rows, 'columns': columns,
                       'sorting': [str(s) for s in group.sorting_columns]})
    kv = dict(meta.metadata or {})
    return {
        'parquet schema': str(meta.schema).split('\n', 1)[1], 'arrow schema': f.schema_arrow.to_string(),
        'version': meta.format_version, 'rows': meta.num_rows, 'groups': groups,
        'metadata': sorted(kv), 'stored schema': kv.get(b'ARROW:schema') is not None,
        'other metadata': {k: v for k, v in kv.items() if k != b'ARROW:schema'},
    }


def prepare(out, count):
    add_random(count)
    out.mkdir(parents=True, exist_ok=True)
    manifest = []
    for i, (name, (table, options)) in enumerate(CASES.items()):
        sink = io.BytesIO()
        with pa.ipc.new_stream(sink, table.schema) as writer:
            writer.write_table(table)
        (out / f'{i}.arrows').write_bytes(sink.getvalue())
        manifest.append({'id': name, 'file': i, 'options': options})
    (out / 'cases.json').write_text(json.dumps(manifest, indent=0))
    print(len(manifest), 'cases in', out)


def decoded(t):
    """[t] without dictionaries."""
    if pa.types.is_dictionary(t):
        return decoded(t.value_type)
    if pa.types.is_struct(t):
        return pa.struct([f.with_type(decoded(f.type)) for f in t])
    if pa.types.is_map(t):
        return pa.map_(t.key_field.with_type(decoded(t.key_type)),
                       t.item_field.with_type(decoded(t.item_type)))
    if pa.types.is_fixed_size_list(t):
        return pa.list_(t.value_field.with_type(decoded(t.value_type)), t.list_size)
    for kind, make in ((pa.types.is_large_list_view, pa.large_list_view),
                       (pa.types.is_list_view, pa.list_view),
                       (pa.types.is_large_list, pa.large_list), (pa.types.is_list, pa.list_)):
        if kind(t):
            return make(t.value_field.with_type(decoded(t.value_type)))
    return t


def nested_dictionary(t, top=True):
    if pa.types.is_dictionary(t):
        return not top
    if pa.types.is_struct(t) or pa.types.is_map(t) or pa.types.is_list(t) or \
            pa.types.is_large_list(t) or pa.types.is_list_view(t) or \
            pa.types.is_large_list_view(t) or pa.types.is_fixed_size_list(t):
        children = [t.field(i).type for i in range(t.num_fields)] if pa.types.is_struct(t) \
            else [t.key_type, t.item_type] if pa.types.is_map(t) else [t.value_type]
        return any(nested_dictionary(c, False) for c in children)
    return False


def equal(a, b):
    """Equal tables; float columns may hold NaN, which equals() refuses."""
    if a.schema != b.schema or a.num_rows != b.num_rows:
        return False
    for x, y in zip(a.columns, b.columns):
        if not x.equals(y):
            try:
                if repr(x.to_pylist()) != repr(y.to_pylist()):
                    return False
            except (ValueError, OverflowError):
                return False
    return True


def statistics(s):
    return {'has_min_max': s.has_min_max, 'min': s.min_raw, 'max': s.max_raw,
            'null_count': s.null_count, 'distinct_count': s.distinct_count,
            'num_values': s.num_values, 'physical_type': s.physical_type,
            'logical_type': str(s.logical_type), 'converted_type': s.converted_type}


def verify(out):
    manifest = json.loads((out / 'cases.json').read_text())
    failures = skipped = unreadable = wrong = 0
    for c in manifest:
        name, i = c['id'], c['file']
        with pa.ipc.open_stream((out / f'{i}.arrows').read_bytes()) as reader:
            table = reader.read_all()
        try:
            expected = write(table, c['options'])
            want_error = None
        except Exception as e:  # noqa: BLE001
            if 'Slicing not implemented for StringView' in str(e):
                skipped += 1  # A PyArrow bug: writing views in small pages.
                continue
            want_error = DART_ERRORS.get(name) or error_class(e)
        want_error = next((v for k, v in DART_ERRORS.items() if name.startswith(k)), want_error)
        error_file = out / f'{i}.error'
        problems = []
        if error_file.exists():
            got = error_file.read_text()
            if got.split(':')[0] != want_error:
                problems.append(f'error {got!r}, expected {want_error}')
        elif want_error:
            problems.append(f'wrote a file, expected {want_error}')
        else:
            data = (out / f'{i}.parquet').read_bytes()
            try:
                actual = read(data)
                try:
                    want = read(expected)
                except (pa.ArrowInvalid, OSError):
                    want = None  # PyArrow cannot read its own file of nested dictionaries.
                    unreadable += 1
                if want is not None and not equal(actual, want) and \
                        repr(actual.to_pylist()) == repr(table.to_pylist()):
                    wrong += 1  # PyArrow misreads its own file; this one holds the table.
                elif want is not None and not equal(actual, want):
                    problems.append(f'values differ:\n{actual}\nvs\n{want}')
                a, b = summary(data), summary(expected)
                if any(nested_dictionary(f.type, False) for f in table.schema):
                    # PyArrow miscounts the nulls of nested dictionaries and takes
                    # bounds from indices under nulls: take the
                    # statistics of the same values without dictionaries.
                    schema = pa.schema([f.with_type(decoded(f.type)) for f in table.schema])
                    plain = pa.table([pa.array(table.column(f.name).to_pylist(), f.type)
                                      for f in schema], schema=schema)
                    stats = summary(write(plain, c['options']))
                    for gb, gs in zip(b['groups'], stats['groups']):
                        for cb, cs in zip(gb['columns'], gs['columns']):
                            cb['statistics'] = cs['statistics']
                for key in b:
                    if key == 'groups':
                        if len(a[key]) != len(b[key]):
                            problems.append(f'{len(a[key])} row groups, expected {len(b[key])}')
                            continue
                        for ga, gb in zip(a[key], b[key]):
                            for k in gb:
                                if k != 'columns' and ga[k] != gb[k]:
                                    problems.append(f'group {k}: {ga[k]} vs {gb[k]}')
                            for ca, cb in zip(ga['columns'], gb['columns']):
                                for k in cb:
                                    if ca[k] != cb[k]:
                                        problems.append(f"{cb['path']} {k}: {ca[k]} vs {cb[k]}")
                    elif a[key] != b[key]:
                        problems.append(f'{key}: {a[key]} vs {b[key]}')
            except Exception as e:  # noqa: BLE001
                problems.append(f'PyArrow failed: {type(e).__name__}: {e}')
        if problems:
            failures += 1
            print(f'FAIL {name}:')
            for p in problems[:8]:
                print('   ', p[:2000])
    print(f'{len(manifest) - failures - skipped} of {len(manifest)} cases agree, '
          f'{skipped} that PyArrow cannot write skipped, {unreadable} whose PyArrow '
          f'file PyArrow cannot read compared without values, {wrong} whose '
          f'PyArrow file PyArrow misreads compared with the table')
    return failures


if __name__ == '__main__':
    command, directory = sys.argv[1], Path(sys.argv[2])
    if command == 'prepare':
        count = int(sys.argv[sys.argv.index('--random') + 1]) if '--random' in sys.argv else 200
        prepare(directory, count)
    else:
        sys.exit(1 if verify(directory) else 0)
