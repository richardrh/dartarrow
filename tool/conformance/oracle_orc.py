#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.orc.

Each read case holds an ORC file, how to read it and what PyArrow reads, as
an Arrow IPC stream; large results are sampled at fixed rows. Files come
from PyArrow itself, over types, encodings, compressions, stripes and
random nesting, from other writers (fixtures/orc_testing, see its README)
and from patched or broken bytes. Write cases record the errors of writer
options and Arrow types; tool/conformance/orc_interop.py checks the files
Dart writes.

    .venv/bin/python tool/conformance/oracle_orc.py
"""
import base64
import decimal
import io
import json
import random
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.orc as orc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402
from orc_interop import PRIMITIVE, column, nested, random_type  # noqa: E402

OUT = Path('test/conformance/fixtures/orc_pyarrow.json')
FOREIGN = Path('test/conformance/fixtures/orc_testing')
D = decimal.Decimal
CASES = []
FILES = []
PROPERTIES = []
WRITES = []

# Results with more rows are checked at about SAMPLE rows, and the last.
SAMPLE = 300


def clean(a, valid=None):
    """[a] with zeros under its nulls, and under [valid]'s nulls too:
    PyArrow's ORC reader leaves the bytes there uninitialized."""
    t = a.type
    if valid is not None and not pa.types.is_union(t):
        mask = pc.and_(a.is_valid(), valid)
        a = pa.Array.from_buffers(t, len(a), [mask.buffers()[1]],
                                  children=[a.field(i) for i in range(t.num_fields)]) \
            if pa.types.is_struct(t) else pc.if_else(mask, a, pa.scalar(None, t))
    if pa.types.is_struct(t):
        mask = a.is_valid() if a.null_count else None
        children = [clean(a.field(i), mask) for i in range(t.num_fields)]
        return pa.Array.from_buffers(t, len(a), a.buffers()[:1], children=children)
    if pa.types.is_union(t):
        children = [clean(a.field(i)) for i in range(t.num_fields)]
        return pa.Array.from_buffers(t, len(a), a.buffers()[:3] if t.mode == 'dense'
                                     else a.buffers()[:2], children=children)
    if pa.types.is_list(t) or pa.types.is_map(t):
        values = a.values
        child = clean(values)
        return pa.Array.from_buffers(t, len(a), a.buffers()[:2], children=[child])
    if not a.null_count or pa.types.is_null(t):
        return a
    if pa.types.is_temporal(t):
        zero = pa.scalar(0, pa.int32() if t.bit_width == 32 else pa.int64()).cast(t)
    else:
        zero = pa.scalar(False if pa.types.is_boolean(t) else '' if pa.types.is_string(t)
                         else b'' if pa.types.is_binary(t) else 0, t)
    filled = pc.if_else(a.is_null(), zero, a)
    return pa.Array.from_buffers(t, len(a), a.buffers()[:1] + filled.buffers()[1:])


def stream(table):
    table = table.combine_chunks()
    table = pa.Table.from_arrays([clean(c.chunk(0)) if c.num_chunks else c for c in table.columns],
                                 schema=table.schema)
    sink = io.BytesIO()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return base64.b64encode(sink.getvalue()).decode()


def write(table, **options):
    sink = io.BytesIO()
    orc.write_table(table, sink, **options)
    return sink.getvalue()


def file(data):
    """The index of a file in the fixture, or the path of a stored one."""
    if isinstance(data, Path):
        return data.as_posix()
    encoded = base64.b64encode(data).decode()
    if encoded not in FILES:
        FILES.append(encoded)
    return FILES.index(encoded)


def source(data):
    return str(data) if isinstance(data, Path) else pa.BufferReader(data)


READ = {
    'file': lambda f, a: orc.ORCFile(f).read(columns=a.get('columns')),
    'stripe': lambda f, a: pa.Table.from_batches(
        [orc.ORCFile(f).read_stripe(a['stripe'], columns=a.get('columns'))]),
    'table': lambda f, a: orc.read_table(f, columns=a.get('columns')),
}


def case(name, data, how='file', **arguments):
    try:
        result = READ[how](source(data), arguments)
        expected = {'rows': result.num_rows, 'chunks': [len(c) for c in (
            result.column(0).chunks if result.num_columns else [])]}
        if result.num_rows > SAMPLE * 2:
            step = result.num_rows // SAMPLE
            rows = list(range(0, result.num_rows, step)) + [result.num_rows - 1]
            expected['sample'] = rows
            result = result.take(rows)
        expected['value'] = stream(result)
        if len(expected['chunks']) > 50:
            del expected['chunks']
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    CASES.append({'id': name, 'file': file(data), 'how': how,
                  'arguments': arguments, 'expected': expected})


