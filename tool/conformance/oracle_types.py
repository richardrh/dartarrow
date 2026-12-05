#!/usr/bin/env python3
"""PyArrow 26 oracle for the `types` slice: printing, type introspection,
`pyarrow.types` predicates and extension types.

Every input object travels as an Arrow IPC stream written by PyArrow, so the
Dart side rebuilds exactly the same physical data; expected values are
computed by PyArrow only. Running the script twice yields identical bytes.

Usage: oracle_types.py [--output test/conformance/fixtures/types_pyarrow.json]
"""
import argparse
import base64
import datetime
import decimal
import json
from pathlib import Path

import pyarrow as pa
import pyarrow.types as pt


class MyExt(pa.ExtensionType):
    """Parameterized test extension; the Dart test defines the same type."""

    def __init__(self, param=0, storage=pa.int64()):
        self.param = param
        super().__init__(storage, 'my.ext')

    def __arrow_ext_serialize__(self):
        return str(self.param).encode()

    @classmethod
    def __arrow_ext_deserialize__(cls, storage_type, serialized):
        return MyExt(int(serialized), storage_type)


def error_name(e):
    if isinstance(e, IndexError):
        return 'RangeError'
    if isinstance(e, KeyError):
        return 'ArgumentError'
    if isinstance(e, pa.ArrowNotImplementedError):
        return 'ArrowNotImplementedError'
    if isinstance(e, TypeError):
        return 'ArrowTypeError'
    if isinstance(e, ValueError):
        return 'ArrowInvalid'
    raise e


def outcome(fn):
    try:
        return {'ok': fn()}
    except Exception as e:  # noqa: BLE001 - mapped to Dart classes
        return {'error': error_name(e)}


def ipc(schema, batches=()):
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, schema) as writer:
        for batch in batches:
            writer.write_batch(batch)
    return base64.b64encode(sink.getvalue().to_pybytes()).decode()


def read(encoded):
    return pa.ipc.open_stream(base64.b64decode(encoded)).read_all()


inputs = {}
cases = []


def add_input(name, schema, batches=()):
    inputs[name] = ipc(schema, batches)
    return name


def case(id_, input_, fn):
    cases.append({'id': id_, 'input': input_, 'expected': outcome(fn)})


# ------------------------------------------------------------------ types --

