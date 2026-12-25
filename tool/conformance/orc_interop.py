#!/usr/bin/env python3
"""PyArrow checks ORC files written by dartarrow.

``generate`` writes the input tables as Arrow IPC streams with the writer
options of each case; ``tool/conformance/orc_interop.dart`` writes them as
ORC with dartarrow; ``verify`` reads those files with PyArrow and requires
the table PyArrow itself reads back from its own ORC file of the input,
the same column statistics (file, stripe and row group) and the same Bloom
filters.

    P=.venv/bin/python
    $P tool/conformance/orc_interop.py generate --dir build/orc_interop
    dart run tool/conformance/orc_interop.dart build/orc_interop
    $P tool/conformance/orc_interop.py verify --dir build/orc_interop
"""
import argparse
import decimal
import io
import json
import random
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.orc as orc

D = decimal.Decimal
decimal.getcontext().prec = 80


def column(t, rng, n, nulls=0.2):
    def value():
        if pa.types.is_boolean(t):
            return rng.random() < 0.5
        if pa.types.is_integer(t):
            bits = t.bit_width - 1
            return rng.choice([0, 1, -1, -2**bits, 2**bits - 1, rng.randrange(-2**bits, 2**bits),
                               rng.randrange(-100, 100)])
        if pa.types.is_floating(t):
            return rng.choice([0.0, -0.0, 1.5, -2.25, float('inf'), rng.uniform(-1e6, 1e6)])
        if pa.types.is_decimal(t):
            top = 10**t.precision - 1
            return D(rng.choice([0, 1, -1, top, -top, rng.randrange(-top, top)])).scaleb(-t.scale)
        if pa.types.is_string(t) or pa.types.is_large_string(t):
            return rng.choice(['', 'a', 'héllo', 'x' * 40, '日本', f'v{rng.randrange(50)}'])
        if pa.types.is_fixed_size_binary(t):
            return bytes(rng.randrange(256) for _ in range(t.byte_width))
        if pa.types.is_binary(t) or pa.types.is_large_binary(t):
            return bytes(rng.randrange(256) for _ in range(rng.randrange(6)))
        raise TypeError(t)

    if pa.types.is_temporal(t):
        storage = pa.int32() if t.bit_width == 32 else pa.int64()
        if pa.types.is_date32(t):
            pool = [0, 1, -1, 20000, -719162, 2932896]
        elif pa.types.is_date64(t):
            pool = [0, 86400000, -86400000 * 3]
        else:
            scale = {'s': 1, 'ms': 10**3, 'us': 10**6, 'ns': 10**9}[t.unit]
            pool = [0, 1, -1, -scale // 2, 1700000000 * scale + scale // 3,
                    -2208988800 * scale - 7, 1420070400 * scale]
        raw = [None if rng.random() < nulls else rng.choice(pool) for _ in range(n)]
        return pa.array(raw, storage).cast(t)
    return pa.array([None if rng.random() < nulls else value() for _ in range(n)], t)


PRIMITIVE = [
    pa.bool_(), pa.int8(), pa.int16(), pa.int32(), pa.int64(), pa.float32(), pa.float64(),
    pa.string(), pa.large_string(), pa.binary(), pa.large_binary(), pa.binary(3),
    pa.date32(), pa.date64(), pa.decimal128(5, 2), pa.decimal128(18, 4), pa.decimal128(38, 10),
    *[pa.timestamp(u, z) for u in ('s', 'ms', 'us', 'ns') for z in (None, 'UTC', 'Europe/Oslo')],
]


