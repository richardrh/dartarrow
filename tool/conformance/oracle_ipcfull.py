#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.ipc options, messages and pyarrow.feather.

`read` cases hold a file PyArrow wrote (with every IpcWriteOptions choice,
Feather V1/V2, or a big-endian file from Arrow's integration tests in
fixtures/ipcfull_bigendian) and what PyArrow reads from it: the table as an
uncompressed IPC stream, batch row counts, custom metadata and ReadStats.
`write` cases hold an input table, writer options and PyArrow's WriteStats or
error. `messages` cover read_message, read_schema, read_record_batch and
get_record_batch_size; `errors` the argument checks of IpcWriteOptions and
write_feather.

    .venv/bin/python tool/conformance/oracle_ipcfull.py
"""
import base64
import decimal
import io
import json
import sys
import warnings
from pathlib import Path

import pyarrow as pa
import pyarrow.feather as feather
import pyarrow.ipc as ipc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

warnings.simplefilter('ignore', DeprecationWarning)
OUT = Path('test/conformance/fixtures/ipcfull_pyarrow.json')
BIGENDIAN = Path('test/conformance/fixtures/ipcfull_bigendian')
FILES = []
READS = []
WRITES = []
MESSAGES = []
ERRORS = []


def b64(data):
    return base64.b64encode(bytes(data)).decode()


def file(data):
    encoded = b64(data)
    if encoded not in FILES:
        FILES.append(encoded)
    return FILES.index(encoded)


def stream(table):
    sink = io.BytesIO()
    with ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return b64(sink.getvalue())


def batches_stream(batches, schema):
    """Batches kept apart, so that each dictionary survives."""
    sink = io.BytesIO()
    with ipc.new_stream(
        sink, schema, options=ipc.IpcWriteOptions(emit_dictionary_deltas=False)
    ) as writer:
        for batch in batches:
            writer.write_batch(batch)
    return b64(sink.getvalue())


def stats(s):
    return [s.num_messages, s.num_record_batches, s.num_dictionary_batches,
            s.num_dictionary_deltas, s.num_replaced_dictionaries]


def meta(m):
    return None if not m else {k.decode(): v.decode() for k, v in m.items()}


def write_options(o):
    kw = {}
    if 'compression' in o:
        c = o['compression']
        kw['compression'] = pa.Codec(c[0], c[1]) if isinstance(c, list) else c
    if 'metadata_version' in o:
        kw['metadata_version'] = ipc.MetadataVersion(o['metadata_version'])
    for k in ('use_legacy_format', 'emit_dictionary_deltas', 'unify_dictionaries', 'allow_64bit'):
        if k in o:
            kw[k] = o[k]
    return ipc.IpcWriteOptions(**kw)


def table_all():
    n = 7
    dense = pa.UnionArray.from_dense(
        pa.array([0, 1, 0, 1, 1, 0, 0], pa.int8()),
        pa.array([0, 0, 1, 1, 2, 2, 3], pa.int32()),
        [pa.array([1, None, 3, 4]), pa.array(['a', 'b', None])])
    sparse = pa.UnionArray.from_sparse(
        pa.array([0, 1, 1, 0, 0, 1, 0], pa.int8()),
        [pa.array([1, 2, 3, 4, 5, 6, None]), pa.array(['a', None, 'c', 'd', 'e', 'f', 'g'])])
    cols = {
        'i8': pa.array([1, None, -3, 4, 5, None, 7], pa.int8()),
        'u64': pa.array([2**64 - 1, 0, None, 3, 4, 5, 6], pa.uint64()),
        'f16': pa.array([1.5, None, -2, 0, 3, 4, 5], pa.float16()),
        'f64': pa.array([1.5, None, -2.25, 0.0, 1e300, -0.0, 7], pa.float64()),
        'b': pa.array([True, None, False, True, True, False, None]),
        's': pa.array(['a', None, '', 'dé', 'x' * 20, 'f', 'g']),
        'ls': pa.array(['a', None, '', 'd', 'e', 'f', 'g'], pa.large_string()),
        'bin': pa.array([b'\x00', None, b'', b'abc', b'd', b'e', b'f'], pa.binary()),
        'fsb': pa.array([b'ab', None, b'cd', b'ef', b'gh', b'ij', b'kl'], pa.binary(2)),
        'sv': pa.array(['short', None, 'a much longer string view', '', 'e', 'f', 'g'], pa.string_view()),
        'bv': pa.array([b'x' * 13, None, b'', b'y', b'z', b'w', b'v'], pa.binary_view()),
        'dict': pa.array(['p', 'q', None, 'p', 'r', 'q', 'p']).dictionary_encode(),
        'ts': pa.array([0, 1, None, 3, 4, 5, 6], pa.timestamp('ms', 'UTC')),
        'd32': pa.array([0, 1, None, 3, 4, 5, 6], pa.date32()),
        'd64': pa.array([0, 86400000, None, 3 * 86400000, 0, 0, 0], pa.date64()),
        't64': pa.array([0, 1, None, 3, 4, 5, 6], pa.time64('ns')),
        'dur': pa.array([0, -1, None, 3, 4, 5, 6], pa.duration('us')),
        'dec': pa.array([decimal.Decimal('1.25'), None, decimal.Decimal('-3.50'), 0, 1, 2, 3], pa.decimal128(9, 2)),
        'dec256': pa.array([decimal.Decimal('1.25'), None, decimal.Decimal('-3.50'), 0, 1, 2, 3], pa.decimal256(40, 2)),
        'mdn': pa.array([(1, 2, 3), None, (-1, -2, -3), (0, 0, 0), (1, 1, 1), (2, 2, 2), (3, 3, 3)],
                        pa.month_day_nano_interval()),
        'list': pa.array([[1, 2], None, [], [None], [3], [4, 5, 6], [7]], pa.list_(pa.int32())),
        'llist': pa.array([[1, 2], None, [], [None], [3], [4], [7]], pa.large_list(pa.int16())),
        'lview': pa.array([[1, 2], None, [], [None], [3], [4], [7]], pa.list_view(pa.int32())),
        'fsl': pa.array([[1, 2], None, [3, None], [4, 5], [6, 7], [8, 9], [0, 1]], pa.list_(pa.int8(), 2)),
        'struct': pa.array([{'x': 1, 'y': 'a'}, None, {'x': None, 'y': 'c'}, {'x': 4, 'y': None},
                            {'x': 5, 'y': 'e'}, {'x': 6, 'y': 'f'}, {'x': 7, 'y': 'g'}]),
        'map': pa.array([[('a', 1)], None, [], [('b', None), ('c', 3)], [('d', 4)], [], [('e', 5)]],
                        pa.map_(pa.string(), pa.int32())),
        'dense': dense,
        'sparse': sparse,
        'ree': pa.RunEndEncodedArray.from_arrays(pa.array([2, 5, 7], pa.int32()), pa.array([1, None, 3])),
        'null': pa.nulls(n),
    }
    return pa.table(cols)


def table_small():
    return pa.table({'a': pa.array([1, None, 3, 4, 5], pa.int32()),
                     's': pa.array(['x', 'y', None, 'z', 'w']),
                     'f': pa.array([1.5, None, 2.5, 3.5, 4.5])})


def dict_batches(words_list, index=pa.int8()):
    schema = pa.schema([('d', pa.dictionary(index, pa.string()))])
    return schema, [
        pa.record_batch([pa.DictionaryArray.from_arrays(
            pa.array([i % len(words) for i in range(3)], index), pa.array(words))], schema=schema)
        for words in words_list]


def attempt(call):
    try:
        return call(), None
    except EOFError:  # read_message at end of input: malformed here
        return None, 'FormatException'
    except Exception as e:  # noqa: BLE001 - recorded as an error class
        return None, error_class(e)


def read_case(name, data, fmt, options=None, columns=None):
    """Records what PyArrow reads from `data`."""
    def read():
        if fmt == 'feather':
            source = io.BytesIO(data)
            if columns is not None:
                return feather.read_table(source, columns=columns), None, None, None
            table = feather.read_table(source)
            return table, None, None, None
        opts = ipc.IpcReadOptions(**(options or {}))
        if fmt == 'file':
            r = ipc.open_file(pa.py_buffer(data), options=opts)
            items = [r.get_batch_with_custom_metadata(i) for i in range(r.num_record_batches)]
            schema = r.schema
            footer = meta(r.metadata)
        else:
            r = ipc.open_stream(pa.py_buffer(data), options=opts)
            items = []
            while True:
                try:
                    items.append(r.read_next_batch_with_custom_metadata())
                except StopIteration:
                    break
            schema = r.schema
            footer = None
        batches = [item.batch for item in items]
        for b in batches:
            b.validate(full=True)
        return (pa.Table.from_batches(batches, schema=schema), items, footer, stats(r.stats))

    result, error = attempt(read)
    case = {'id': name, 'format': fmt, 'file': file(data)}
    if options:
        case['options'] = options
    if columns is not None:
        case['columns'] = columns
    if error:
        case['expected'] = {'error': error}
    else:
        table, items, footer, read_stats = result
        expected = {'table': stream(table.combine_chunks() if fmt == 'feather' else table)}
        if items is not None:
            expected['batches'] = [item.batch.num_rows for item in items]
            expected['custom'] = [meta(item.custom_metadata) for item in items]
            expected['footer'] = footer
            expected['stats'] = read_stats
        case['expected'] = expected
    READS.append(case)


def write_ipc(table_or_batches, schema, fmt, options, metadata=None, custom=None, chunk=None):
    sink = io.BytesIO()
    opts = write_options(options)
    if fmt == 'file':
        writer = ipc.new_file(sink, schema, options=opts, metadata=metadata)
    else:
        writer = ipc.new_stream(sink, schema, options=opts)
    if isinstance(table_or_batches, pa.Table):
        writer.write_table(table_or_batches, max_chunksize=chunk)
    else:
        for i, b in enumerate(table_or_batches):
            writer.write_batch(b, custom_metadata=custom[i] if custom else None)
    writer.close()
    return sink.getvalue(), stats(writer.stats)


def write_case(name, data, schema, fmt, options, method):
    def go():
        return write_ipc(data, schema, fmt, options, chunk=4 if method == 'chunked' else None)[1]
    result, error = attempt(go)
    batches = data.to_batches() if isinstance(data, pa.Table) else data
    WRITES.append({
        'id': name, 'format': fmt, 'options': options, 'method': method,
        'input': batches_stream(batches, schema),
        'expected': {'error': error} if error else {'stats': result},
    })


OPTIONS = [
    {},
    {'compression': 'lz4'},
    {'compression': 'zstd'},
    {'compression': ['zstd', 9]},
    {'metadata_version': 3},
    {'use_legacy_format': True},
    {'metadata_version': 3, 'compression': 'lz4'},
]


def ipc_cases():
    table = table_all()
    for fmt in ('stream', 'file'):
        for options in OPTIONS:
            label = json.dumps(options, sort_keys=True)
            data, _ = write_ipc(table, table.schema, fmt, options, chunk=4)
            read_case(f'{fmt} all types {label}', data, fmt)
            write_case(f'{fmt} all types {label}', table, table.schema, fmt, options, 'chunked')
        small = table_small()
        data, _ = write_ipc(small, small.schema, fmt, {})
        for included in ([0], [2, 0], [0, 0], [], [3], [-1]):
            read_case(f'{fmt} included {included}', data, fmt, {'included_fields': included})
        # Custom metadata on batches and the footer.
        batches = small.to_batches(max_chunksize=2)
        data, _ = write_ipc(batches, small.schema, fmt, {},
                            metadata={'foot': 'er', 'k': ''} if fmt == 'file' else None,
                            custom=[{'n': '0'}, None, {'n': '2', 'x': 'y'}])
        read_case(f'{fmt} custom metadata', data, fmt)
        # Dictionary sequences: growth, replacement, nested.
        for words, label in ((['a', 'b'], ['a', 'b', 'c'], ['a', 'b', 'c', 'd']), 'growing'), \
                            ((['a', 'b'], ['z'], ['z', 'y']), 'replaced'):
            schema, batches = dict_batches(words)
            for deltas in (False, True):
                options = {'emit_dictionary_deltas': deltas}
                write_case(f'{fmt} {label} deltas={deltas}', batches, schema, fmt, options, 'batches')
                result, error = attempt(lambda: write_ipc(batches, schema, fmt, options)[0])
                if result is not None:
                    read_case(f'{fmt} {label} deltas={deltas}', result, fmt)
        schema, batches = dict_batches([['a', 'b'], ['z']])
        chunks = pa.Table.from_batches(batches)
        for unify in (False, True):
            options = {'unify_dictionaries': unify}
            write_case(f'{fmt} unify={unify}', chunks, schema, fmt, options, 'table')
            result, _ = attempt(lambda: write_ipc(chunks, schema, fmt, options)[0])
            if result is not None:
                read_case(f'{fmt} unify={unify}', result, fmt)
        write_case(f'{fmt} chunked', table_small(), table_small().schema, fmt, {'compression': 'zstd'}, 'chunked')
        nested = pa.array([['a', 'b'], None, ['b']], pa.list_(pa.dictionary(pa.int16(), pa.string())))
        t = pa.table({'n': nested, 'm': pa.array(['x', 'y', 'x']).dictionary_encode()})
        data, _ = write_ipc(t, t.schema, fmt, {'compression': 'lz4'})
        read_case(f'{fmt} nested dictionary lz4', data, fmt)
        empty = pa.table({'a': pa.array([], pa.int32()), 'd': pa.array([], pa.string()).dictionary_encode()})
        data, _ = write_ipc(empty, empty.schema, fmt, {'compression': 'zstd'})
        read_case(f'{fmt} empty', data, fmt)
        data, _ = write_ipc([], small.schema, fmt, {})
        read_case(f'{fmt} no batches', data, fmt)


def bigendian_cases():
    for path in sorted(BIGENDIAN.glob('generated_*')):
        data = path.read_bytes()
        fmt = 'stream' if path.suffix == '.stream' else 'file'
        read_case(f'bigendian {path.name}', data, fmt)
        if path.name == 'generated_primitive.arrow_file':
            read_case(f'bigendian {path.name} keep endian', data, fmt,
                      {'ensure_native_endian': False})


def feather_cases():
    small = table_small()
    table = table_all().drop_columns(['bv', 'sv', 'lview'])  # lz4 views are fine, kept small
    for kw in ({}, {'compression': 'zstd'}, {'compression': 'uncompressed'},
               {'compression': 'zstd', 'compression_level': 5}, {'chunksize': 3}, {'chunksize': 0}):
        sink = io.BytesIO()
        feather.write_feather(table, sink, **kw)
        label = json.dumps(kw, sort_keys=True)
        read_case(f'feather v2 {label}', sink.getvalue(), 'feather')
        read_case(f'feather v2 as ipc {label}', sink.getvalue(), 'file')
    sink = io.BytesIO()
    feather.write_feather(small, sink)
    v2 = sink.getvalue()
    for columns in (['f', 's'], ['s', 's'], [0, 2], [2, 0], ['q'], [7], [0, 's'], []):
        if columns == [2, 0]:
            continue  # PyArrow 26 bug: read_indices sorts, then select() raises IndexError.
        read_case(f'feather v2 columns {columns}', v2, 'feather', columns=columns)
    v1_table = pa.table({
        'b': pa.array([True, None, False]), 'i8': pa.array([1, None, 3], pa.int8()),
        'i16': pa.array([1, None, 3], pa.int16()), 'i32': pa.array([1, None, 3], pa.int32()),
        'u8': pa.array([1, 2, None], pa.uint8()), 'u64': pa.array([1, 2, None], pa.uint64()),
        'f32': pa.array([1.5, None, 2.0], pa.float32()), 'f64': pa.array([1.5, None, 2.0]),
        's': pa.array(['a', None, 'bcd']), 'ls': pa.array(['a', None, 'bcd'], pa.large_string()),
        'bin': pa.array([b'a', None, b''], pa.binary()), 'lbin': pa.array([b'a', None, b''], pa.large_binary()),
        'dict': pa.array(['a', 'b', 'a']).dictionary_encode(),
        'dictord': pa.DictionaryArray.from_arrays(pa.array([0, None, 1], pa.int16()), pa.array(['x', 'y']), ordered=True),
        'ts': pa.array([1, None, 3], pa.timestamp('ms', 'UTC')), 'tsn': pa.array([1, None, 3], pa.timestamp('ns')),
        'date': pa.array([1, None, 3], pa.date32()), 'time': pa.array([1, None, 3], pa.time32('s')),
        'tms': pa.array([1, None, 3], pa.time32('ms')),
        'nulls': pa.nulls(3), 'nonull': pa.array([1, 2, 3], pa.int64()),
    })
    for t, label in ((v1_table, 'types'), (v1_table.slice(1, 2), 'slice'),
                     (pa.table({'a': pa.array([], pa.int32())}), 'empty'), (pa.table({}), 'no columns')):
        sink = io.BytesIO()
        feather.write_feather(t, sink, version=1)
        read_case(f'feather v1 {label}', sink.getvalue(), 'feather')
        if label == 'types':
            read_case('feather v1 columns', sink.getvalue(), 'feather', columns=['s', 'i8', 's'])
            read_case('feather v1 columns idx', sink.getvalue(), 'feather', columns=[3, 0])
    for data, label in ((b'', 'empty'), (b'hello world, not feather', 'junk'),
                        (b'ARROW1\0\0' + b'x' * 30, 'no footer')):
        read_case(f'feather {label}', data, 'feather')


def message_cases():
    small = table_small()
    batch = small.to_batches()[0]
    schema = small.schema.with_metadata({'k': 'v'})
    for name, data in (('schema', schema.serialize()), ('batch', batch.serialize())):
        m = ipc.read_message(data)
        case = {'id': f'message {name}', 'file': file(data.to_pybytes()),
                'type': m.type, 'metadata_version': m.metadata_version.value,
                'metadata_length': m.metadata.size, 'body_length': m.body.size,
                'serialized': b64(m.serialize()), 'with': stream(schema.empty_table())}
        s, error = attempt(lambda: ipc.read_schema(data))
        case['schema'] = {'error': error} if error else {'table': stream(s.empty_table())}
        b, error = attempt(lambda: ipc.read_record_batch(data, schema))
        case['batch'] = {'error': error} if error else {'table': stream(pa.Table.from_batches([b]))}
        MESSAGES.append(case)
    MESSAGES.append({'id': 'record batch size', 'input': stream(small),
                     'size': ipc.get_record_batch_size(batch)})
    MESSAGES.append({'id': 'schema serialize', 'input': stream(small.replace_schema_metadata({'k': 'v'})),
                     'serialized': b64(schema.serialize())})
    for fmt_options in ({}, {'metadata_version': 3}, {'use_legacy_format': True}):
        data, _ = write_ipc(small, small.schema, 'stream', fmt_options)
        reader = ipc.MessageReader.open_stream(pa.py_buffer(data))
        MESSAGES.append({'id': f'message reader {json.dumps(fmt_options)}', 'file': file(data),
                         'messages': [[m.type, m.metadata_version.value, m.body.size] for m in reader]})
    for data, label in ((b'', 'empty'), (b'\xff\xff\xff\xff\x10\x00\x00\x00abc', 'short')):
        _, error = attempt(lambda: ipc.read_message(data))
        MESSAGES.append({'id': f'read message {label}', 'file': file(data), 'error': error})


def error_cases():
    for c in ('lz4', 'LZ4', 'lz4_frame', 'zstd', 'ZSTD', 'lz4_raw', 'brotli', 'gzip', 'snappy', '', 'foo'):
        result, error = attempt(lambda: ipc.IpcWriteOptions(compression=c).compression)
        ERRORS.append({'id': f'IpcWriteOptions compression {c!r}', 'call': 'options',
                       'compression': c, 'expected': {'error': error} if error else {'value': result}})
    small = table_small()
    for kw in ({'compression': 'snappy'}, {'compression': 'gzip'}, {'version': 1, 'compression': 'lz4'},
               {'version': 1, 'chunksize': 3}):
        _, error = attempt(lambda: feather.write_feather(small, io.BytesIO(), **kw))
        ERRORS.append({'id': f'write_feather {json.dumps(kw)}', 'call': 'feather',
                       'arguments': kw, 'expected': {'error': error}})
    dup = pa.table([[1], [2]], names=['a', 'a'])
    _, error = attempt(lambda: feather.write_feather(dup, io.BytesIO(), version=1))
    ERRORS.append({'id': 'write_feather v1 duplicate names', 'call': 'feather', 'input': stream(dup),
                   'arguments': {'version': 1}, 'expected': {'error': error}})


def main():
    ipc_cases()
    bigendian_cases()
    feather_cases()
    message_cases()
    error_cases()
    document = {'pyarrow': pa.__version__, 'files': FILES, 'reads': READS, 'writes': WRITES,
                'messages': MESSAGES, 'errors': ERRORS}
    parts = []
    for key, value in document.items():
        if isinstance(value, list):
            rows = ',\n'.join(json.dumps(v) for v in value)
            parts.append(f'"{key}": [\n{rows}\n]')
        else:
            parts.append(f'"{key}": {json.dumps(value)}')
    OUT.write_text('{\n' + ',\n'.join(parts) + '\n}\n')
    print(f'{len(READS)} reads, {len(WRITES)} writes, {len(MESSAGES)} messages, '
          f'{len(ERRORS)} errors -> {OUT} ({OUT.stat().st_size} bytes)')


if __name__ == '__main__':
    main()