TYPES = {
    'null': pa.null(),
    'bool': pa.bool_(),
    'int8': pa.int8(),
    'int16': pa.int16(),
    'int32': pa.int32(),
    'int64': pa.int64(),
    'uint8': pa.uint8(),
    'uint16': pa.uint16(),
    'uint32': pa.uint32(),
    'uint64': pa.uint64(),
    'float16': pa.float16(),
    'float32': pa.float32(),
    'float64': pa.float64(),
    'string': pa.string(),
    'large_string': pa.large_string(),
    'string_view': pa.string_view(),
    'binary': pa.binary(),
    'large_binary': pa.large_binary(),
    'binary_view': pa.binary_view(),
    'fsb4': pa.binary(4),
    'fsb0': pa.binary(0),
    'decimal32': pa.decimal32(5, 2),
    'decimal64': pa.decimal64(10, 2),
    'decimal128': pa.decimal128(10, 2),
    'decimal128_negscale': pa.decimal128(38, -2),
    'decimal256': pa.decimal256(40, 10),
    'date32': pa.date32(),
    'date64': pa.date64(),
    'time32s': pa.time32('s'),
    'time32ms': pa.time32('ms'),
    'time64us': pa.time64('us'),
    'time64ns': pa.time64('ns'),
    'ts_s': pa.timestamp('s'),
    'ts_ms_utc': pa.timestamp('ms', tz='UTC'),
    'ts_us_offset': pa.timestamp('us', tz='+05:30'),
    'ts_ns_ny': pa.timestamp('ns', tz='America/New_York'),
    'dur_s': pa.duration('s'),
    'dur_ms': pa.duration('ms'),
    'dur_us': pa.duration('us'),
    'dur_ns': pa.duration('ns'),
    'mdn': pa.month_day_nano_interval(),
    'list': pa.list_(pa.int64()),
    'list_named': pa.list_(pa.field('x', pa.int64(), nullable=False)),
    'list_meta': pa.list_(pa.field('it', pa.int8(), metadata={'k': 'v'})),
    'large_list': pa.large_list(pa.int8()),
    'list_view': pa.list_view(pa.int8()),
    'large_list_view': pa.large_list_view(pa.string()),
    'fsl3': pa.list_(pa.int64(), 3),
    'fsl0': pa.list_(pa.int8(), 0),
    'struct': pa.struct([('a', pa.int8()), pa.field('b', pa.string(), False)]),
    'struct_empty': pa.struct([]),
    'struct_dup': pa.struct([('a', pa.int8()), ('a', pa.int16()), ('b', pa.int8())]),
    'struct_nested': pa.struct([('s', pa.struct([('x', pa.list_(pa.int8()))]))]),
    'map': pa.map_(pa.string(), pa.int8()),
    'map_sorted': pa.map_(pa.int32(), pa.list_(pa.int8()), True),
    'map_named': pa.map_(pa.field('k', pa.string(), False), pa.field('v', pa.int8(), False)),
    'dict': pa.dictionary(pa.int8(), pa.string()),
    'dict_ordered': pa.dictionary(pa.uint32(), pa.int64(), True),
    'sparse_union': pa.sparse_union([pa.field('a', pa.int8()), pa.field('b', pa.string())]),
    'dense_union': pa.dense_union([pa.field('a', pa.int8()), pa.field('b', pa.string(), False)], type_codes=[5, 9]),
    'ree16': pa.run_end_encoded(pa.int16(), pa.string()),
    'ree64': pa.run_end_encoded(pa.int64(), pa.list_(pa.int8())),
    'uuid': pa.uuid(),
    'json': pa.json_(),
    'json_large': pa.json_(pa.large_string()),
    'bool8': pa.bool8(),
    'opaque': pa.opaque(pa.int8(), 'geometry', 'postgis'),
    'my_ext': MyExt(7),
    'my_ext_struct': MyExt(1, pa.struct([('a', pa.int8())])),
}

ACCESSORS = ['value_type', 'value_field', 'list_size', 'names', 'key_type',
             'key_field', 'item_type', 'item_field', 'keys_sorted', 'index_type',
             'ordered', 'mode', 'type_codes', 'run_end_type', 'unit', 'tz',
             'precision', 'scale', 'extension_name', 'storage_type',
             'type_name', 'vendor_name']

PREDICATES = sorted(n for n in dir(pt) if n.startswith('is_')
                    and not n.endswith('_value'))


def plain(value):
    if isinstance(value, (pa.DataType, pa.Field)):
        return str(value)
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


for name, t in TYPES.items():
    ref = add_input('type.' + name, pa.schema([pa.field('v', t)]))
    inp = {'op': 'type', 'data': ref}
    case(f'type.{name}.str', inp, lambda t=t: str(t))
    for attr in ['bit_width', 'byte_width', 'num_fields', 'num_buffers',
                 'has_variadic_buffers']:
        case(f'type.{name}.{attr}', {**inp, 'attr': attr},
             lambda t=t, a=attr: getattr(t, a))
    for i in [0, 1, -1, 5]:
        case(f'type.{name}.field({i})', {**inp, 'attr': 'field', 'index': i},
             lambda t=t, i=i: str(t.field(i)))
    case(f'type.{name}.accessors', {**inp, 'attr': 'accessors'},
         lambda t=t: {a: plain(getattr(t, a)) for a in ACCESSORS
                      if hasattr(t, a)})
    case(f'type.{name}.predicates', {**inp, 'attr': 'predicates'},
         lambda t=t: {p: getattr(pt, p)(t) for p in PREDICATES})
    case(f'type.{name}.field_str', {**inp, 'attr': 'field_str'},
         lambda t=t: str(pa.field('v', t)))

st = TYPES['struct_dup']
ref = 'type.struct_dup'
for key in ['b', 'a', 'z']:
    case(f'type.struct_dup.field_by_name({key})',
         {'op': 'type', 'data': ref, 'attr': 'field_by_name', 'name': key},
         lambda key=key: str(st.field(key)))
for key in ['a', 'b', 'z']:
    case(f'type.struct_dup.indices({key})',
         {'op': 'type', 'data': ref, 'attr': 'indices', 'name': key},
         lambda key=key: [st.get_field_index(key), st.get_all_field_indices(key)])