def properties(data):
    """Each property of the file, or the error it raises."""
    try:
        f = orc.ORCFile(source(data))
    except Exception as e:  # noqa: BLE001
        PROPERTIES.append({'file': file(data), 'expected': {'error': error_class(e)}})
        return
    out = {}
    for name in ('nrows', 'nstripes', 'nstripe_statistics', 'file_version',
                 'software_version', 'compression', 'compression_size', 'writer',
                 'writer_version', 'row_index_stride', 'stripe_statistics_length',
                 'content_length', 'file_length', 'file_postscript_length',
                 'file_footer_length', 'metadata', 'schema'):
        try:
            value = getattr(f, name)
            if name == 'metadata':
                value = {k.decode(): v.decode('latin1') for k, v in value.items()}
            elif name == 'schema':
                sink = io.BytesIO()
                pa.ipc.new_stream(sink, value).close()
                value = base64.b64encode(sink.getvalue()).decode()
            out[name] = value
        except Exception as e:  # noqa: BLE001
            out[name] = {'error': error_class(e)}
    PROPERTIES.append({'file': file(data), 'expected': out})


# ------------------------------------------------------------ protobuf --

def varint(b, p):
    r = s = 0
    while True:
        c = b[p]
        p += 1
        r |= (c & 127) << s
        s += 7
        if c < 128:
            return r, p


def put_varint(v):
    out = b''
    while v > 127:
        out += bytes([v & 127 | 128])
        v >>= 7
    return out + bytes([v])


def message(b):
    p, out = 0, []
    while p < len(b):
        k, p = varint(b, p)
        if k & 7 == 0:
            v, p = varint(b, p)
        else:
            n, p = varint(b, p)
            v, p = bytes(b[p:p + n]), p + n
        out.append((k >> 3, v))
    return out


def encode(fields):
    out = b''
    for k, v in fields:
        if isinstance(v, bytes):
            out += put_varint(k << 3 | 2) + put_varint(len(v)) + v
        else:
            out += put_varint(k << 3) + put_varint(v)
    return out


def patched(data, footer=b'', **postscript):
    """An uncompressed file with [footer] appended to its footer and the
    given postscript fields replaced."""
    ps_len = data[-1]
    ps = message(data[-1 - ps_len:-1])
    length = dict(ps)[1]
    end = len(data) - 1 - ps_len
    body = data[end - length:end] + footer
    ids = {'footer': 1, 'compression': 2, 'block': 3, 'version': 4, 'writer_version': 6}
    values = {ids[k]: v for k, v in postscript.items()}
    values[1] = len(body)
    fields = [(k, values.pop(k, v)) for k, v in ps]
    ps = encode([(k, v) for k, v in fields if v is not None] + list(values.items()))
    return data[:end - length] + body + ps + bytes([len(ps)])


# --------------------------------------------------------------- types