def random_type(rng, depth, top=True):
    if depth == 0 or rng.random() < 0.25:
        return rng.choice(PRIMITIVE)
    inner = lambda: random_type(rng, depth - 1, False)  # noqa: E731
    kind = rng.randrange(6)
    # PyArrow 26 aborts reading unions below other columns.
    if kind == 3 and not top:
        kind = 4
    if kind == 0:
        return pa.list_(inner())
    if kind == 1:
        return rng.choice([pa.large_list(inner()), pa.list_(inner(), 2)])
    if kind == 2:
        return pa.map_(rng.choice([pa.string(), pa.int32()]), inner())
    if kind == 3:
        types = [inner() for _ in range(rng.randrange(1, 4))]
        return pa.union([pa.field(f'u{i}', t) for i, t in enumerate(types)],
                        rng.choice(['sparse', 'dense']))
    return pa.struct([pa.field(f'f{i}', inner()) for i in range(rng.randrange(1, 4))])


def nested(t, rng, n):
    """`n` random values of `t` as an array, built bottom-up."""
    if pa.types.is_union(t):
        ids = [rng.randrange(t.num_fields) for _ in range(n)]
        if t.mode == 'sparse':
            children = [nested(f.type, rng, n) for f in t]
            return pa.UnionArray.from_sparse(pa.array(ids, pa.int8()), children,
                                             [f.name for f in t])
        counts = [ids.count(c) for c in range(t.num_fields)]
        children = [nested(f.type, rng, k) for f, k in zip(t, counts)]
        seen = [0] * t.num_fields
        offsets = []
        for i in ids:
            offsets.append(seen[i])
            seen[i] += 1
        return pa.UnionArray.from_dense(pa.array(ids, pa.int8()), pa.array(offsets, pa.int32()),
                                        children, [f.name for f in t])
    mask = pa.array([rng.random() < 0.2 for _ in range(n)])
    if pa.types.is_struct(t):
        children = [nested(f.type, rng, n) for f in t]
        return pa.StructArray.from_arrays(children, fields=list(t), mask=mask)
    if pa.types.is_fixed_size_list(t):
        values = nested(t.value_type, rng, n * t.list_size)
        return pa.FixedSizeListArray.from_arrays(values, t.list_size, mask=mask)
    if pa.types.is_list(t) or pa.types.is_large_list(t) or pa.types.is_map(t):
        sizes = [rng.choice([0, 1, 2, 3]) for _ in range(n)]
        offsets = [0]
        for s in sizes:
            offsets.append(offsets[-1] + s)
        total = offsets[-1]
        offsets = pa.array(offsets, pa.int64() if pa.types.is_large_list(t) else pa.int32())
        if pa.types.is_map(t):
            keys = column(t.key_type, rng, total, nulls=0)
            return pa.MapArray.from_arrays(offsets, keys, nested(t.item_type, rng, total),
                                           mask=mask)
        cls = pa.LargeListArray if pa.types.is_large_list(t) else pa.ListArray
        return cls.from_arrays(offsets, nested(t.value_type, rng, total), mask=mask)
    return column(t, rng, n)


CASES = {}


def case(name, table, **options):
    CASES[name] = (table, options)