VALUES = {'true': True, 'int': 1, 'float': 1.5, 'null': None, 'string': 'x'}
for vname, v in VALUES.items():
    case(f'value_predicates.{vname}', {'op': 'value_predicates', 'value': vname},
         lambda v=v: {p: getattr(pt, p)(v) for p in
                      ['is_boolean_value', 'is_integer_value', 'is_float_value']})

# ----------------------------------------------------------- fields/schema --

FIELDS = {
    'plain': pa.field('a', pa.int8()),
    'not_null_meta': pa.field('a', pa.int8(), False, metadata={'k': 'v'}),
    'struct_not_null': pa.field('s', pa.struct([pa.field('a', pa.int8(), False),
                                                ('b', pa.struct([('c', pa.int8())]))]),
                                False, metadata={'k': 'v'}),
    'struct_nullable': pa.field('s', pa.struct([pa.field('a', pa.int8(), False,
                                                         metadata={'m': '1'})])),
    'empty_name': pa.field('', pa.list_(pa.int8())),
}
for name, f in FIELDS.items():
    ref = add_input('field.' + name, pa.schema([f]))
    case(f'field.{name}.str', {'op': 'field', 'data': ref}, lambda f=f: str(f))
    case(f'field.{name}.flatten', {'op': 'field', 'data': ref, 'attr': 'flatten'},
         lambda f=f: [str(x) for x in f.flatten()])

SCHEMAS = {
    'empty': pa.schema([]),
    'empty_meta': pa.schema([], metadata={'k': 'v'}),
    'basic': pa.schema([('a', pa.int64()), pa.field('b', pa.string(), False)]),
    'metadata': pa.schema(
        [pa.field('a', pa.int8(), False, metadata={'fk': 'fv'}),
         ('b', pa.list_(pa.field('it', pa.int8(), metadata={'x': 'y'})))],
        metadata={'k': 'v' * 200, 'k2': 'v2', 'long' * 30: 'x', 'mid': 'm' * 66}),
    'nested': pa.schema([
        ('s', pa.struct([pa.field('x', pa.int8(), metadata={'q': 'r' * 120}),
                         ('y', pa.struct([('z', pa.list_(pa.int8()))]))])),
        ('m', pa.map_(pa.string(), pa.int8())),
        ('u', pa.dense_union([pa.field('a', pa.int8())], type_codes=[3])),
        ('r', pa.run_end_encoded(pa.int32(), pa.string())),
        ('d', pa.dictionary(pa.int8(), pa.string())),
        ('fsl', pa.list_(pa.int8(), 2)),
        ('e', MyExt(1, pa.struct([('a', pa.int8())]))),
    ]),
    'bytes_meta': pa.schema([('a', pa.int8())],
                            metadata={b'\xff': b'\x00\x01', b'a\nb': b'c\nd'}),
    'unicode': pa.schema([pa.field('ünï', pa.int8(), metadata={'é': 'ü' * 80})],
                         metadata={'é' * 3: 'ß' * 100}),
}
SCHEMA_OPTIONS = [
    {},
    {'truncate_metadata': False},
    {'show_field_metadata': False},
    {'show_schema_metadata': False},
    {'truncate_metadata': False, 'element_size_limit': 20},
    {'element_size_limit': 10},
]
for name, s in SCHEMAS.items():
    ref = add_input('schema.' + name, s)
    case(f'schema.{name}.str', {'op': 'schema', 'data': ref}, lambda s=s: str(s))
    for i, kw in enumerate(SCHEMA_OPTIONS):
        case(f'schema.{name}.to_string[{i}]',
             {'op': 'schema', 'data': ref, 'kwargs': kw},
             lambda s=s, kw=kw: s.to_string(**kw))

# ----------------------------------------------------------------- arrays --

