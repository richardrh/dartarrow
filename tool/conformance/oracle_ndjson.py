#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.json (line-delimited JSON).

Each case holds JSON bytes, the options and what PyArrow reads (as an Arrow
IPC stream) or the error class. An explicit schema travels as an IPC
schema.

    .venv/bin/python tool/conformance/oracle_ndjson.py
"""
import base64
import gzip
import io
import json
import sys
import tempfile
from pathlib import Path

import pyarrow as pa
import pyarrow.json as pj

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

OUT = Path('test/conformance/fixtures/ndjson_pyarrow.json')
CASES = []


def b64(data):
    return base64.b64encode(data).decode()


def stream(table):
    sink = io.BytesIO()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table.combine_chunks())
    return b64(sink.getvalue())


def read(name, data, how='read', path=None, block_size=None, schema=None, **parse):
    described = dict(parse)
    if schema is not None:
        parse['explicit_schema'] = schema
        described['explicit_schema'] = stream(schema.empty_table())
    if block_size is not None:
        described['block_size'] = block_size
    try:
        with tempfile.TemporaryDirectory() as tmp:
            source = io.BytesIO(data)
            if path is not None:
                source = str(Path(tmp) / path)
                Path(source).write_bytes(data)
            # Threaded reading races between blocks when promoting types.
            ro = pj.ReadOptions(use_threads=False, block_size=block_size or 1 << 20)
            po = pj.ParseOptions(**parse) if parse else None
            if how == 'read':
                table = pj.read_json(source, read_options=ro, parse_options=po)
                expected = {'value': stream(table), 'rows': table.num_rows}
            else:
                reader = pj.open_json(source, read_options=ro, parse_options=po)
                schema = reader.schema
                batches = list(reader)
                table = pa.Table.from_batches(batches, schema=schema)
                expected = {'value': stream(table), 'rows': table.num_rows,
                            'lengths': [len(b) for b in batches]}
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    case = {'id': name, 'how': how, 'data': b64(data), 'options': described,
            'expected': expected}
    if path is not None:
        case['path'] = path
    CASES.append(case)


def both(name, data, **kw):
    read(name, data, **kw)
    read(f'{name} open', data, 'open', **kw)


def lines(*rows):
    return ''.join(r + '\n' for r in rows).encode()


# ------------------------------------------------------------- inference

INFER = {
    'ints': lines('{"a":1}', '{"a":-2}', '{"a":0}'),
    'int64 bounds': lines('{"a":9223372036854775807}', '{"a":-9223372036854775808}'),
    'int beyond int64': lines('{"a":1}', '{"a":9223372036854775808}'),
    'int then double': lines('{"a":1}', '{"a":2.5}'),
    'double first': lines('{"a":2.5}', '{"a":1}'),
    'exponents': lines('{"a":1e3}', '{"a":-1.5E-3}', '{"a":0.0}'),
    'nan and inf': lines('{"a":NaN}', '{"a":-Infinity}', '{"a":Inf}', '{"a":-NaN}'),
    'bools': lines('{"a":true}', '{"a":false}', '{"a":null}'),
    'strings': lines('{"a":"x"}', '{"a":""}', '{"a":"h\\u00e9\\n\\"\\\\\\/\\b\\f\\r\\t"}'),
    'surrogates': lines('{"a":"\\ud83d\\ude00"}'),
    'raw utf8': lines('{"a":"日本"}'),
    'timestamps': lines('{"a":"2020-01-01"}', '{"a":"2020-01-01 00:00:00+01:00"}',
                        '{"a":"2020-01-01T12:34:56Z"}'),
    'timestamp with fraction': lines('{"a":"2020-01-01 00:00:00.5"}'),
    'timestamp then string': lines('{"a":"2020-01-01"}', '{"a":"x"}'),
    'nulls only': lines('{"a":null}', '{"a":null}'),
    'null then int': lines('{"a":null}', '{"a":1}'),
    'missing fields': lines('{"a":1}', '{"b":"x"}', '{"a":2,"b":"y"}', '{}'),
    'field order': lines('{"b":1,"a":2}', '{"a":3,"c":4}'),
    'empty objects': lines('{}', '{}'),
    'lists': lines('{"a":[]}', '{"a":[1,null]}', '{"a":null}', '{"a":[2.5]}'),
    'list of nulls': lines('{"a":[null]}', '{"a":[]}'),
    'empty list only': lines('{"a":[]}'),
    'nested lists': lines('{"a":[[1],[],null]}', '{"a":[[2,3]]}'),
    'structs': lines('{"s":{"x":1,"y":"a"}}', '{"s":null}', '{"s":{"y":"b","z":true}}', '{}'),
    'deep': lines('{"b":{"c":[{"d":true}]}}', '{"b":{"c":[{"d":false,"e":1}]}}'),
    'list of structs': lines('{"a":[{"x":1},{"y":2}]}', '{"a":[{"x":3,"y":4}]}'),
    'struct then null': lines('{"s":{"x":1}}', '{"s":null}'),
    'whitespace': b'  {"a" : 1 , "b" :\t[ 1 , 2 ] }  \n\n\n{"a":2}\r\n',
    'same line': b'{"a":1} {"a":2}{"a":3}\n',
    'no trailing newline': b'{"a":1}\n{"a":2}',
    'crlf': b'{"a":1}\r\n{"a":2}\r\n',
    'bom': b'\xef\xbb\xbf{"a":1}\n',
    'empty': b'',
    'whitespace only': b'  \n\n',
    'kind change': lines('{"a":1}', '{"a":"x"}'),
    'kind change bool': lines('{"a":true}', '{"a":1}'),
    'kind change list': lines('{"a":[1]}', '{"a":{"b":1}}'),
    'kind change in list': lines('{"a":[1,"x"]}'),
    'duplicate key': lines('{"a":1,"a":2}'),
    'duplicate new key': lines('{"a":1}', '{"b":1,"b":2}'),
    'top-level array': lines('{"a":1}', '[1]'),
    'top-level number': lines('1'),
    'truncated': b'{"a":1}\n{"a":',
    'garbage': lines('{"a":1}', 'nope'),
    'trailing comma': lines('{"a":1,}'),
    'single quotes': lines("{'a':1}"),
    'leading plus': lines('{"a":+1}'),
    'leading zero': lines('{"a":01}'),
    'bad escape': lines('{"a":"\\x"}'),
    'lone surrogate': lines('{"a":"\\ud83d"}'),
    'control char': b'{"a":"x\ty"}\n',
    'missing colon': lines('{"a" 1}'),
    'unicode key': lines('{"é":1}'),
    'escaped key': lines('{"a\\"b":1}'),
}
for name, data in INFER.items():
    both(name, data)

ROWS = lines(*[f'{{"i":{i},"s":"{"x" * (i % 4)}","f":{i / 2}}}' for i in range(12)])
for size in (8, 16, 24, 40, 100):
    both(f'block_size {size}', ROWS, block_size=size)
both('blocks int then string', lines('{"a":1}', '{"a":2}', '{"a":"x"}'), block_size=9)
both('blocks int then numeric string', lines('{"a":1}', '{"a":2}', '{"a":"5"}'), block_size=9)
both('blocks int then double', lines('{"a":1}', '{"a":2}', '{"a":2.5}'), block_size=9)
both('blocks timestamp then string', lines('{"a":"2020-01-01"}', '{"a":"x"}'), block_size=20)
both('blocks null then int', lines('{"a":null}', '{"a":null}', '{"a":1}'), block_size=11)
both('blocks null then list', lines('{"a":null}', '{"a":[1]}'), block_size=11)
both('blocks null then struct', lines('{"a":null}', '{"a":{"b":1}}'), block_size=11)
both('blocks new field', lines('{"a":1}', '{"a":2,"b":"x"}', '{"c":[true]}'), block_size=10)
both('blocks struct new subfield', lines('{"s":{"x":1}}', '{"s":{"y":2}}'), block_size=14)
both('blocks list then null', lines('{"a":[1]}', '{"a":null}'), block_size=10)
both('blocks empty middle', b'{"a":1}\n\n\n\n\n\n\n\n\n\n{"a":2}\n', block_size=8)
both('blocks straddling', lines('{"a":"' + 'x' * 30 + '"}'), block_size=8)
both('newlines_in_values', b'{"a":\n1}\n{"a":\n2}\n', newlines_in_values=True)
both('newlines_in_values blocks', b'{"a":\n1}\n{"a":\n2}\n{"a":3}\n', block_size=7,
     newlines_in_values=True)
both('newline in value without option', b'{"a":\n1}\n')
both('newline in value without option blocks', b'{"a":\n1}\n{"a":2}\n', block_size=6)

# --------------------------------------------------------- explicit schema

ROW = lines('{"a":1,"b":"x","c":2.5}', '{"a":null,"c":3,"d":true}')
S = pa.schema([('a', pa.int32()), ('b', pa.string())])
for behavior in ('infer', 'ignore', 'error'):
    both(f'schema {behavior}', ROW, schema=S, unexpected_field_behavior=behavior)
    both(f'schema nested {behavior}', lines('{"s":{"x":1,"y":2},"t":1}'),
         schema=pa.schema([('s', pa.struct([('x', pa.int8())]))]),
         unexpected_field_behavior=behavior)
read('bad behavior', ROW, unexpected_field_behavior='nope')
both('schema missing column', lines('{"b":"x"}'), schema=S)
both('schema not null field absent', lines('{"b":"x"}'),
     schema=pa.schema([pa.field('a', pa.int32(), False)]))
both('schema not null field null', lines('{"a":null}'),
     schema=pa.schema([pa.field('a', pa.int32(), False)]))
both('schema not null field present', lines('{"a":1}'),
     schema=pa.schema([pa.field('a', pa.int32(), False, {'k': 'v'})]))
both('schema empty', ROW, schema=pa.schema([]))
both('schema empty ignore', ROW, schema=pa.schema([]), unexpected_field_behavior='ignore')

TYPES = {
    'int8': (pa.int8(), ['1', '-128', 'null']),
    'int8 overflow': (pa.int8(), ['128']),
    'uint64': (pa.uint64(), ['18446744073709551615']),
    'uint8 negative': (pa.uint8(), ['-1']),
    'int from float': (pa.int64(), ['1.0']),
    'int from string': (pa.int64(), ['"1"']),
    'float32': (pa.float32(), ['1.5', '0.1', 'NaN']),
    'float64': (pa.float64(), ['1', '1e308', '-0.0']),
    'float16': (pa.float16(), ['1']),
    'bool': (pa.bool_(), ['true', 'null']),
    'bool from number': (pa.bool_(), ['1']),
    'string': (pa.string(), ['"x"', 'null']),
    'string from number': (pa.string(), ['1']),
    'large_string': (pa.large_string(), ['"x"']),
    'string_view': (pa.string_view(), ['"x"', 'null']),
    'binary': (pa.binary(), ['"x"']),
    'large_binary': (pa.large_binary(), ['"x"']),
    'binary_view': (pa.binary_view(), ['"x"']),
    'fixed_size_binary': (pa.binary(1), ['"x"']),
    'timestamp s': (pa.timestamp('s'), ['"2020-01-01T00:00:00Z"', '"2020-01-01 01:02"']),
    'timestamp ms': (pa.timestamp('ms'), ['"2020-01-01T00:00:00.123"']),
    'timestamp ns tz': (pa.timestamp('ns', 'UTC'), ['"2020-01-01T00:00:00.123456789+01:00"']),
    'timestamp bad': (pa.timestamp('s'), ['"x"']),
    'timestamp from number': (pa.timestamp('s'), ['1']),
    'date32': (pa.date32(), ['5', '-1']),
    'date32 from string': (pa.date32(), ['"2020-01-01"']),
    'date64': (pa.date64(), ['86400000']),
    'time32': (pa.time32('s'), ['3600']),
    'time64': (pa.time64('us'), ['1']),
    'duration': (pa.duration('s'), ['1']),
    'decimal128': (pa.decimal128(4, 2), ['"1.50"', '2', '-0.5', 'null']),
    # 123.5 to decimal128(4, 2): PyArrow checks the precision before
    # rescaling and returns 12350, beyond the type's precision; left out.
    'decimal128 scale': (pa.decimal128(4, 2), ['1.234']),
    'decimal32': (pa.decimal32(4, 2), ['1.5']),
    'decimal64': (pa.decimal64(10, 2), ['"1.5"']),
    'decimal256': (pa.decimal256(40, 2), ['1.5']),
    'dictionary': (pa.dictionary(pa.int32(), pa.string()), ['"x"']),
    'list': (pa.list_(pa.int16()), ['[1,2]', 'null', '[]']),
    'list field name': (pa.list_(pa.field('v', pa.int16(), False)), ['[1]']),
    'list null item not nullable': (pa.list_(pa.field('v', pa.int16(), False)), ['[null]']),
    'large_list': (pa.large_list(pa.int16()), ['[1]']),
    'fixed_size_list': (pa.list_(pa.int16(), 2), ['[1,2]']),
    'map': (pa.map_(pa.string(), pa.int8()), ['[]']),
    'struct': (pa.struct([('x', pa.int8()), ('y', pa.string())]), ['{"x":1}', 'null']),
    'null': (pa.null(), ['null']),
    'null with value': (pa.null(), ['1']),
}
for name, (typ, values) in TYPES.items():
    both(f'type {name}', lines(*[f'{{"v":{v}}}' for v in values]),
         schema=pa.schema([('v', typ)]))

# ---------------------------------------------------------- compression

PLAIN = lines('{"a":1}', '{"a":2}')
both('gzip path', gzip.compress(PLAIN, mtime=0), path='data.json.gz')
both('plain path', PLAIN, path='data.json')

if __name__ == '__main__':
    OUT.write_text('{"pyarrow": "%s",\n"cases": [\n%s\n]}\n' % (
        pa.__version__, ',\n'.join(json.dumps(c, ensure_ascii=False) for c in CASES)))
    print(len(CASES), 'cases', OUT.stat().st_size, 'bytes')