def build():
    rng = random.Random(7)
    for t in PRIMITIVE:
        case(f'type {t}', pa.table({'c': column(t, rng, 300)}))
        case(f'type {t} no nulls', pa.table({'c': column(t, rng, 50, nulls=0)}))
    case('empty', pa.table({'c': pa.array([], pa.int64()), 's': pa.array([], pa.string())}))
    case('all null', pa.table({'c': pa.nulls(20, pa.int64()), 's': pa.nulls(20, pa.string())}))
    ints = pa.table({'c': pa.array(
        [7] * 30 + list(range(0, 3000, 3)) + [rng.randrange(-2**63, 2**63) for _ in range(600)]
        + [rng.randrange(-2**(i % 63), 2**(i % 63)) for i in range(800)])})
    words = pa.table({'s': [None if i % 7 == 0 else f'word{i % 40}' for i in range(5000)],
                      'i': range(5000)})
    for codec in ('uncompressed', 'zlib', 'snappy', 'lz4', 'zstd'):
        for version in ('0.11', '0.12'):
            case(f'codec {codec} v{version}', ints, compression=codec, file_version=version)
            case(f'dictionary {codec} v{version}', words, compression=codec,
                 file_version=version, dictionary_key_size_threshold=0.5)
    case('strategy compression', words, compression='zstd', compression_strategy='compression')
    case('row index stride 7', words, row_index_stride=7)
    case('stripes', words, stripe_size=4096, row_index_stride=300)
    for seed in range(40):
        r = random.Random(seed)
        t = random_type(r, 1 + seed % 3)
        try:
            table = pa.table({'c': nested(t, r, 60), 'i': pa.array(range(60))})
            table.validate(full=True)
            orc.write_table(table, io.BytesIO())
        except (pa.ArrowNotImplementedError, pa.ArrowInvalid):
            continue
        case(f'nested {seed} {t}', table, row_index_stride=17)
    sliced = pa.table({'s': pa.array([{'x': i, 'l': [i] * (i % 3)} if i % 4 else None
                                      for i in range(40)]),
                       'u': column(pa.string(), rng, 40)}).slice(5, 30)
    case('sliced', sliced, row_index_stride=8)
    meta = pa.schema([pa.field('a', pa.int64(), metadata={'k': 'v'}),
                      pa.field('m', pa.map_(pa.string(), pa.int32()))])
    case('field metadata', pa.table({'a': [1, 2], 'm': [[('x', 1)], None]}, schema=meta))
    bloom = pa.table({
        'b': column(pa.bool_(), rng, 500), 'i8': column(pa.int8(), rng, 500),
        'i': column(pa.int64(), rng, 500), 'f': column(pa.float32(), rng, 500),
        'd': column(pa.float64(), rng, 500), 's': column(pa.string(), rng, 500),
        'bin': column(pa.binary(), rng, 500), 'date': column(pa.date32(), rng, 500),
        'ts': column(pa.timestamp('ns'), rng, 500), 'dec': column(pa.decimal128(9, 2), rng, 500),
    })
    for fpp in (0.05, 0.01):
        case(f'bloom fpp={fpp}', bloom, bloom_filter_columns=list(range(1, 11)),
             bloom_filter_fpp=fpp, row_index_stride=100)
    case('bloom dictionary', words, bloom_filter_columns=[1], dictionary_key_size_threshold=1)


# ----------------------------------------------------- footer decoding --

def varint(b, p):
    r = s = 0
    while True:
        c = b[p]
        p += 1
        r |= (c & 127) << s
        s += 7
        if c < 128:
            return r, p


def message(b):
    p, out = 0, []
    while p < len(b):
        k, p = varint(b, p)
        if k & 7 == 0:
            v, p = varint(b, p)
        elif k & 7 == 2:
            n, p = varint(b, p)
            v, p = bytes(b[p:p + n]), p + n
        else:
            n = 8 if k & 7 == 1 else 4
            v, p = bytes(b[p:p + n]), p + n
        out.append((k >> 3, v))
    return out


def fields(b, id):
    return [v for k, v in message(b) if k == id]


def inflate(kind, data):
    if kind == 0:
        return data
    import zlib
    out, p = b'', 0
    while p < len(data):
        h = data[p] | data[p + 1] << 8 | data[p + 2] << 16
        chunk = data[p + 3:p + 3 + (h >> 1)]
        p += 3 + (h >> 1)
        if h & 1:
            out += chunk
        else:
            out += zlib.decompress(chunk, -15)
    return out