D = decimal.Decimal
ARRAYS = {
    'int64': pa.array([1, None, 3]),
    'int8_empty': pa.array([], pa.int8()),
    'int64_25': pa.array(range(25)),
    'int64_21': pa.array(range(21)),
    'int64_22': pa.array(range(22)),
    'int8_all_null': pa.array([None, None, None], pa.int8()),
    'uint64_max': pa.array([0, 2**64 - 1], pa.uint64()),
    'null': pa.array([None, None]),
    'null_empty': pa.array([], pa.null()),
    'bool': pa.array([True, None, False]),
    'float64': pa.array([float('nan'), -0.0, 0.0, float('inf'), -float('inf'),
                         1.5, 1e20, 1e-7, 0.1, 123456789.0, 1e15, 1e16, 1e-5,
                         0.000001, 1.25e-7, 1e10, 9999999999.0, 5e-324,
                         1.7976931348623157e308, 2.0**53 + 2, -1234.5678]),
    'float32': pa.array([0.1, 1 / 3, 1e20, 16777217.0, 3.4028234663852886e38,
                         1e-45, 123456.789, -0.0, float('nan'), 1e-7, 1e9],
                        pa.float32()),
    'float16': pa.array([0.1, 1 / 3, 65504, 5.96e-8, -0.0, float('inf'), 2049],
                        pa.float16()),
    'decimal128': pa.array([D('1.23'), None, D('-123456789012345678901234567890.12'),
                            D('0.00'), D('-0.05')], pa.decimal128(38, 2)),
    'decimal_negscale': pa.array([D('1E+5'), D('-12.5E+3'), D('0E+2')],
                                 pa.decimal128(10, -2)),
    'decimal_small': pa.array([D('0.0000001'), D('-0.00001'), D('0E-10')],
                              pa.decimal128(10, 10)),
    'decimal256': pa.array([D('1' * 70 + '.123456')], pa.decimal256(76, 6)),
    'decimal32': pa.array([D('123.45'), D('-0.01')], pa.decimal32(5, 2)),
    'decimal64': pa.array([D('12345678.90')], pa.decimal64(10, 2)),
    'string': pa.array(['a', None, 'b"\n', '', 'é\t\x00', "it's"]),
    'string_150': pa.array(['x' * 150, 'y', 'é' * 60, 'x' * 99, 'x' * 98]),
    'large_string': pa.array(['abc', None], pa.large_string()),
    'string_view': pa.array(['short', 'a much longer string value', None],
                            pa.string_view()),
    'binary': pa.array([b'ab\x00\xff', None, b'', b"'\"\\"]),
    'binary_long': pa.array([b'x' * 60, b'\x00' * 49, b'\x01' * 50]),
    'large_binary': pa.array([b'\x01\x02'], pa.large_binary()),
    'binary_view': pa.array([b'abc', b'0123456789abcdef', None], pa.binary_view()),
    'fsb': pa.array([b'ab\x00\xff', None], pa.binary(4)),
    'date32': pa.array([1, 0, -1, None, 18262, -719162, 2932896], pa.date32()),
    'date64': pa.array([86400000, -1, 0], pa.date64()),
    'time32s': pa.array([1, 3600, 86399, None], pa.time32('s')),
    'time32ms': pa.array([1, 3600001], pa.time32('ms')),
    'time64us': pa.array([0, 1000001, 86399999999], pa.time64('us')),
    'time64ns': pa.array([1, 3600, 1000, 1001], pa.time64('ns')),
    'ts_s': pa.array([1, 0, -1, None, 1577836800, -2208988800], pa.timestamp('s')),
    'ts_ms': pa.array([1, 0, -1, 1577836800123], pa.timestamp('ms')),
    'ts_us': pa.array([1, -1, 61000001], pa.timestamp('us')),
    'ts_ns': pa.array([1, 0, -1, 9223372036854775807], pa.timestamp('ns')),
    'ts_s_utc': pa.array([1, 0, None, 1577836800], pa.timestamp('s', tz='UTC')),
    'ts_ms_offset': pa.array([1000, -1], pa.timestamp('ms', tz='+05:30')),
    'ts_us_neg_offset': pa.array([1000000], pa.timestamp('us', tz='-01:00')),
    'ts_ns_utc': pa.array([1000, 1], pa.timestamp('ns', tz='UTC')),
    'ts_s_ny': pa.array([1, 1577836800], pa.timestamp('s', tz='America/New_York')),
    'ts_s_plus0': pa.array([1000], pa.timestamp('s', tz='+00:00')),
    'dur_s': pa.array([1, -3600, 0, None, 86400 * 3 + 5], pa.duration('s')),
    'dur_ms': pa.array([1, -1, 1500], pa.duration('ms')),
    'dur_us': pa.array([-1, 1500000, 86400000000], pa.duration('us')),
    'dur_ns': pa.array([1000, 2000000], pa.duration('ns')),
    'mdn': pa.array([pa.MonthDayNano([1, 2, 3]), None, pa.MonthDayNano([-1, 0, -5])],
                    pa.month_day_nano_interval()),
    'list': pa.array([[1, 2], None, [], [None]]),
    'list_list': pa.array([[[1], []], [[2, 3]], None]),
    'list_30': pa.array([[1] * 30]),
    'list_7': pa.array([[i] for i in range(7)]),
    'large_list': pa.array([[1, 2], None], pa.large_list(pa.int8())),
    'list_view': pa.ListViewArray.from_arrays([0, 1, 0], [2, 2, 0],
                                              pa.array([1, 2, 3], pa.int8())),
    'large_list_view': pa.array([['a'], None, ['b', 'c']],
                                pa.large_list_view(pa.string())),
    'fsl': pa.array([[1, 2], None, [3, None]], pa.list_(pa.int64(), 2)),
    'struct': pa.array([{'a': 1, 'b': 'x'}, None, {'a': None, 'b': 'y'}],
                       pa.struct([('a', pa.int64()), ('b', pa.string())])),
    'struct_nested': pa.array([{'a': {'b': 1}}, {'a': None}]),
    'struct_null_child': pa.array([{'a': 1, 'b': None}, None],
                                  pa.struct([('a', pa.int8()), ('b', pa.null())])),
    'struct_list': pa.array([{'a': [1, 2, 3, 4, 5, 6]}]),
    'struct_empty': pa.array([{}, {}], pa.struct([])),
    'list_struct': pa.array([[{'a': 1}], [], None]),
    'map': pa.array([[('k', 1)], None, [], [('a', None), ('b', 2)]],
                    pa.map_(pa.string(), pa.int8())),
    'map_list': pa.array([[('a', [1])]], pa.map_(pa.string(), pa.list_(pa.int8()))),
    'map_7': pa.array([[('a', 1)]] * 7, pa.map_(pa.string(), pa.int8())),
    'dict': pa.array(['a', 'b', None, 'a']).dictionary_encode(),
    'dict_int': pa.DictionaryArray.from_arrays(pa.array([0, 1, None, 1], pa.int16()),
                                               pa.array([7, None], pa.int64())),
    'sparse_union': pa.UnionArray.from_sparse(
        pa.array([0, 1, 0], pa.int8()),
        [pa.array([1, None, 3]), pa.array(['a', 'b', None])]),
    'dense_union': pa.UnionArray.from_dense(
        pa.array([5, 9, 5], pa.int8()), pa.array([0, 0, 1], pa.int32()),
        [pa.array([1, 2]), pa.array(['a'])], ['x', 'y'], [5, 9]),
    'ree': pa.RunEndEncodedArray.from_arrays([2, 5], ['a', None]),
    'uuid': pa.array([b'0123456789abcdef', None], pa.uuid()),
    'json': pa.array(['{"a":1}', None], pa.json_()),
    'bool8': pa.array([1, 0, None, -3], pa.bool8()),
    'opaque': pa.array([1, None], pa.opaque(pa.int8(), 't', 'v')),
    'my_ext': pa.ExtensionArray.from_storage(MyExt(3), pa.array([1, None, 3])),
    'my_ext_struct': pa.ExtensionArray.from_storage(
        MyExt(1, pa.struct([('a', pa.int8())])), pa.array([{'a': 1}, None],
                                                         pa.struct([('a', pa.int8())]))),
}
SLICES = {
    'int64_25': [3, 15], 'struct': [1, 2], 'list': [1, 3], 'dict': [1, 2],
    'sparse_union': [1, 2], 'dense_union': [1, 2], 'map': [1, 3],
    'string': [2, 3], 'ree': [3, 2], 'fsl': [1, 2], 'my_ext': [1, 2],
    'list_view': [1, 2], 'struct_nested': [1, 1], 'bool': [1, 2],
    'float64': [5, 0], 'dict_int': [2, 2],
}
ARRAY_OPTIONS = [
    {'window': 1},
    {'skip_new_lines': True},
    {'indent': 0, 'skip_new_lines': True},
    {'indent': 4, 'top_level_indent': 3},
    {'window': 0, 'skip_new_lines': True},
    {'element_size_limit': 5},
    {'container_window': 0, 'skip_new_lines': True},
    {'window': 2, 'top_level_indent': 1},
]


