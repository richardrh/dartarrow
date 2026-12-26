#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.csv.

Each case holds CSV bytes (or a table to write), the options and what
PyArrow reads (as an Arrow IPC stream) or writes (as bytes), or the error
class. Column types travel as an IPC schema.

    .venv/bin/python tool/conformance/oracle_csv.py
"""
import base64
import datetime
import decimal
import gzip
import io
import json
import math
import sys
import tempfile
from pathlib import Path

import pyarrow as pa
import pyarrow.csv as csv

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

OUT = Path('test/conformance/fixtures/csv_pyarrow.json')
CASES = []


def b64(data):
    return base64.b64encode(data).decode()


def stream(table, binary=False):
    """`table` as an IPC stream; with `binary`, strings (which may not be
    valid UTF-8) are viewed as binary."""
    if binary:
        table = pa.table([pa.chunked_array([k.view(pa.binary()) for k in c.chunks], pa.binary())
                          if pa.types.is_string(c.type) else c
                          for c in table.columns], names=table.column_names)
    sink = io.BytesIO()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table.combine_chunks())
    return b64(sink.getvalue())


def schema_of(types):
    return stream(pa.schema(list(types.items())).empty_table())


# Handlers by name; 'record' skips and records each row it sees.
SEEN = []
HANDLERS = {
    'skip': lambda row: 'skip',
    'error': lambda row: 'error',
    'bad': lambda row: 'neither',
    'record': lambda row: SEEN.append(list(row)) or 'skip',
}


def options(spec):
    """PyArrow options and their JSON description from `spec`."""
    ro = dict(spec.get('read', {}))
    po = dict(spec.get('parse', {}))
    co = dict(spec.get('convert', {}))
    described = {'read': dict(ro), 'parse': dict(po), 'convert': dict(co)}
    if 'invalid_row_handler' in po:
        po['invalid_row_handler'] = HANDLERS[po['invalid_row_handler']]
    if 'column_types' in co:
        described['convert']['column_types'] = schema_of(co['column_types'])
    if 'default_column_type' in co:
        described['convert']['default_column_type'] = schema_of(
            {'t': co['default_column_type']})
    if 'timestamp_parsers' in co:
        described['convert']['timestamp_parsers'] = [
            {'iso8601': True} if p == 'ISO8601' else p for p in co['timestamp_parsers']]
        co['timestamp_parsers'] = [
            csv.ISO8601 if p == 'ISO8601' else p for p in co['timestamp_parsers']]
    return described, ro, po, co


def read(name, data, how='read', path=None, binary=False, **spec):
    """A read_csv ('read') or open_csv ('open') case over `data`."""
    described, ro, po, co = options(spec)
    SEEN.clear()
    expected = {}
    try:
        with tempfile.TemporaryDirectory() as tmp:
            source = io.BytesIO(data)
            if path is not None:
                source = str(Path(tmp) / path)
                Path(source).write_bytes(data)
            args = dict(read_options=csv.ReadOptions(**ro) if ro else None,
                        parse_options=csv.ParseOptions(**po) if po else None,
                        convert_options=csv.ConvertOptions(**co) if co else None)
            if how == 'read':
                table = csv.read_csv(source, **args)
                expected = {'value': stream(table, binary), 'rows': table.num_rows}
                if binary:
                    expected['schema'] = str(table.schema)
            else:
                reader = csv.open_csv(source, **args)
                schema = reader.schema
                batches = list(reader)
                table = pa.Table.from_batches(batches, schema=schema)
                expected = {'value': stream(table), 'rows': table.num_rows,
                            'lengths': [len(b) for b in batches]}
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    if spec.get('parse', {}).get('invalid_row_handler') == 'record':
        expected['invalid'] = [list(r) for r in SEEN]
    case = {'id': name, 'how': how, 'data': b64(data), 'options': described,
            'expected': expected}
    if path is not None:
        case['path'] = path
    CASES.append(case)


def write(name, table, batches=None, **options):
    """A write_csv case: `table` written whole, or `batches` via CSVWriter."""
    sink = io.BytesIO()
    try:
        wo = csv.WriteOptions(**options) if options else None
        if batches is None:
            csv.write_csv(table, sink, write_options=wo)
        else:
            with csv.CSVWriter(sink, table.schema, write_options=wo) as writer:
                for batch in batches:
                    writer.write(batch)
        expected = {'bytes': b64(sink.getvalue())}
    except Exception as e:  # noqa: BLE001
        expected = {'error': error_class(e)}
    CASES.append({'id': name, 'how': 'write', 'table': stream(table),
                  'batches': batches is not None and [len(b) for b in batches],
                  'options': options, 'expected': expected})


# ------------------------------------------------------------- inference

COLUMNS = {
    'null': ['', 'NA', 'null', 'N/A', 'nan'],
    'int': ['1', '-2', '0', '9223372036854775807', '-9223372036854775808'],
    'int padded': [' 1', '2 ', '\t3', '007', '-0'],
    'hex': ['0x1F', '0XfF', '0x7fffffffffffffff', '0xFFFFFFFFFFFFFFFF', '12'],
    'int with nulls': ['1', '', 'NA', '4', 'null'],
    'int overflow': ['1', '9223372036854775808', '2', '3', '4'],
    'bool': ['true', 'False', 'TRUE', 'false', ''],
    'bool and int': ['1', '0', 'true', '1', ''],
    'date': ['2020-01-01', '1970-01-01', '0001-12-31', '9999-12-31', ''],
    'bad date': ['2020-01-01', '2021-02-30', '2020-01-01', '2020-01-01', ''],
    'date with space': ['2020-01-01', ' 2020-01-02', '2020-01-03', '', ''],
    'time': ['12:30', '00:00:00', '23:59:59', '', '01:02'],
    'time fraction': ['12:30:00.5', '00:00:00', '', '', ''],
    'timestamp': ['2020-01-01 12:00', '2020-01-01T00:00:00', '2020-01-01', '2020-01-01 13', ''],
    'timestamp ns': ['2020-01-01 12:00:00.123456789', '2020-01-01', '', '', ''],
    'timestamp tz': ['2020-01-01 12:00Z', '2020-01-01T00:00:00+0130', '2020-01-01 01:00:00-05:00',
                     '2020-01-01 00:00+05', ''],
    'timestamp tz ns': ['2020-01-01 12:00:00.5Z', '2020-01-01T00:00:00Z', '', '', ''],
    'timestamp mixed zone': ['2020-01-01 12:00Z', '2020-01-01 12:00', '', '', ''],
    'real': ['1.5', '-2', '1e10', '.5', '5.'],
    'real spellings': ['inf', '-Infinity', '+1.5', '1E-3', 'NaN'],
    'real padded': [' 1.5 ', '2', '3.25', '', ''],
    'real exact': ['0.1', '1.7976931348623157e308', '4.9e-324', '123456789012345678901234567890',
                   '2.2250738585072014e-308'],
    'real overflow': ['1e400', '-1e400', '1e-400', '1', ''],
    'text': ['a', 'b', '', 'NA', 'héllo'],
    'text after real': ['1.5', '2', 'x', '', ''],
    'binary': ['a', '\udcff', 'b', '', ''],
    'quoted nulls': ['"NA"', '""', '1', '2', '3'],
    'whitespace only': [' ', '  ', '\t', '', ''],
}


def column_csv(values):
    rows = ['x'] + values
    return '\n'.join(rows).encode('utf-8', 'surrogateescape') + b'\n'


for name, values in COLUMNS.items():
    read(f'infer {name}', column_csv(values))
    read(f'infer {name} blocks', column_csv(values), read={'block_size': 8})
    read(f'open {name}', column_csv(values), 'open', read={'block_size': 8})

read('infer across blocks int then real', b'x\n' + b'1\n' * 20 + b'1.5\n', read={'block_size': 16})
read('infer across blocks int then text', b'x\n' + b'1\n' * 20 + b'a\n', read={'block_size': 16})
read('open across blocks int then real', b'x\n' + b'1\n' * 20 + b'1.5\n', 'open',
     read={'block_size': 16})
read('open first block empty values', b'x,y\n,\n,\n1,a\n2,b\n', 'open', read={'block_size': 5})
read('several columns', b'a,b,c,d\n1,x,2020-01-01,true\n2,y,2020-01-02,false\n')
read('header only', b'a,b\n')
read('header only open', b'a,b\n', 'open')
read('only empty lines after header', b'a\n\n\n\n')

# ---------------------------------------------------------------- dict

for card in (1, 2, 3, 50):
    read(f'auto dict cardinality {card}', b'x\na\nb\na\nc\nb\n',
         convert={'auto_dict_encode': True, 'auto_dict_max_cardinality': card})
read('auto dict binary', b'x\na\n\xff\na\n', convert={'auto_dict_encode': True})
read('auto dict binary over cardinality', b'x\na\n\xff\nb\nc\n',
     convert={'auto_dict_encode': True, 'auto_dict_max_cardinality': 1})
read('auto dict numbers stay', b'x\n1\n2\n', convert={'auto_dict_encode': True})
read('auto dict blocks', b'x\na\nb\nc\nd\ne\n', read={'block_size': 4},
     convert={'auto_dict_encode': True, 'auto_dict_max_cardinality': 2})
read('auto dict nulls', b'x\na\n\nNA\nb\n',
     convert={'auto_dict_encode': True, 'strings_can_be_null': True})

# ---------------------------------------------------------- read options

TEN = b'h1,h2\n' + b''.join(b'%d,%d\n' % (i, i * i) for i in range(10))
for skip in (0, 1, 3, 11, 12):
    read(f'skip_rows {skip}', TEN, read={'skip_rows': skip})
    read(f'skip_rows_after_names {skip}', TEN, read={'skip_rows_after_names': skip})
read('skip_rows counts empty lines', b'\n\nx\n1\n', read={'skip_rows': 2})
read('skip_rows with quoted newline', b'"a\nb"\nx\n1\n', read={'skip_rows': 1})
read('skip_rows_after_names blocks', TEN, read={'skip_rows_after_names': 4, 'block_size': 7})
read('skip_rows_after_names newlines_in_values', b'a\n"x\ny"\n1\n2\n',
     read={'skip_rows_after_names': 1}, parse={'newlines_in_values': True})
read('skip_rows_after_names empty lines', b'a\n\n\n1\n2\n', read={'skip_rows_after_names': 2})
read('column_names', TEN, read={'column_names': ['p', 'q']})
read('column_names wrong count', TEN, read={'column_names': ['p']})
read('column_names and skip', TEN, read={'column_names': ['p', 'q'], 'skip_rows': 1})
read('autogenerate', TEN, read={'autogenerate_column_names': True})
read('autogenerate and names', TEN,
     read={'autogenerate_column_names': True, 'column_names': ['a', 'b']})
read('duplicate names', b'a,a,b\n1,2,3\n')
read('quoted names', b'"a,b","c""d"\n1,2\n')
read('negative skip', TEN, read={'skip_rows': -1})
read('negative skip after names', TEN, read={'skip_rows_after_names': -1})
read('block_size 0', TEN, read={'block_size': 0})
for size in (1, 2, 3, 5, 6, 7, 13, 64):
    read(f'block_size {size}', TEN, read={'block_size': size})
    read(f'open block_size {size}', TEN, 'open', read={'block_size': size})
read('long row straddles', b'a,b\n1,2\n' + b'x' * 40 + b',y\n3,4\n', read={'block_size': 12})
read('header larger than block', b'abcdefgh,ijklmnop\n1,2\n', read={'block_size': 5})
read('latin1', 'a,b\nh\xe9,\xff\n'.encode('latin1'), read={'encoding': 'latin1'})
read('ascii error', 'a\n\xe9\n'.encode('latin1'), read={'encoding': 'ascii'})
read('ascii', b'a\nx\n', read={'encoding': 'ascii'})
read('utf8 name', b'a\nx\n', read={'encoding': 'utf-8'})
read('use_threads false', b'a\n1\n', read={'use_threads': False})

# ---------------------------------------------------------- parse options

read('delimiter', b'a;b\n1;2,5\n', parse={'delimiter': ';'})
read('delimiter tab', b'a\tb\n1\t \n', parse={'delimiter': '\t'})
read('delimiter newline', b'a\n', parse={'delimiter': '\n'})
read('delimiter two chars', b'a\n', parse={'delimiter': ';;'})
read('delimiter non-ascii', b'a\n', parse={'delimiter': '\xe9'})
read('quote_char single', b"a,b\n'x,y',\"z\"\n", parse={'quote_char': "'"})
read('quote_char none', b'a,b\n"x,y\n', parse={'quote_char': False})
read('quote_char newline', b'a\n', parse={'quote_char': '\n'})
read('double_quote', b'a\n"x""y"\n')
read('double_quote off', b'a\n"x""y"\n', parse={'double_quote': False})
read('escape', b'a,b\nx\\,y,\\"z\n"q\\"r",s\n', parse={'escape_char': '\\'})
read('escape newline', b'a\n', parse={'escape_char': '\r'})
read('escape at end', b'a\nx\\', parse={'escape_char': '\\'})
read('escape newline value', b'a\nx\\\ny\n', parse={'escape_char': '\\'})
read('newline in quotes', b'a,b\n"x\ny",1\n"p\r\nq",2\n')
read('newline in quotes blocks', b'a,b\n"x\ny",1\n"p\nq",2\n', read={'block_size': 6})
read('newline in quotes blocks serial', b'a,b\n"x\ny",1\n"p\nq",2\n',
     read={'block_size': 6, 'use_threads': False})
read('newlines_in_values blocks', b'a,b\n"x\ny",1\n"p\nq",2\n', read={'block_size': 6},
     parse={'newlines_in_values': True})
read('newlines_in_values open', b'a,b\n"x\ny",1\n"p\nq",2\n', 'open', read={'block_size': 6},
     parse={'newlines_in_values': True})
read('newlines_in_values escape', b'a\n"x\\"\ny"\n2\n', read={'block_size': 4},
     parse={'newlines_in_values': True, 'escape_char': '\\'})
read('newlines_in_values unquoted', b'a\nx\ny\n', read={'block_size': 3},
     parse={'newlines_in_values': True, 'quote_char': False})
read('ignore_empty_lines off', b'a\n1\n\n2\n')
read('ignore_empty_lines off', b'a\n1\n\n2\n', parse={'ignore_empty_lines': False})
read('ignore_empty_lines off two columns', b'a,b\n1,2\n\n3,4\n',
     parse={'ignore_empty_lines': False})
read('ignore_empty_lines off first', b'\na\n1\n', parse={'ignore_empty_lines': False})
read('empty lines before header', b'\n\r\n\na\n1\n')
read('crlf', b'a,b\r\n1,2\r\n3,4\r\n')
read('cr', b'a,b\r1,2\r3,4\r')
read('crlf across blocks', b'a,b\r\n1,2\r\n3,4\r\n', read={'block_size': 5})
read('bom', b'\xef\xbb\xbfa\n1\n')
read('bom only', b'\xef\xbb\xbf')
read('truncated bom', b'\xef\xbb', read={'block_size': 2})
read('no trailing newline', b'a,b\n1,2')
read('unterminated quote', b'a,b\n1,"2\n')
read('quote then text', b'a\n"ab"cd\n')
read('trailing delimiter', b'a,b\n1,\n')
read('trailing delimiter at end', b'a,b\n1,')
read('trailing quoted delimiter at end', b'a,b,c\n1,"2",',
     convert={'quoted_strings_can_be_null': False, 'strings_can_be_null': True})
read('too many columns', b'a,b\n1,2,3\n')
read('too few columns', b'a,b\n1\n')
read('long invalid row', b'a,b\n' + b'x' * 150 + b'\n')
read('empty', b'')
read('header without newline', b'a,b')
read('only newlines', b'\n\n')
read('nul byte', b'a\nx\x00y\n')
for handler in ('skip', 'error', 'bad', 'record'):
    read(f'invalid_row_handler {handler}', b'a,b\n1,2\n3\n4,5,6\n7,8\n',
         parse={'invalid_row_handler': handler})
read('invalid_row_handler record serial', b'a,b\n1,2\n\n3\n4,5,6\n7,8\n',
     read={'use_threads': False, 'skip_rows': 0},
     parse={'invalid_row_handler': 'record'})
read('invalid_row_handler record serial skips', b'#c\na,b\n1,2\n3\n4,5,6\n7,8\n',
     read={'use_threads': False, 'skip_rows': 1, 'skip_rows_after_names': 1, 'block_size': 6},
     parse={'invalid_row_handler': 'record'})
read('invalid_row_handler open', b'a,b\n1,2\n3\n4,5,6\n7,8\n', 'open',
     read={'use_threads': False}, parse={'invalid_row_handler': 'record'})
read('invalid_row_handler all skipped', b'a,b\n3\n4,5,6\n',
     parse={'invalid_row_handler': 'skip'})

# -------------------------------------------------------- convert options

NULLY = b'x,y\n,""\nNA,"NA"\nnull,abc\nfoo,1\n'
read('null_values default', NULLY)
read('null_values custom', NULLY, convert={'null_values': ['foo', 'abc']})
read('null_values empty', NULLY, convert={'null_values': []})
read('strings_can_be_null', NULLY, convert={'strings_can_be_null': True})
read('quoted_strings_can_be_null off', NULLY,
     convert={'strings_can_be_null': True, 'quoted_strings_can_be_null': False})
read('quoted nulls typed', b'x\n"NA"\n1\n', convert={'quoted_strings_can_be_null': False})
read('true_values custom', b'x\nyes\nno\n',
     convert={'true_values': ['yes'], 'false_values': ['no']})
read('true_values typed', b'x\nyes\nno\nmaybe\n',
     convert={'true_values': ['yes'], 'false_values': ['no'], 'column_types': {'x': pa.bool_()}})
read('true and false overlap', b'x\nyes\n',
     convert={'true_values': ['yes'], 'false_values': ['yes']})
read('decimal_point', b'x;y\n1,5;2\n-0,25;3\n', parse={'delimiter': ';'},
     convert={'decimal_point': ','})
read('decimal_point rejects dot', b'x;y\n1.5;2\n', parse={'delimiter': ';'},
     convert={'decimal_point': ',', 'column_types': {'x': pa.float64()}})
read('decimal_point decimal', b'x;y\n1,25;2\n', parse={'delimiter': ';'},
     convert={'decimal_point': ',', 'column_types': {'x': pa.decimal128(5, 2)}})
read('decimal_point float32', b'x;y\n1,25;2\n', parse={'delimiter': ';'},
     convert={'decimal_point': ',', 'column_types': {'x': pa.float32()}})
read('include_columns', TEN, convert={'include_columns': ['h2']})
read('include_columns reorder', TEN, convert={'include_columns': ['h2', 'h1']})
read('include_columns duplicate', TEN, convert={'include_columns': ['h2', 'h2']})
read('include_columns missing', TEN, convert={'include_columns': ['h2', 'zz']})
read('include_missing_columns', TEN,
     convert={'include_columns': ['zz', 'h1'], 'include_missing_columns': True})
read('include_missing_columns typed', TEN,
     convert={'include_columns': ['zz', 'h1'], 'include_missing_columns': True,
              'column_types': {'zz': pa.list_(pa.int8())}})
read('include_missing without include', TEN, convert={'include_missing_columns': True})
read('check_utf8 off', b'x\n\xff\n', binary=True,
     convert={'check_utf8': False, 'column_types': {'x': pa.string()}})
read('check_utf8 on', b'x\n\xff\n', convert={'column_types': {'x': pa.string()}})
read('check_utf8 off inferred', b'x\n\xff\n', binary=True, convert={'check_utf8': False})
read('default_column_type', TEN, convert={'default_column_type': pa.string()})
read('default_column_type and column_types', TEN,
     convert={'default_column_type': pa.string(), 'column_types': {'h1': pa.int8()}})
read('default_column_type bad', b'x\na\n', convert={'default_column_type': pa.int32()})
read('column_types unknown name', TEN, convert={'column_types': {'nope': pa.int8()}})

TS = b'x\n2020-01-01 12:34:56\n'
for parsers in (['%Y-%m-%d %H:%M:%S'], ['%d/%m/%Y'], ['ISO8601'], ['%d/%m/%Y', 'ISO8601'],
                ['%Y-%m-%dT%H:%M:%S%z'], ['%Y-%m-%d %H:%M:%S', '%d/%m/%Y'],
                ['%d %b %Y'], ['%y%m%d %I:%M %p'], ['%Y-%j'], ['%s']):
    for data in (TS, b'x\n31/12/2020\n', b'x\n2020-01-01T10:00:00+0100\n',
                 b'x\n2020-01-01T10:00:00Z\n', b'x\n05 Mar 2021\n', b'x\n210305 01:30 PM\n',
                 b'x\n2021-060\n', b'x\n 2020-01-01 12:34:56\n'):
        read(f'timestamp_parsers {parsers} {data[2:-1].decode()}', data,
             convert={'timestamp_parsers': parsers})
        read(f'timestamp_parsers typed {parsers} {data[2:-1].decode()}', data,
             convert={'timestamp_parsers': parsers,
                      'column_types': {'x': pa.timestamp('ms', 'UTC')}})
read('timestamp_parsers bad type', TS, convert={'timestamp_parsers': [1]})

# ---------------------------------------------------------- column types

TYPED = {
    'int8': (pa.int8(), ['-128', '127', '', '0x7F', '0xff']),
    'int8 overflow': (pa.int8(), ['128']),
    'int8 hex too long': (pa.int8(), ['0x100']),
    'int16': (pa.int16(), ['-32768', '32767', ' 5 ']),
    'int16 overflow': (pa.int16(), ['-32769']),
    'int32': (pa.int32(), ['-2147483648', '2147483647', '000012']),
    'int32 overflow': (pa.int32(), ['2147483648']),
    'int64': (pa.int64(), ['-9223372036854775808', '9223372036854775807', '0x8000000000000000']),
    'int64 overflow': (pa.int64(), ['-9223372036854775809']),
    'int plus': (pa.int64(), ['+1']),
    'int minus only': (pa.int64(), ['-']),
    'int empty quoted': (pa.int64(), ['""']),
    'uint8': (pa.uint8(), ['0', '255', '0xFF']),
    'uint8 negative': (pa.uint8(), ['-1']),
    'uint16': (pa.uint16(), ['65535']),
    'uint32': (pa.uint32(), ['4294967295']),
    'uint64': (pa.uint64(), ['18446744073709551615', '0', '0xFFFFFFFFFFFFFFFF']),
    'uint64 overflow': (pa.uint64(), ['18446744073709551616']),
    'float32': (pa.float32(), ['1.5', '3.4e38', '1e39', 'nan', '-inf', '0.1']),
    'float64': (pa.float64(), ['1.5', ' 2 ', '-0', '1e-320']),
    'float64 bad': (pa.float64(), ['1.5x']),
    'float16': (pa.float16(), ['1']),
    'decimal128': (pa.decimal128(5, 2), ['1.5', '-123.45', '1e2', '0.001e3', '', ' 7 ', '+1']),
    # '1234.5' to decimal128(5, 2): PyArrow checks the precision before
    # rescaling and returns 123450, beyond the type's precision; left out.
    'decimal128 scale': (pa.decimal128(5, 2), ['1.234']),
    'decimal128 bad': (pa.decimal128(5, 2), ['1.2.3']),
    'decimal128 exponent': (pa.decimal128(10, 0), ['1E+3', '12e-1']),
    'decimal128 negative scale': (pa.decimal128(5, -2), ['1200']),
    'decimal256': (pa.decimal256(5, 2), ['1']),
    'decimal32': (pa.decimal32(5, 2), ['1']),
    'date32': (pa.date32(), ['2020-02-29', ' 1999-12-31', '']),
    'date32 bad': (pa.date32(), ['2019-02-29']),
    'date64': (pa.date64(), ['2020-02-29', '1900-01-01']),
    'time32 s': (pa.time32('s'), ['12:30', '23:59:59']),
    'time32 s fraction': (pa.time32('s'), ['12:30:00.1']),
    'time32 ms': (pa.time32('ms'), ['12:30:00.123', '00:00:01.5']),
    'time64 us': (pa.time64('us'), ['12:30:00.123456']),
    'time64 ns': (pa.time64('ns'), ['12:30:00.123456789', '12:30']),
    'time64 ns too fine': (pa.time64('ns'), ['12:30:00.1234567891']),
    'timestamp s': (pa.timestamp('s'), ['2020-01-01 00:00:01', '1900-01-01']),
    'timestamp ms': (pa.timestamp('ms'), ['2020-01-01 00:00:01.5']),
    'timestamp us': (pa.timestamp('us'), ['2020-01-01T00:00:01.123456']),
    'timestamp ns': (pa.timestamp('ns'), ['2262-04-11 23:47:16.854775807']),
    'timestamp ns overflow': (pa.timestamp('ns'), ['2262-04-12']),
    'timestamp zoned': (pa.timestamp('s', 'Asia/Tokyo'), ['2020-01-01 00:00:01+09:00']),
    'timestamp zoned missing': (pa.timestamp('s', 'UTC'), ['2020-01-01 00:00:01']),
    'timestamp naive with zone': (pa.timestamp('s'), ['2020-01-01 00:00:01Z']),
    'duration': (pa.duration('ms'), ['1000', ' -5', '']),
    'duration bad': (pa.duration('s'), ['1.5']),
    'bool': (pa.bool_(), ['true', 'FALSE', '1', '0', '']),
    'bool bad': (pa.bool_(), ['yes']),
    'bool padded': (pa.bool_(), [' true']),
    'string': (pa.string(), ['a', '', 'NA', 'é']),
    'large_string': (pa.large_string(), ['a', '']),
    'binary': (pa.binary(), ['a', '\udcff']),
    'large_binary': (pa.large_binary(), ['a']),
    'fixed_size_binary': (pa.binary(2), ['ab', 'cd', '']),
    'fixed_size_binary bad': (pa.binary(2), ['abc']),
    'null': (pa.null(), ['', 'NA']),
    'null bad': (pa.null(), ['x']),
    'dictionary string': (pa.dictionary(pa.int32(), pa.string()), ['a', 'b', 'a', '']),
    'dictionary int64': (pa.dictionary(pa.int32(), pa.int64()), ['1', '2', '1', '']),
    'dictionary decimal': (pa.dictionary(pa.int32(), pa.decimal128(4, 1)), ['1.5', '1.5']),
    'dictionary binary': (pa.dictionary(pa.int32(), pa.binary()), ['\udcff', 'a']),
    'dictionary int8 index': (pa.dictionary(pa.int8(), pa.string()), ['a']),
    'dictionary int8 values': (pa.dictionary(pa.int32(), pa.int8()), ['1']),
    'dictionary date': (pa.dictionary(pa.int32(), pa.date32()), ['2020-01-01']),
    'string_view': (pa.string_view(), ['a']),
    'list': (pa.list_(pa.int8()), ['1']),
    'struct': (pa.struct([('a', pa.int8())]), ['1']),
}
for name, (typ, values) in TYPED.items():
    data = column_csv(values)
    read(f'column type {name}', data, convert={'column_types': {'x': typ}})
read('column type strings can be null', column_csv(['', 'NA', 'x']),
     convert={'column_types': {'x': pa.string()}, 'strings_can_be_null': True})
read('column type fixed_size_binary null', column_csv(['', 'NA', 'xy']),
     convert={'column_types': {'x': pa.binary(2)}})
read('column type error column index', b'a,b\n1,x\n', convert={'column_types': {'b': pa.int8()}})

# ---------------------------------------------------------- compression

PLAIN = b'a,b\n1,x\n2,y\n'
read('gzip path', gzip.compress(PLAIN, mtime=0), path='data.csv.gz')


def compressed(codec):
    sink = pa.BufferOutputStream()
    with pa.CompressedOutputStream(sink, codec) as out:
        out.write(PLAIN)
    return sink.getvalue().to_pybytes()


read('zstd path', compressed('zstd'), path='data.csv.zst')
read('lz4 path', compressed('lz4'), path='data.csv.lz4')
read('bz2 path', b'BZh9', path='data.csv.bz2')
read('gzip path corrupt', b'\x1f\x8b\x08\x00garbage', path='data.csv.gz')
read('plain path', PLAIN, path='data.csv')
read('gzip bytes not decompressed', gzip.compress(PLAIN, mtime=0))
read('gzip open', gzip.compress(PLAIN, mtime=0), 'open', path='data.csv.gz')

# --------------------------------------------------------------- writing

D = decimal.Decimal
WRITE = {
    'int8': pa.array([1, None, -128], pa.int8()),
    'uint64': pa.array([0, 2**64 - 1, None], pa.uint64()),
    'int64': pa.array([-2**63, 2**63 - 1]),
    'float64': pa.array([1.5, None, math.nan, math.inf, -math.inf, 1e20, 1e21, 1e-7, 1e-5, 0.1,
                         -0.0, 123456789.0, 1.7976931348623157e308, 5e-324]),
    'float32': pa.array([1.5, 0.1, 3.4e38, None], pa.float32()),
    'float16': pa.array([1.5, None], pa.float16()),
    'bool': pa.array([True, False, None]),
    'string': pa.array(['a"b', 'c,d', None, '', 'e\nf', 'g\rh', 'plain', 'é']),
    'large_string': pa.array(['a"b', None], pa.large_string()),
    'binary': pa.array([b'ab', b'c"d', None]),
    'binary invalid utf8': pa.array([b'\xff']),
    'large_binary': pa.array([b'ab'], pa.large_binary()),
    'fixed_size_binary': pa.array([b'ab', None, b'"x'], pa.binary(2)),
    'date32': pa.array([datetime.date(2020, 1, 1), None, datetime.date(1, 1, 1)]),
    'date64': pa.array([datetime.date(2020, 1, 1)], pa.date64()),
    'time32 s': pa.array([datetime.time(1, 2, 3)], pa.time32('s')),
    'time32 ms': pa.array([datetime.time(1, 2, 3, 4000)], pa.time32('ms')),
    'time64 us': pa.array([datetime.time(1, 2, 3, 4)], pa.time64('us')),
    'time64 ns': pa.array([datetime.time(1, 2, 3, 4)], pa.time64('ns')),
    'timestamp s': pa.array([datetime.datetime(2020, 1, 1, 1, 2, 3), None], pa.timestamp('s')),
    'timestamp ms': pa.array([datetime.datetime(2020, 1, 1, 1, 2, 3, 4000)], pa.timestamp('ms')),
    'timestamp us': pa.array([datetime.datetime(1960, 1, 1, 1, 2, 3, 4)], pa.timestamp('us')),
    'timestamp ns': pa.array([1, -1], pa.timestamp('ns')),
    'timestamp utc': pa.array([datetime.datetime(2020, 1, 1, 1, 2, 3)], pa.timestamp('s', 'UTC')),
    'timestamp paris': pa.array([datetime.datetime(2020, 7, 1, 1, 2, 3)],
                                pa.timestamp('ms', 'Europe/Paris')),
    'timestamp offset': pa.array([datetime.datetime(2020, 1, 1)], pa.timestamp('us', '+05:30')),
    'duration s': pa.array([1, -2, None], pa.duration('s')),
    'duration ns': pa.array([10**12], pa.duration('ns')),
    'decimal128': pa.array([D('1.20'), D('-0.05'), None], pa.decimal128(5, 2)),
    'decimal128 negative scale': pa.array([D('1.2E+3')], pa.decimal128(5, -2)),
    'decimal32': pa.array([D('1.20')], pa.decimal32(5, 2)),
    'decimal64': pa.array([D('1.20')], pa.decimal64(15, 2)),
    'decimal256': pa.array([D('1.20')], pa.decimal256(50, 2)),
    'null': pa.array([None, None]),
    'dictionary': pa.array(['a', 'b', None, 'a']).dictionary_encode(),
    'dictionary int': pa.array([1, 2, 1]).dictionary_encode(),
    'list': pa.array([[1]]),
    'struct': pa.array([{'a': 1}]),
    'month_day_nano': pa.array([pa.MonthDayNano((1, 2, 3))], pa.month_day_nano_interval()),
    'string_view': pa.array(['a'], pa.string_view()),
}
for name, arr in WRITE.items():
    table = pa.table({'x': arr, 'y': pa.array(range(len(arr)))})
    write(f'write {name}', table)
    write(f'write {name} all_valid', table, quoting_style='all_valid')
    write(f'write {name} none', table, quoting_style='none')

T = pa.table({'a': [1, None, 3], 'b"c': ['x', 'y,z', None], 'd': [1.5, 2.5, None]})
write('write default', T)
write('write no header', T, include_header=False)
write('write delimiter', T, delimiter=';')
write('write delimiter tab', T, delimiter='\t')
write('write null_string', T, null_string='NA')
write('write null_string quote', T, null_string='"')
write('write eol', T, eol='\r\n')
write('write eol multi', T, eol='--\n')
write('write delimiter in eol', T, delimiter='-', eol='--\n')
write('write delimiter quote', T, delimiter='"')
write('write delimiter newline', T, delimiter='\n')
write('write batch_size 1', T, batch_size=1)
write('write batch_size 0', T, batch_size=0)
write('write header none structural', T, quoting_header='none')
write('write header none', pa.table({'a': [1]}), quoting_header='none')
write('write header all_valid', T, quoting_header='all_valid')
write('write quoting none structural', T, quoting_style='none')
write('write quoting none ok', pa.table({'a': ['x', None]}), quoting_style='none')
write('write bad quoting', T, quoting_style='x')
write('write empty', T.slice(0, 0))
write('write no columns', pa.table({}))
write('write chunked', pa.concat_tables([T, T]))
write('write sliced', T.slice(1, 2))
write('write batches', T, batches=[T.to_batches()[0].slice(0, 2), T.to_batches()[0].slice(2)])


if __name__ == '__main__':
    OUT.write_text('{"pyarrow": "%s",\n"cases": [\n%s\n]}\n' % (
        pa.__version__, ',\n'.join(json.dumps(c, ensure_ascii=False) for c in CASES)))
    print(len(CASES), 'cases', OUT.stat().st_size, 'bytes')
