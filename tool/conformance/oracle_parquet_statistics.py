#!/usr/bin/env python3
"""PyArrow 26 oracle for Parquet statistics, row group pruning and page
checksums.

Each `statistics` case holds a Parquet file and, for every column chunk, the
statistics and chunk metadata PyArrow reads from it. Files come from PyArrow
over types, encodings and versions, and from other writers
(fixtures/parquet_testing). Each `filter` case reads a file with
`read_table(filters=...)`; in some files the row groups no row can match are
corrupt, so a reader must skip them by their statistics as PyArrow does.
Each `checksum` case reads a file with page checksums, some of them broken.

    .venv/bin/python tool/conformance/oracle_parquet_statistics.py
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

OUT = Path('test/conformance/fixtures/parquet_statistics_pyarrow.json')
FOREIGN = Path('test/conformance/fixtures/parquet_testing')
D = decimal.Decimal
decimal.getcontext().prec = 80
CASES = []
FILES = []


def write(table, **options):
    sink = io.BytesIO()
    pq.write_table(table, sink, **options)
    return sink.getvalue()


def file(data):
    if isinstance(data, Path):
        return data.as_posix()
    encoded = base64.b64encode(data).decode()
    if encoded not in FILES:
        FILES.append(encoded)
    return FILES.index(encoded)


def plain(value):
    """A raw statistic as JSON: numbers as they are, bytes as hex."""
    if isinstance(value, (bytes, bytearray)):
        return {'hex': bytes(value).hex()}
    if isinstance(value, float) and (math.isnan(value) or math.isinf(value)):
        return {'float': repr(value)}
    return value


def native(value):
    """A decoded statistic PyArrow returns as a JSON value, else None."""
    if isinstance(value, int) and not isinstance(value, bool) and not -2**63 <= value < 2**63:
        return {'int': str(value)}
    if isinstance(value, (bool, int, str)):
        return value
    if isinstance(value, float):
        return plain(value)
    return None


def decoded(s, bound):
    """The decoded bound, where PyArrow can decode it to a JSON value."""
    if not s.has_min_max:
        return None
    try:
        return native(getattr(s, bound))
    except ValueError:  # Nanoseconds PyArrow cannot make a datetime of.
        return None


def statistics(source):
    meta = pq.ParquetFile(source).metadata
    out = []
    for g in range(meta.num_row_groups):
        group = meta.row_group(g)
        for i in range(group.num_columns):
            c = group.column(i)
            entry = {
                'group': g, 'column': i, 'isStatsSet': c.is_stats_set,
                'hasDictionaryPage': c.has_dictionary_page,
                'hasColumnIndex': c.has_column_index, 'hasOffsetIndex': c.has_offset_index,
                'bloomFilterOffset': c.bloom_filter_offset,
                'bloomFilterLength': c.bloom_filter_length,
            }
            if c.is_stats_set:
                s = c.statistics
                entry['statistics'] = {
                    'hasMinMax': s.has_min_max, 'nullCount': s.null_count,
                    'distinctCount': s.distinct_count, 'numValues': s.num_values,
                    'physicalType': s.physical_type, 'logicalType': str(s.logical_type),
                    'convertedType': s.converted_type,
                    'minRaw': plain(s.min_raw), 'maxRaw': plain(s.max_raw),
                    'min': decoded(s, 'min'), 'max': decoded(s, 'max'),
                }
            out.append(entry)
        entry_sorting = [[s.column_index, s.descending, s.nulls_first]
                         for s in group.sorting_columns]
        if entry_sorting:
            out.append({'group': g, 'sorting': entry_sorting})
    return out


def stats_case(name, data):
    source = data if isinstance(data, Path) else io.BytesIO(data)
    try:
        expected = {'columns': statistics(source)}
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    CASES.append({'id': f'statistics {name}', 'kind': 'statistics', 'file': file(data),
                  'expected': expected})


def stream(table):
    sink = io.BytesIO()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table.combine_chunks())
    return base64.b64encode(sink.getvalue()).decode()


def read_case(kind, name, data, **arguments):
    try:
        if kind == 'filter':
            table = pq.read_table(io.BytesIO(data), filters=arguments['filters'],
                                  columns=arguments.get('columns'))
        else:
            table = pq.read_table(io.BytesIO(data), page_checksum_verification=arguments['verify'])
        expected = {'value': stream(table), 'rows': table.num_rows}
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    if 'filters' in arguments:
        arguments['filters'] = json_filter(arguments['filters'])
    CASES.append({'id': f'{kind} {name}', 'kind': kind, 'file': file(data),
                  'arguments': arguments, 'expected': expected})


# ----------------------------------------------------------- statistics

NAN, INF = math.nan, math.inf
INTS = {8: [-128, 127], 16: [-2**15, 2**15 - 1], 32: [-2**31, 2**31 - 1], 64: [-2**63, 2**63 - 1]}


def values(t):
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
        return [D(0), unit, -unit, top, -top]
    if pa.types.is_string(t) or pa.types.is_large_string(t):
        return ['', 'a', 'héllo', 'zz', '日本']
    if pa.types.is_fixed_size_binary(t):
        return [bytes([i]) * t.byte_width for i in (0, 1, 255, 128)]
    if pa.types.is_binary(t):
        return [b'', b'\xff\x00', b'a', b'\x80']
    raise TypeError(t)


def column(t, seed, n=40, nulls=0.25):
    rng = random.Random(f'{t}{seed}')
    if pa.types.is_dictionary(t):
        return column(t.value_type, seed, n, nulls).dictionary_encode()
    if pa.types.is_temporal(t):
        storage = pa.int32() if t.bit_width == 32 else pa.int64()
        pool = [0, 1, -1, 86399, 1000000] if not pa.types.is_time(t) else [0, 1, 86399]
        return pa.array([None if rng.random() < nulls else rng.choice(pool) for _ in range(n)],
                        storage).cast(t)
    pool = values(t)
    return pa.array([None if rng.random() < nulls else rng.choice(pool) for _ in range(n)], t)


TYPES = [
    pa.bool_(), pa.int8(), pa.uint8(), pa.int16(), pa.uint16(), pa.int32(), pa.uint32(),
    pa.int64(), pa.uint64(), pa.float16(), pa.float32(), pa.float64(), pa.decimal128(5, 2),
    pa.decimal128(20, 4), pa.decimal256(50, 5), pa.string(), pa.large_string(), pa.binary(),
    pa.binary(3), pa.date32(), pa.date64(), pa.time32('s'), pa.time32('ms'), pa.time64('us'),
    pa.time64('ns'), pa.timestamp('s'), pa.timestamp('ms', 'UTC'), pa.timestamp('us'),
    pa.timestamp('ns'), pa.duration('ms'), pa.dictionary(pa.int32(), pa.string()),
]
for t in TYPES:
    for seed in range(2):
        table = pa.table({'c': column(t, seed)})
        stats_case(f'{t} {seed}', write(table, row_group_size=15))
    stats_case(f'{t} no dictionary', write(pa.table({'c': column(t, 3)}), use_dictionary=False))
    if t != pa.timestamp('ns'):  # Its values would lose precision.
        stats_case(f'{t} v1.0', write(pa.table({'c': column(t, 4)}), version='1.0'))
    stats_case(f'{t} all null', write(pa.table({'c': pa.nulls(4, t)})))
    stats_case(f'{t} empty', write(pa.table({'c': pa.nulls(0, t)})))
stats_case('int96', write(pa.table({'c': pa.array([1, 2, None], pa.timestamp('ns'))}),
                          use_deprecated_int96_timestamps=True))
stats_case('decimal as integer', write(pa.table({
    'a': column(pa.decimal128(5, 2), 5), 'b': column(pa.decimal128(15, 2), 5)}),
    store_decimal_as_integer=True))
stats_case('nan', write(pa.table({'a': [NAN, 1.0, -0.0, None], 'b': [NAN, NAN, None, None],
                                  'c': [0.0, 1.0, None, None], 'd': [-1.0, -0.0, None, None]})))
stats_case('long values', write(pa.table({'c': ['a' * 5000, 'b'], 'd': ['a' * 3000, 'b' * 5000]})))
stats_case('nested', write(pa.table({
    'l': [[1, None], None, [], [5]], 's': [{'x': 'a', 'y': None}, None, {'x': None, 'y': 2.5}, None],
    'm': pa.array([[('k', 1)], None, [], [('j', None)]], pa.map_(pa.string(), pa.int64()))})))
stats_case('statistics list', write(pa.table({'a': [1, 2], 'b': ['x', 'y']}), write_statistics=['b']))
stats_case('options', write(pa.table({'a': [3, 1, 2], 'b': ['x', 'y', None]}),
                            write_page_index=True, bloom_filter_options={'b': True},
                            sorting_columns=[pq.SortingColumn(1, descending=True, nulls_first=True)]))
for path in sorted(FOREIGN.glob('*.parquet')):
    if path.stem == 'bad_ARROW-RS-GH-11261-FLBA-DICT':
        continue  # PyArrow aborts on reading its metadata.
    stats_case(f'foreign {path.stem}', path)

# -------------------------------------------------------------- filters


def corrupt(data, groups):
    """[data] with the pages of row [groups] overwritten."""
    out = bytearray(data)
    meta = pq.ParquetFile(io.BytesIO(data)).metadata
    for g in groups:
        group = meta.row_group(g)
        for i in range(group.num_columns):
            c = group.column(i)
            start = c.dictionary_page_offset or c.data_page_offset
            for k in range(start, start + c.total_compressed_size):
                out[k] = 0xff
    return bytes(out)


n = 40
sorted_table = pa.table({
    'i': pa.array(range(n), pa.int64()),
    'u': pa.array([2**64 - 1 - k if k >= 30 else k for k in range(n)], pa.uint64()),
    's': [f'v{k:02}' for k in range(n)],
    'f': [float('nan') if k % 10 == 3 else k / 2 for k in range(n)],
    'n': [None if k < 10 else k for k in range(n)],
    't': pa.array([k * 1000 for k in range(n)], pa.timestamp('ms', 'UTC')),
    'd': pa.array([D(k) for k in range(n)], pa.decimal128(5, 0)),
    'st': [{'x': k} for k in range(n)],
})
base = write(sorted_table, row_group_size=10, compression='none')
FILTERS = [
    [('i', '<', 5)], [('i', '<=', 9)], [('i', '>', 35)], [('i', '>=', 30)], [('i', '=', 15)],
    [('i', '==', 15)], [('i', '!=', 3)], [('i', 'in', [1, 25])], [('i', 'not in', [1, 25])],
    [('i', '<', -5)], [('i', '>', 100)], [('s', '=', 'v03')], [('s', '>=', 'v35')],
    [('s', 'in', ['v01', 'v38'])], [('f', '<', 1.0)], [('f', '>', 18.0)], [('f', '=', 1.5)],
    [('n', '=', 5)], [('n', '>', 30)], [('u', '<', 5)], [('u', '>', 2**62)],
    [[('i', '<', 2)], [('i', '>', 37)]], [('i', '>', 5), ('i', '<', 8)],
    [('i', '<', 5), ('s', '>', 'v30')],
]


def json_filter(filters):
    if filters and isinstance(filters[0], list):
        return [json_filter(f) for f in filters]
    return [list(f) for f in filters]


def groups_needed(filters):
    """Row groups that hold a matching row."""
    try:
        table = pq.read_table(io.BytesIO(base), filters=filters)
    except pa.ArrowInvalid:
        return set(range(4))
    keys = set(table['i'].to_pylist())
    return {k // 10 for k in keys}


for filters in FILTERS:
    name = repr(json_filter(filters))
    read_case('filter', name, base, filters=filters)
    skipped = [g for g in range(4) if g not in groups_needed(filters)]
    if skipped:
        read_case('filter', f'{name} skipping corrupt groups {skipped}', corrupt(base, skipped),
                  filters=filters)
read_case('filter', 'columns', corrupt(base, [1, 2, 3]), filters=[('i', '<', 3)],
          columns=['s'])

# ------------------------------------------------------------ checksums

checked = write(pa.table({'a': list(range(100)), 's': [f'x{k}' for k in range(100)]}),
                write_page_checksum=True, compression='none', use_dictionary=False)
meta = pq.ParquetFile(io.BytesIO(checked)).metadata
broken = bytearray(checked)
c = meta.row_group(0).column(0)
broken[c.data_page_offset + c.total_compressed_size - 3] ^= 0x01
for label, data in (('good', checked), ('broken', bytes(broken))):
    for verify in (False, True):
        read_case('checksum', f'{label} verify={verify}', data, verify=verify)
v2 = write(pa.table({'a': list(range(100))}), write_page_checksum=True, data_page_version='2.0')
read_case('checksum', 'v2 verify=True', v2, verify=True)
for path in sorted(FOREIGN.glob('*checksum*.parquet')):
    read_case('checksum', f'foreign {path.stem}', path.read_bytes(), verify=True)

if __name__ == '__main__':
    OUT.write_text(
        '{"pyarrow": "%s",\n"files": [\n%s\n],\n"cases": [\n%s\n]}\n' % (
            pa.__version__, ',\n'.join(map(json.dumps, FILES)),
            ',\n'.join(json.dumps(c, ensure_ascii=False) for c in CASES)))
    print(len(CASES), 'cases', len(FILES), 'files', OUT.stat().st_size, 'bytes')