def array_input(name, a):
    return add_input('array.' + name, pa.schema([pa.field('v', a.type)]),
                     [pa.record_batch([a], names=['v'])])


def scalar_text(s):
    return str(s)


for name, a in ARRAYS.items():
    ref = array_input(name, a)
    variants = [(name, None, a)]
    if name in SLICES:
        o, n = SLICES[name]
        variants.append((f'{name}.slice({o},{n})', [o, n], a.slice(o, n)))
    for vid, sl, arr in variants:
        inp = {'op': 'array', 'data': ref, **({'slice': sl} if sl else {})}
        case(f'array.{vid}.str', inp, lambda arr=arr: str(arr))
        for i, kw in enumerate(ARRAY_OPTIONS):
            case(f'array.{vid}.to_string[{i}]', {**inp, 'kwargs': kw},
                 lambda arr=arr, kw=kw: arr.to_string(**kw))
        n = len(arr)
        for i in sorted({*range(min(n, 8)), *([n - 1] if n else [])}):
            case(f'scalar.{vid}[{i}]', {**inp, 'index': i},
                 lambda arr=arr, i=i: scalar_text(arr[i]))

# Nanosecond values that `as_py()` cannot represent raise in PyArrow 26;
# they are a documented difference and skipped here.

# --------------------------------------------------------- chunked arrays --