def main():
    rng = random.Random(3)
    for t in PRIMITIVE:
        table = pa.table({'c': column(t, rng, 100)})
        case(f'type {t}', write(table))
        case(f'type {t} no nulls', write(pa.table({'c': column(t, rng, 30, nulls=0)})))
        case(f'type {t} v0.11', write(table, file_version='0.11'))
    case('all null', write(pa.table({'i': pa.nulls(9, pa.int64()), 's': pa.nulls(9, pa.string()),
                                     'l': pa.nulls(9, pa.list_(pa.int8()))})))
    empty = write(pa.table({'c': pa.array([], pa.int32()), 's': pa.array([], pa.string())}))
    case('empty', empty)
    properties(empty)
    case('union', write(pa.table({'u': pa.UnionArray.from_sparse(
        pa.array([0, 1, 1, 0, 2], pa.int8()),
        [pa.array([1, None, 3, 4, 5]), pa.array(['a', 'b', None, 'd', 'e']),
         pa.array([1.5] * 5)])})))

    # ------------------------------------------------------- encodings
    r = random.Random(1)
    numbers = {
        'repeats': [7] * 9 + [8] * 3 + [9] * 600,
        'increasing': list(range(0, 5000, 5)),
        'decreasing': list(range(10**12, 10**12 - 3000, -3)),
        'random': [r.randrange(-2**63, 2**63) for _ in range(1000)],
        'widths': [r.randrange(-2**(i % 63), 2**(i % 63)) for i in range(1000)],
        'outliers': [r.randrange(100) if i % 50 else 2**40 + i for i in range(1000)],
        'small outliers': [r.randrange(8) if i % 97 else 5000 for i in range(1000)],
        'negative outliers': [-r.randrange(100) if i % 50 else -2**50 for i in range(1000)],
        'one': [-5],
    }
    for name, values in numbers.items():
        for version in ('0.11', '0.12'):
            for t in (pa.int64(), pa.int16()):
                bits = t.bit_width
                fit = [v for v in values if -2**(bits - 1) <= v < 2**(bits - 1)] or [0]
                case(f'integers {name} {t} v{version}', write(
                    pa.table({'c': pa.array(fit, t)}), file_version=version))
    words = pa.table({'s': [None if i % 7 == 0 else f'word{i % 230}' for i in range(1200)],
                      'b': [f'{i % 3}'.encode() for i in range(1200)],
                      'c': pa.array([f'x{i % 5}' for i in range(1200)], pa.large_string())})
    for version in ('0.11', '0.12'):
        for threshold in (0, 0.1, 1):
            case(f'strings threshold={threshold} v{version}', write(
                words, file_version=version, dictionary_key_size_threshold=threshold,
                stripe_size=8192))
    bools = pa.table({'b': [i % 3 == 0 if i % 11 else None for i in range(1000)],
                      'run': [True] * 500 + [False] * 500})
    case('booleans', write(bools))
    case('bytes', write(pa.table({'b': pa.array([i % 7 if i < 300 else 5 for i in range(900)],
                                                pa.int8())})))

    # ------------------------------------------- compressions, stripes
    mixed = pa.table({'i': column(pa.int64(), rng, 600), 's': column(pa.string(), rng, 600),
                      'd': column(pa.float64(), rng, 600),
                      't': column(pa.timestamp('ns'), rng, 600)})
    for codec in ('uncompressed', 'zlib', 'snappy', 'lz4', 'zstd'):
        data = write(mixed, compression=codec)
        case(f'codec {codec}', data)
        properties(data)
    case('codec block size', write(mixed, compression='zlib', compression_block_size=131072))
    striped = write(mixed, stripe_size=1024, batch_size=100, row_index_stride=30)
    properties(striped)
    case('stripes', striped)
    with io.BytesIO() as sink:
        writer = orc.ORCWriter(sink)
        for start in range(0, 600, 200):
            writer.write(mixed.slice(start, 200))
        writer.close()
        case('writer batches', sink.getvalue())
    f = orc.ORCFile(pa.BufferReader(striped))
    for n in sorted({0, 1, f.nstripes - 1, f.nstripes, -1}):
        case(f'stripe {n}', striped, 'stripe', stripe=n)
    case('stripe columns', striped, 'stripe', stripe=1, columns=['s', 'i'])

    # --------------------------------------------------------- nested
    for seed in range(64):
        r = random.Random(seed)
        t = random_type(r, 1 + seed % 4)
        try:
            table = pa.table({'c': nested(t, r, 40)})
            table.validate(full=True)
            data = write(table, row_index_stride=13, stripe_size=2048 if seed % 3 else 2**26)
        except (pa.ArrowNotImplementedError, pa.ArrowInvalid):
            continue
        case(f'nested {seed} {t}', data)

    # ------------------------------------------------------- selection
    shape = pa.table({
        'a': pa.array(range(10)),
        's': [None if i == 3 else {'x': i, 'y': {'z': str(i), 'w': None if i % 2 else i}}
              for i in range(10)],
        'l': [None if i == 4 else [{'p': i, 'q': 2}] * (i % 3) for i in range(10)],
        'm': pa.array([[('k', {'v': i, 'u': 'x'})] if i % 2 else None for i in range(10)],
                      pa.map_(pa.string(), pa.struct([('v', pa.int64()), ('u', pa.string())]))),
        'k': ['x', 'y', None, 'z', 'x'] * 2,
    })
    data = write(shape)
    for columns in (['a'], ['k', 'a'], ['s'], ['s.x'], ['s.y'], ['s.y.z', 'a'], ['s.x', 's.y.w'],
                    # PyArrow 26 aborts on ['m.v'], a map value without its key.
                    ['l'], ['l.p'], ['m'], ['a', 'a'], [], ['zz'], ['s.zz'], ['a.b'],
                    [0], [2, 0], [0, 0], [5], [-1], [0, 'a'], ['a', 0]):
        for how in ('file', 'table'):
            case(f'columns {columns} {how}', data, how, columns=columns)

    # -------------------------------------------- patched and broken
    plain = write(pa.table({'d': pa.array([-200000, -141428, 0, None], pa.int32()).cast(
        pa.date32()), 't': pa.array([-1500000000 * 10**9, 0, None, 1], pa.timestamp('ns'))}),
        compression='zlib')
    bare = write(pa.table({'d': pa.array([-200000, -141428, 0, None], pa.int32()).cast(
        pa.date32())}))
    for calendar in (1, 2):
        case(f'calendar {calendar}', patched(bare, footer=bytes([0x58, calendar])))
    for kind, name in ((3, 'lzo'), (6, 'brotli'), (9, 'unknown')):
        data = bytearray(plain)
        ps = data[-1 - data[-1]:-1]
        at = len(data) - 1 - data[-1] + ps.index(b'\x10\x01')
        data[at + 1] = kind
        case(f'compression {name}', bytes(data))
        properties(bytes(data))
    for writer in (0, 2, 3, 4, 5, 6, 99):
        data = patched(bare, footer=bytes([0x48, writer, 0x62, 3]) + b'9.9')
        properties(data)
    for version in (0, 1, 3, 4, 5, 7, 8, 9, 10, 99):
        properties(patched(bare, writer_version=version))
    for version in ([0, 11], [1, 9999], [19, 99], [3]):
        properties(patched(bare, version=b''.join(put_varint(v) for v in version)))
    properties(patched(bare, block=None))
    properties(patched(bare, footer=encode([(5, encode([(1, b'k'), (2, b'v\xff')]))])))
    meta = encode([(5, encode([(1, b'origin'), (2, b'oracle')]))])
    case('user metadata', patched(bare, footer=meta))
    for name, broken in {
        'empty': b'', 'short': b'ORC', 'not orc': b'hello, this is not an orc file',
        'zero postscript': b'ORC' + b'\0' * 40, 'cut': plain[:len(plain) // 2],
        'no length byte': plain[:-1], 'long postscript': plain[:-1] + b'\xff',
        'bad magic': plain[:3] + b'X' + plain[4:],
    }.items():
        case(f'broken {name}', broken)
        properties(broken)
    for path in sorted(FOREIGN.glob('*.orc')):
        case(f'foreign {path.stem}', path)
        # PyArrow 26 aborts on the stripe statistics of this file.
        if path.stem != 'bad_missing_length_stream_in_string_dict':
            properties(path)
    case('foreign columns', FOREIGN / 'TestOrcFile.test1.orc', columns=['middle.list.int1', 1])
    case('foreign stripe', FOREIGN / 'TestOrcFile.testStripeLevelStats.orc', 'stripe', stripe=2)

    # ---------------------------------------------------------- writes
    simple = pa.table({'a': [1, None], 's': [{'x': 1}, None]})
    for options in (
            {'file_version': '0.13'}, {'file_version': '0.12 '}, {'batch_size': 0},
            {'stripe_size': 0}, {'stripe_size': -1}, {'compression': 'brotli'},
            {'compression': 'lzo'}, {'compression': 'NONE'}, {'compression': 'Zlib'},
            {'compression_block_size': 0}, {'compression_strategy': 'x'},
            {'compression_strategy': 'COMPRESSION'}, {'row_index_stride': 0},
            {'padding_tolerance': -1.0}, {'dictionary_key_size_threshold': 2.0},
            {'dictionary_key_size_threshold': -0.1}, {'bloom_filter_columns': [0, 1]},
            {'bloom_filter_columns': [5]}, {'bloom_filter_fpp': 2.0}, {'bloom_filter_fpp': 0.0},
            {'bloom_filter_fpp': -0.5}):
        try:
            write(simple, **options)
            expected = None
        except Exception as e:  # noqa: BLE001
            expected = error_class(e)
        WRITES.append({'options': options, 'error': expected})
    for t in (pa.uint8(), pa.uint16(), pa.uint32(), pa.uint64(), pa.float16(), pa.string_view(),
              pa.binary_view(), pa.time32('s'), pa.time64('ns'), pa.duration('s'),
              pa.decimal32(5, 2), pa.decimal64(5, 2), pa.decimal256(5, 2),
              pa.list_view(pa.int8()), pa.dictionary(pa.int32(), pa.string()), pa.null(),
              pa.month_day_nano_interval(), pa.struct([('x', pa.uint8())]),
              pa.list_(pa.null())):
        try:
            write(pa.table({'c': pa.nulls(2, t)}))
            expected = None
        except Exception as e:  # noqa: BLE001
            expected = error_class(e)
        sink = io.BytesIO()
        pa.ipc.new_stream(sink, pa.schema([('c', t)])).close()
        WRITES.append({'type': str(t), 'schema': base64.b64encode(sink.getvalue()).decode(),
                       'error': expected})


if __name__ == '__main__':
    main()
    OUT.write_text(
        '{"pyarrow": "%s",\n"files": [\n%s\n],\n"properties": [\n%s\n],\n'
        '"writes": [\n%s\n],\n"cases": [\n%s\n]}\n' % (
            pa.__version__, ',\n'.join(map(json.dumps, FILES)),
            ',\n'.join(json.dumps(p, ensure_ascii=False) for p in PROPERTIES),
            ',\n'.join(map(json.dumps, WRITES)),
            ',\n'.join(json.dumps(c, ensure_ascii=False) for c in CASES)))
    print(len(CASES), 'cases', len(PROPERTIES), 'properties', len(WRITES), 'writes',
          len(FILES), 'files', OUT.stat().st_size, 'bytes')