def statistics(data):
    """Column statistics of a file: file level, per stripe and per row
    group, without bytesOnDisk."""
    ps_len = data[-1]
    ps = dict(message(data[-1 - ps_len:-1]))
    kind = ps.get(2, 0)
    footer_end = len(data) - 1 - ps_len
    footer = inflate(kind, data[footer_end - ps[1]:footer_end])
    meta = inflate(kind, data[footer_end - ps[1] - ps.get(5, 0):footer_end - ps[1]])

    def clean(stats):
        return [[(k, v) for k, v in message(s) if k != 11] for s in stats]

    out = {'file': clean(fields(footer, 7)),
           'stripes': [clean(fields(s, 1)) for s in fields(meta, 1)], 'groups': [], 'blooms': []}
    for stripe in fields(footer, 3):
        info = dict(message(stripe))
        start = info[1]
        streams_at = start + info[2] + info[3]
        stripe_footer = inflate(kind, data[streams_at:streams_at + info[4]])
        at = start
        for s in fields(stripe_footer, 1):
            s = dict(message(s))
            body = inflate(kind, data[at:at + s.get(3, 0)])
            at += s.get(3, 0)
            if s.get(1) == 6:
                out['groups'].append((s.get(2), clean(
                    [e for entry in fields(body, 1) for e in fields(entry, 2)])))
            if s.get(1) == 8:
                out['blooms'].append((s.get(2), [message(b) for b in fields(body, 1)]))
    # PyArrow 26 hashes uninitialized bytes into the Bloom filters of
    # boolean and byte columns, which differ from run to run.
    types = fields(footer, 4)
    out['blooms'] = [(c, b) for c, b in out['blooms']
                     if dict(message(types[c])).get(1, 0) not in (0, 1)]
    return out


def first_difference(a, b, path=''):
    if isinstance(a, (list, tuple)) and isinstance(b, (list, tuple)) and len(a) == len(b):
        for i, (x, y) in enumerate(zip(a, b)):
            if x != y:
                return first_difference(x, y, f'{path}[{i}]')
    return f'at {path}: {a} != {b}'


def stream(table):
    sink = io.BytesIO()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return sink.getvalue()


def generate(directory):
    directory.mkdir(parents=True, exist_ok=True)
    manifest = []
    for i, (name, (table, options)) in enumerate(CASES.items()):
        (directory / f'{i}.arrows').write_bytes(stream(table))
        manifest.append({'id': name, 'file': i, 'options': options})
    (directory / 'cases.json').write_text(json.dumps(manifest, indent=1))
    print(len(manifest), 'cases in', directory)


def verify(directory):
    failures = 0
    for c in json.loads((directory / 'cases.json').read_text()):
        table, options = CASES[c['id']]
        path = directory / f"{c['file']}.orc"
        try:
            sink = io.BytesIO()
            # PyArrow 26 ignores the offset of sliced struct columns; the
            # IPC round trip removes it.
            orc.write_table(pa.ipc.open_stream(stream(table)).read_all(), sink, **options)
            theirs = sink.getvalue()
            want = orc.read_table(pa.BufferReader(theirs))
            data = path.read_bytes()
            got = orc.read_table(pa.BufferReader(data))
            got.validate(full=True)
            problems = []
            if not got.equals(want):
                problems.append(f'table\n{got}\n!=\n{want}')
            f = orc.ORCFile(pa.BufferReader(data))
            ref = orc.ORCFile(pa.BufferReader(theirs))
            for p in ('nrows', 'compression', 'compression_size', 'file_version',
                      'row_index_stride', 'schema'):
                if getattr(f, p) != getattr(ref, p):
                    problems.append(f'{p} {getattr(f, p)} != {getattr(ref, p)}')
            keys = ('file', 'blooms') if f.nstripes != ref.nstripes else (
                'file', 'stripes', 'groups', 'blooms')
            # Python's standard library decompresses only zlib.
            plain = options.get('compression', 'uncompressed') in ('uncompressed', 'zlib')
            mine, other = (statistics(data), statistics(theirs)) if plain else ({}, {})
            for key in keys if plain else ():
                if mine[key] != other[key]:
                    problems.append(f'{key} statistics: {first_difference(mine[key], other[key])}')
        except Exception as e:  # noqa: BLE001
            problems = [f'{type(e).__name__}: {e}']
        if problems:
            failures += 1
            print('FAIL', c['id'])
            for p in problems:
                print('   ', p[:3000])
    print(failures, 'failures of', len(CASES))
    return failures


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=['generate', 'verify'])
    parser.add_argument('--dir', default='build/orc_interop', type=Path)
    args = parser.parse_args()
    build()
    if args.command == 'generate':
        generate(args.dir)
    else:
        sys.exit(1 if verify(args.dir) else 0)