CHUNKED = {
    'two': [pa.array([1, 2]), pa.array([3])],
    'none': [],
    'one_empty': [pa.array([], pa.int8())],
    'twelve': [pa.array(range(3))] * 12,
    'five': [pa.array([1])] * 5,
    'struct': [pa.array([{'a': 1}]), pa.array([{'a': 2}])],
    'dict': [pa.array(['a']).dictionary_encode()],
    'long': [pa.array(range(30)), pa.array([[1, 2]] * 0, pa.int64())],
    'lists': [pa.array([[i] for i in range(7)])],
    'strings': [pa.array(['x' * 120, None])],
    'ext': [pa.array([1, 0], pa.bool8())],
}
CHUNKED_OPTIONS = [
    {'skip_new_lines': True},
    {'window': 1},
    {'container_window': 1},
    {'indent': 3},
    {'indent': 3, 'skip_new_lines': True},
    {'container_window': 1, 'window': 1, 'skip_new_lines': True},
    {'element_size_limit': 8},
]
CHUNK_TYPES = {'none': pa.int16(), 'long': pa.int64()}
for name, chunks in CHUNKED.items():
    t = CHUNK_TYPES.get(name, chunks[0].type if chunks else pa.int64())
    c = pa.chunked_array(chunks, t)
    ref = add_input('chunked.' + name, pa.schema([pa.field('v', t)]),
                    [pa.record_batch([x], names=['v']) for x in chunks])
    inp = {'op': 'chunked', 'data': ref}
    case(f'chunked.{name}.str', inp, lambda c=c: str(c))
    for i, kw in enumerate(CHUNKED_OPTIONS):
        case(f'chunked.{name}.to_string[{i}]', {**inp, 'kwargs': kw},
             lambda c=c, kw=kw: c.to_string(**kw))

# ---------------------------------------------------------------- tabular --

TABLES = {
    'basic': pa.table({'a': [1, 2, None], 'b': ['x', 'y', 'z']}),
    'long': pa.table({'a': list(range(30))}),
    'empty': pa.table({}),
    'nested': pa.table({'l': [[1, 2]], 's': [{'x': 1}],
                        'd': pa.array(['a']).dictionary_encode()}),
    'metadata': pa.Table.from_arrays(
        [pa.array([1])],
        schema=pa.schema([pa.field('a', pa.int64(), metadata={'fk': 'fv'})],
                         metadata={'k': 'v'})),
    'eleven': pa.table({f'c{i}': [i] for i in range(11)}),
}
TABLE_OPTIONS = [
    {},
    {'preview_cols': 1},
    {'show_metadata': True},
    {'show_metadata': True, 'preview_cols': 20},
]
for name, t in TABLES.items():
    batches = t.to_batches()
    ref = add_input('table.' + name, t.schema, batches)
    multi = add_input('table.' + name + '.chunked', t.schema,
                      [b for batch in batches for b in
                       ([batch.slice(0, 1), batch.slice(1)] if batch.num_rows > 1
                        else [batch])])
    tm = read(inputs[multi])
    batch = t.combine_chunks().to_batches()[0] if t.num_rows else \
        pa.RecordBatch.from_pylist([], schema=t.schema)
    single = add_input('batch.' + name, batch.schema, [batch])
    for kind, obj, data in [('table', t, ref), ('table_chunked', tm, multi),
                            ('batch', batch, single)]:
        inp = {'op': kind, 'data': data}
        case(f'{kind}.{name}.str', inp, lambda obj=obj: str(obj))
        for i, kw in enumerate(TABLE_OPTIONS):
            case(f'{kind}.{name}.to_string[{i}]', {**inp, 'kwargs': kw},
                 lambda obj=obj, kw=kw: obj.to_string(**kw))

# --------------------------------------------------------------- extension --


def registry_steps(steps):
    results = []
    for action, name in steps:
        try:
            if action == 'register':
                pa.register_extension_type(
                    {'my.ext': MyExt(0), 'arrow.uuid': pa.uuid()}[name])
            else:
                pa.unregister_extension_type(name)
            results.append('ok')
        except Exception as e:  # noqa: BLE001
            results.append(error_name(e))
    return results


case('extension.registry', {'op': 'registry', 'steps': [
    ['register', 'my.ext'], ['register', 'my.ext'], ['unregister', 'nope'],
    ['register', 'arrow.uuid'], ['unregister', 'arrow.uuid'],
    ['register', 'arrow.uuid'], ['unregister', 'my.ext'],
    ['unregister', 'my.ext']]},
    lambda: registry_steps([
        ['register', 'my.ext'], ['register', 'my.ext'], ['unregister', 'nope'],
        ['register', 'arrow.uuid'], ['unregister', 'arrow.uuid'],
        ['register', 'arrow.uuid'], ['unregister', 'my.ext'],
        ['unregister', 'my.ext']]))


def field_summary(f):
    return {'field': str(f),
            # Absent and empty metadata are equivalent in both libraries.
            'metadata': sorted([k.decode(), v.decode()]
                               for k, v in (f.metadata or {}).items())}


EXT_IPC = {
    'my_ext': pa.ExtensionArray.from_storage(MyExt(3), pa.array([1, None])),
    'uuid': ARRAYS['uuid'],
    'json': ARRAYS['json'],
    'bool8': ARRAYS['bool8'],
    'opaque': ARRAYS['opaque'],
}
for name, a in EXT_IPC.items():
    ref = array_input('ipc.' + name, a)
    registered = name != 'my_ext'
    case(f'extension.ipc.{name}.unregistered',
         {'op': 'ipc_field', 'data': ref, 'register': False},
         lambda ref=ref: field_summary(read(inputs[ref]).schema.field(0)))
    pa.register_extension_type(MyExt(0))
    case(f'extension.ipc.{name}.registered',
         {'op': 'ipc_field', 'data': ref, 'register': True},
         lambda ref=ref: field_summary(read(inputs[ref]).schema.field(0)))
    pa.unregister_extension_type('my.ext')
    del registered

# Canonical names are registered in PyArrow, so unregistered reads only
# apply to user types; record the canonical-read results explicitly.


def crafted(name, meta, arr):
    f = pa.field('v', arr.type, metadata={'ARROW:extension:name': name,
                                          'ARROW:extension:metadata': meta})
    return add_input(f'crafted.{name}.{meta}.{arr.type}', pa.schema([f]),
                     [pa.record_batch([arr], schema=pa.schema([f]))])


CRAFTED = [
    ('arrow.uuid', '', pa.array([1], pa.int8())),
    ('arrow.uuid', 'x', pa.array([b'a' * 16], pa.binary(16))),
    ('arrow.json', '', pa.array([1], pa.int8())),
    ('arrow.json', 'x', pa.array(['1'])),
    ('arrow.bool8', '', pa.array([1], pa.int16())),
    ('arrow.bool8', 'x', pa.array([1], pa.int8())),
    ('arrow.opaque', '{"type_name":"a","vendor_name":"b","x":1}', pa.array([1], pa.int8())),
    ('arrow.opaque', '{"vendor_name":"b","type_name":"a"}', pa.array([1], pa.int8())),
    ('arrow.opaque', '{"type_name":"a"}', pa.array([1], pa.int8())),
    ('arrow.opaque', '{"type_name":1,"vendor_name":"b"}', pa.array([1], pa.int8())),
    ('other.unknown', '\x00meta', pa.array([1], pa.int8())),
]
for i, (name, meta, arr) in enumerate(CRAFTED):
    ref = crafted(name, meta, arr)
    case(f'extension.crafted[{i}]', {'op': 'ipc_field', 'data': ref,
                                     'register': False},
         lambda ref=ref: field_summary(read(inputs[ref]).schema.field(0)))

st = MyExt(1)
case('extension.from_storage.ok',
     {'op': 'from_storage', 'storage': 'array.int64', 'param': 1},
     lambda: str(pa.ExtensionArray.from_storage(st, ARRAYS['int64']).type))
case('extension.from_storage.bad',
     {'op': 'from_storage', 'storage': 'array.float32', 'param': 1},
     lambda: str(pa.ExtensionArray.from_storage(st, ARRAYS['float32'])))
case('extension.storage',
     {'op': 'storage', 'data': 'array.my_ext'},
     lambda: [str(ARRAYS['my_ext'].storage.type), str(ARRAYS['my_ext'].storage)])


def ext_value(a, i):
    s = a[i]
    v = s.as_py()
    return {'value': None if s.value is None else str(s.value),
            'value_type': None if s.value is None else str(s.value.type),
            'as_py': str(v) if v is not None else None,
            'valid': s.is_valid}


for name in ['my_ext', 'uuid', 'json', 'bool8', 'opaque', 'my_ext_struct']:
    a = ARRAYS[name]
    for i in range(len(a)):
        case(f'extension.scalar.{name}[{i}]',
             {'op': 'ext_scalar', 'data': 'array.' + name, 'index': i},
             lambda a=a, i=i: ext_value(a, i))

CONSTRUCT = {
    'json_int8': lambda: str(pa.json_(pa.int8())),
    'json_view': lambda: str(pa.json_(pa.string_view())),
    'opaque_empty': lambda: str(pa.opaque(pa.int8(), '', '')),
    'eq_uuid': lambda: pa.uuid() == pa.uuid(),
    'eq_json_storage': lambda: pa.json_() == pa.json_(pa.large_string()),
    'eq_bool8': lambda: pa.bool8() == pa.bool8(),
    'eq_opaque_names': lambda: pa.opaque(pa.int8(), 'a', 'b') == pa.opaque(pa.int8(), 'a', 'c'),
    'eq_opaque_storage': lambda: pa.opaque(pa.int8(), 'a', 'b') == pa.opaque(pa.int16(), 'a', 'b'),
    'eq_my_params': lambda: MyExt(3) == MyExt(4),
    'eq_my_storage': lambda: MyExt(3) == MyExt(3, pa.int32()),
    'eq_my_storage_type': lambda: MyExt(3) == pa.int64(),
    'opaque_names': lambda: [pa.opaque(pa.int8(), 't', 'v').type_name,
                             pa.opaque(pa.int8(), 't', 'v').vendor_name],
}
for name, fn in CONSTRUCT.items():
    case(f'extension.construct.{name}', {'op': 'construct', 'name': name}, fn)

doc = {
    'version': 1,
    'producer': {'name': 'pyarrow', 'version': pa.__version__},
    'inputs': inputs,
    'cases': cases,
}

parser = argparse.ArgumentParser()
parser.add_argument('--output', default=str(
    Path(__file__).resolve().parents[2] /
    'test/conformance/fixtures/types_pyarrow.json'))
args = parser.parse_args()
Path(args.output).write_text(json.dumps(doc, indent=1, ensure_ascii=True) + '\n')
print(f'{len(cases)} cases -> {args.output}')
