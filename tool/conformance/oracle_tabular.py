"""PyArrow 26 oracle for the tabular slice.

Writes test/conformance/fixtures/tabular_pyarrow.json: a list of
{id, expected} where expected is {"ok": <normalized>} or {"error": <Dart
class name>}. test/tabular_oracle_test.dart builds the same inputs in Dart and
compares. Output is deterministic; no Dart code participates.
"""

import argparse
import json
from pathlib import Path

import pyarrow as pa

ROOT = Path(__file__).resolve().parents[2]


# ---------------------------------------------------------------- normalizing

def tstr(t):
    """Canonical type text, mirrored by the Dart test."""
    T = pa.types
    if T.is_null(t): return 'null'
    if T.is_boolean(t): return 'bool'
    if T.is_integer(t): return ('int' if T.is_signed_integer(t) else 'uint') + str(t.bit_width)
    if T.is_floating(t): return 'float' + str(t.bit_width)
    if T.is_large_string(t): return 'large_string'
    if T.is_string_view(t): return 'string_view'
    if T.is_string(t): return 'string'
    if T.is_large_binary(t): return 'large_binary'
    if T.is_binary_view(t): return 'binary_view'
    if T.is_fixed_size_binary(t) and not T.is_decimal(t): return f'fixed_size_binary[{t.byte_width}]'
    if T.is_binary(t): return 'binary'
    if T.is_decimal(t): return f'decimal{t.bit_width}({t.precision},{t.scale})'
    if T.is_date32(t): return 'date32'
    if T.is_date64(t): return 'date64'
    if T.is_timestamp(t): return f'timestamp[{t.unit},{t.tz or ""}]'
    if T.is_time32(t) or T.is_time64(t): return f'time{t.bit_width}[{t.unit}]'
    if T.is_duration(t): return f'duration[{t.unit}]'
    if T.is_large_list(t): return f'large_list<{fstr(t.value_field)}>'
    if T.is_fixed_size_list(t): return f'fixed_size_list[{t.list_size}]<{fstr(t.value_field)}>'
    if T.is_list(t): return f'list<{fstr(t.value_field)}>'
    if T.is_map(t): return f'map<{fstr(t.key_field)},{fstr(t.item_field)},{int(t.keys_sorted)}>'
    if T.is_struct(t): return 'struct<' + ','.join(fstr(t.field(i)) for i in range(t.num_fields)) + '>'
    if T.is_dictionary(t): return f'dictionary<{tstr(t.index_type)},{tstr(t.value_type)},{int(t.ordered)}>'
    raise TypeError(f'unhandled type {t}')


def fstr(f):
    return f'{f.name}:{tstr(f.type)}' + ('' if f.nullable else '!')


def md(m):
    if m is None: return None
    return sorted([k.decode(), v.decode()] for k, v in m.items())


def jv(v):
    if isinstance(v, bytes): return {'$b': v.hex()}
    if isinstance(v, dict): return {k: jv(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)): return [jv(x) for x in v]
    return v


def field(f):
    return {'name': f.name, 'type': tstr(f.type), 'nullable': f.nullable, 'metadata': md(f.metadata)}


def schema(s):
    return {'fields': [field(f) for f in s], 'metadata': md(s.metadata)}


def norm(r):
    if isinstance(r, pa.Table):
        return {'kind': 'table', 'schema': schema(r.schema), 'rows': r.num_rows,
                'columns': [[jv(c.to_pylist()) for c in col.chunks] for col in r.columns]}
    if isinstance(r, pa.RecordBatch):
        return {'kind': 'batch', 'schema': schema(r.schema), 'rows': r.num_rows,
                'columns': [jv(c.to_pylist()) for c in r.columns]}
    if isinstance(r, pa.Schema): return {'kind': 'schema', **schema(r)}
    if isinstance(r, pa.Field): return {'kind': 'field', **field(r)}
    if isinstance(r, pa.ChunkedArray):
        return {'kind': 'chunked', 'type': tstr(r.type), 'chunks': [jv(c.to_pylist()) for c in r.chunks]}
    if isinstance(r, pa.Array):
        return {'kind': 'array', 'type': tstr(r.type), 'values': jv(r.to_pylist())}
    if isinstance(r, pa.Buffer):
        return {'kind': 'buffer', 'hex': r.hex().decode(), 'mutable': r.is_mutable}
    if isinstance(r, (list, tuple)): return [norm(x) for x in r]
    return jv(r)


def error_class(e):
    if isinstance(e, pa.ArrowInvalid): return 'ArrowInvalid'
    if isinstance(e, (pa.ArrowTypeError, TypeError)): return 'ArrowTypeError'
    if isinstance(e, IndexError): return 'RangeError'
    if isinstance(e, (KeyError, ValueError)): return 'ArgumentError'
    if isinstance(e, pa.ArrowNotImplementedError): return 'UnsupportedError'
    if isinstance(e, OSError): return 'FormatException'
    raise e


# ---------------------------------------------------------------- inputs

def T():
    return pa.table({'a': [1, 2], 'b': ['x', 'y']}).replace_schema_metadata({'k': 'v'})


def B():
    return pa.record_batch({'a': [1, 2], 'b': ['x', 'y']}).replace_schema_metadata({'k': 'v'})


def DUP():
    return pa.table([pa.array([1, 2]), pa.array([3, 4]), pa.array([5, 6])], names=['a', 'b', 'a'])


def STRUCT():
    return pa.array([{'x': 1, 'y': {'p': 'a'}}, None, {'x': 3, 'y': None}],
                    pa.struct([pa.field('x', pa.int64(), False, {'q': 'r'}),
                               ('y', pa.struct([('p', pa.string())]))]))


def CHUNKED():
    return pa.table({'a': pa.chunked_array([[1], [2, 3]]), 'b': pa.chunked_array([[4, 5], [6]])})


def DICTS():
    d1 = pa.array(['a', 'b', None]).dictionary_encode()
    d2 = pa.array(['c', 'a']).dictionary_encode()
    return pa.table({'d': pa.chunked_array([d1, d2]), 'n': pa.chunked_array([[1, 2, 3], [4, 5]])})


def A():
    return pa.table({'a': pa.array([1, 2], pa.int32()), 'b': ['x', 'y']}).replace_schema_metadata({'m': '1'})


def SCH():
    return pa.schema([('a', pa.int32()), ('b', pa.string())], metadata={'m': '1'})


TYPES = {
    'i8': pa.int8(), 'i16': pa.int16(), 'i32': pa.int32(), 'i64': pa.int64(),
    'u8': pa.uint8(), 'u16': pa.uint16(), 'u32': pa.uint32(), 'u64': pa.uint64(),
    'f16': pa.float16(), 'f32': pa.float32(), 'f64': pa.float64(),
    'd32': pa.decimal32(3, 1), 'd64': pa.decimal64(12, 3), 'd128': pa.decimal128(5, 2),
    'd256': pa.decimal256(40, 1),
    's': pa.string(), 'ls': pa.large_string(), 'b': pa.binary(), 'lb': pa.large_binary(),
    'fb': pa.binary(3), 'date32': pa.date32(), 'date64': pa.date64(),
    'ts_s': pa.timestamp('s'), 'ts_ms': pa.timestamp('ms'), 'ts_utc': pa.timestamp('s', 'UTC'),
    't32': pa.time32('s'), 't64': pa.time64('ns'), 'dur_s': pa.duration('s'),
    'dur_ms': pa.duration('ms'), 'list': pa.list_(pa.int8()), 'llist': pa.large_list(pa.int16()),
    'fsl2': pa.list_(pa.int8(), 2), 'fsl3': pa.list_(pa.int8(), 3),
    'map': pa.map_(pa.string(), pa.int8()), 'st': pa.struct([('x', pa.int8())]),
    'st2': pa.struct([('y', pa.int8()), ('x', pa.int16())]),
    'dict': pa.dictionary(pa.int8(), pa.string()),
    'dict2': pa.dictionary(pa.int32(), pa.large_string()),
    'dicto': pa.dictionary(pa.int8(), pa.string(), True), 'bool': pa.bool_(), 'null': pa.null(),
}


def nbytes_arrays():
    """Arrays whose nbytes / total buffer size are compared."""
    a = pa.array([1, None, 3, 4])
    s = pa.array(['a', 'bb', None, 'dddd'])
    return {
        'int': a, 'int.slice': a.slice(1, 2), 'int.noNull': pa.array([1, 2, 3]),
        'str': s, 'str.slice': s.slice(1, 2), 'largeStr': pa.array(['ab', 'c'], pa.large_string()),
        'bool.slice': pa.array([True, False, None] * 4).slice(3, 7),
        'list.slice': pa.array([[1, 2], None, [3]]).slice(1, 2),
        'struct.slice': pa.array([{'x': 1}, {'x': 2}, {'x': 3}]).slice(1),
        'dict.slice': pa.array(['a', 'b', 'a']).dictionary_encode().slice(1),
        'null': pa.array([None, None]),
        'int32.slice': pa.array([1, 2, 3], pa.int32()).slice(1, 1),
        'fsl': pa.array([[1, 2], [3, 4], None], pa.list_(pa.int8(), 2)).slice(1),
        'decimal': pa.array([1, None], pa.decimal128(5, 0)),
        'fixedBinary': pa.array([b'ab', b'cd'], pa.binary(2)).slice(1),
        'empty': pa.array([], pa.int64()),
    }


# ---------------------------------------------------------------- cases

def cases():
    c = []

    def add(id, fn): c.append((id, fn))

    for kind, X in (('table', T), ('batch', B)):
        col = (lambda: pa.chunked_array([[1, 2]])) if kind == 'table' else (lambda: pa.array([1, 2]))
        add(f'{kind}.append.name', lambda X=X: X().append_column('c', pa.array([1, 2])))
        add(f'{kind}.append.field', lambda X=X: X().append_column(pa.field('c', pa.int64(), False, {'f': '1'}), pa.array([1, None])))
        add(f'{kind}.append.fieldTypeMismatch', lambda X=X: X().append_column(pa.field('c', pa.int8()), pa.array([1, 2])))
        add(f'{kind}.append.lengthMismatch', lambda X=X: X().append_column('c', pa.array([1])))
        add(f'{kind}.append.dupName', lambda X=X: X().append_column('a', pa.array([7, 8])))
        add(f'{kind}.add.0', lambda X=X: X().add_column(0, 'c', pa.array([1, 2])))
        add(f'{kind}.add.end', lambda X=X: X().add_column(2, 'c', pa.array([1, 2])))
        add(f'{kind}.add.past', lambda X=X: X().add_column(3, 'c', pa.array([1, 2])))
        add(f'{kind}.add.negative', lambda X=X: X().add_column(-1, 'c', pa.array([1, 2])))
        add(f'{kind}.set.1', lambda X=X: X().set_column(1, 'c', pa.array([1, 2])))
        add(f'{kind}.set.end', lambda X=X: X().set_column(2, 'c', pa.array([1, 2])))
        add(f'{kind}.set.negative', lambda X=X: X().set_column(-1, 'c', pa.array([1, 2])))
        add(f'{kind}.set.lengthMismatch', lambda X=X: X().set_column(0, 'c', pa.array([1])))
        add(f'{kind}.remove.0', lambda X=X: X().remove_column(0))
        add(f'{kind}.remove.end', lambda X=X: X().remove_column(2))
        add(f'{kind}.remove.negative', lambda X=X: X().remove_column(-1))
        add(f'{kind}.drop.name', lambda X=X: X().drop_columns('a'))
        add(f'{kind}.drop.list', lambda X=X: X().drop_columns(['b', 'a']))
        add(f'{kind}.drop.empty', lambda X=X: X().drop_columns([]))
        add(f'{kind}.drop.missing', lambda X=X: X().drop_columns(['a', 'z']))
        add(f'{kind}.rename.list', lambda X=X: X().rename_columns(['p', 'q']))
        add(f'{kind}.rename.short', lambda X=X: X().rename_columns(['p']))
        add(f'{kind}.rename.map', lambda X=X: X().rename_columns({'a': 'p'}))
        add(f'{kind}.rename.mapMissing', lambda X=X: X().rename_columns({'z': 'p'}))
        add(f'{kind}.field.0', lambda X=X: X().field(0))
        add(f'{kind}.field.name', lambda X=X: X().field('b'))
        add(f'{kind}.field.negative', lambda X=X: X().field(-1))
        add(f'{kind}.field.past', lambda X=X: X().field(5))
        add(f'{kind}.field.missing', lambda X=X: X().field('z'))
        add(f'{kind}.column.negative', lambda X=X: X().column(-1))
        add(f'{kind}.column.tooNegative', lambda X=X: X().column(-3))
        add(f'{kind}.shape', lambda X=X: list(X().shape))
        add(f'{kind}.select.negative', lambda X=X: X().select([-1]))
        add(f'{kind}.select.repeat', lambda X=X: X().select(['a', 'a']))
        add(f'{kind}.cast.metadata', lambda X=X: X().cast(pa.schema([('a', pa.int8()), ('b', pa.string())])))
        add(f'{kind}.cast.targetMetadata', lambda X=X: X().cast(pa.schema([('a', pa.int8()), ('b', pa.string())], metadata={'z': '1'})))
        add(f'{kind}.cast.names', lambda X=X: X().cast(pa.schema([('a', pa.int8()), ('c', pa.string())])))
        add(f'{kind}.cast.count', lambda X=X: X().cast(pa.schema([('a', pa.int8())])))
        add(f'{kind}.cast.nonNull', lambda X=X: X().cast(pa.schema([pa.field('a', pa.int8(), False), ('b', pa.string())])))
        add(f'{kind}.equals.ignoresMetadata', lambda X=X: X().equals(X().replace_schema_metadata(None)))
        add(f'{kind}.equals.checkMetadata', lambda X=X: X().equals(X().replace_schema_metadata(None), check_metadata=True))
        add(f'{kind}.toStructArray', lambda X=X: X().to_struct_array())
        add(f'{kind}.fromArrays.namesLength', lambda X=X: type(X()).from_arrays([pa.array([1])], names=['a', 'b']))
        add(f'{kind}.fromArrays.noNames', lambda X=X: type(X()).from_arrays([pa.array([1])]))
        add(f'{kind}.fromArrays.schemaCount', lambda X=X: type(X()).from_arrays([pa.array([1])], schema=pa.schema([('a', pa.int8()), ('b', pa.int8())])))
        add(f'{kind}.fromArrays.schemaCasts', lambda X=X: type(X()).from_arrays([pa.array([1])], schema=pa.schema([('a', pa.int8())])))
        add(f'{kind}.fromArrays.lengths', lambda X=X: type(X()).from_arrays([pa.array([1]), pa.array([1, 2])], names=['a', 'b']))
        add(f'{kind}.fromDict.missing', lambda X=X: type(X()).from_pydict({'a': [1]}, schema=pa.schema([('b', pa.int64())])))
        add(f'{kind}.fromDict.extra', lambda X=X: type(X()).from_pydict({'a': [1], 'z': [2]}, schema=pa.schema([('a', pa.int64())])))
        add(f'{kind}.fromStruct.masked', lambda X=X: type(X()).from_struct_array(STRUCT()))
        add(f'{kind}.fromStruct.notStruct', lambda X=X: type(X()).from_struct_array(pa.array([1])))

    add('batch.append.list', lambda: B().append_column('c', [5, 6]))
    add('table.append.chunks', lambda: T().append_column('c', [[1], [2]]))
    add('table.append.chunked', lambda: T().append_column('c', pa.chunked_array([[1], [2]])))
    add('table.drop.alias', lambda: T().drop('b'))
    add('dup.drop.ambiguous', lambda: DUP().drop_columns('a'))
    add('dup.rename.mapAll', lambda: DUP().rename_columns({'a': 'z', 'b': 'a'}))
    add('dup.select.ambiguous', lambda: DUP().select(['a']))
    add('dup.field.ambiguous', lambda: DUP().field('a'))

    S = lambda: pa.table({'s': STRUCT(), 'n': [1, 2, 3]}).replace_schema_metadata({'m': '1'})
    add('table.flatten', lambda: S().flatten())
    add('table.flatten.twice', lambda: S().flatten().flatten())
    add('table.flatten.chunked', lambda: pa.table({'s': pa.chunked_array([STRUCT().slice(1), STRUCT().slice(0, 1)])}).flatten())
    add('table.flatten.emptyChunks', lambda: pa.table({'s': pa.chunked_array([], STRUCT().type)}).flatten())
    add('table.flatten.fieldMetadata', lambda: pa.table([STRUCT()], schema=pa.schema([pa.field('s', STRUCT().type, False, {'p': 'q'})])).flatten())
    add('table.fromStruct.chunked', lambda: pa.Table.from_struct_array(pa.chunked_array([STRUCT(), STRUCT().slice(1)])))
    add('table.fromStruct.emptyChunked', lambda: pa.Table.from_struct_array(pa.chunked_array([], STRUCT().type)))
    add('table.toStruct.chunks', lambda: CHUNKED().to_struct_array())
    add('table.toStruct.maxChunk', lambda: CHUNKED().to_struct_array(max_chunksize=1))
    add('table.toStruct.empty', lambda: pa.table({'a': pa.chunked_array([], pa.int8())}).to_struct_array())
    add('table.toStruct.metadataField', lambda: pa.table([pa.array([1])], schema=pa.schema([pa.field('a', pa.int64(), False, {'k': 'v'})])).to_struct_array())

    def unify_detail(t):
        col = t.unify_dictionaries().column('d')
        return {'dictionaries': [jv(ch.dictionary.to_pylist()) for ch in col.chunks],
                'indices': [jv(ch.indices.to_pylist()) for ch in col.chunks],
                'table': norm(t.unify_dictionaries())}
    add('table.unifyDictionaries', lambda: unify_detail(DICTS()))
    add('table.unifyDictionaries.shared', lambda: unify_detail(pa.table({'d': pa.chunked_array([pa.array(['a']).dictionary_encode()] * 2)})))
    add('table.unifyDictionaries.empty', lambda: pa.table({'d': pa.chunked_array([], pa.dictionary(pa.int32(), pa.string()))}).unify_dictionaries())

    # nbytes / buffer sizes
    for name, arr in nbytes_arrays().items():
        add(f'nbytes.array.{name}', lambda arr=arr: [arr.nbytes, arr.get_total_buffer_size()])
    add('nbytes.batch', lambda: (lambda b: [b.nbytes, b.get_total_buffer_size()])(pa.record_batch({'a': pa.array([1, None, 3, 4]), 's': pa.array(['a', 'bb', None, 'dddd'])})))
    add('nbytes.batch.slice', lambda: (lambda b: [b.nbytes, b.get_total_buffer_size()])(pa.record_batch({'a': pa.array([1, None, 3, 4]), 's': pa.array(['a', 'bb', None, 'dddd'])}).slice(1, 2)))
    add('nbytes.table.sharedChunks', lambda: (lambda a, s: (lambda t: [t.nbytes, t.get_total_buffer_size()])(pa.table({'a': pa.chunked_array([a, a.slice(1)]), 's': pa.chunked_array([s, s.slice(1)])})))(pa.array([1, None, 3, 4]), pa.array(['a', 'bb', None, 'dddd'])))
    add('nbytes.table.slice', lambda: (lambda t: [t.nbytes, t.get_total_buffer_size()])(pa.table({'a': pa.array([1, None, 3, 4])}).slice(1, 2)))
    add('nbytes.chunked', lambda: (lambda a: (lambda c: [c.nbytes, c.get_total_buffer_size()])(pa.chunked_array([a, a.slice(2)])))(pa.array([1, None, 3, 4])))

    # concat_tables
    other = {
        'same': lambda: pa.table({'a': pa.array([3], pa.int32()), 'b': ['z']}).replace_schema_metadata({'m': '2'}),
        'reordered': lambda: pa.table({'b': ['z'], 'a': pa.array([3], pa.int32())}),
        'missing': lambda: pa.table({'a': pa.array([3], pa.int32())}),
        'wider': lambda: pa.table({'a': pa.array([3], pa.int64()), 'b': ['z']}),
        'nullType': lambda: pa.table({'a': pa.array([None]), 'b': ['z']}),
        'extra': lambda: pa.table({'a': pa.array([3], pa.int32()), 'b': ['z'], 'c': [1.5]}),
        'incompatible': lambda: pa.table({'a': pa.array(['q']), 'b': ['z']}),
        'large': lambda: pa.table({'a': pa.array([3], pa.int32()), 'b': pa.array(['z'], pa.large_string())}),
        'nonNull': lambda: pa.table({'a': pa.array([3], pa.int32()), 'b': ['z']}).cast(pa.schema([pa.field('a', pa.int32(), False), ('b', pa.string())])),
        'fieldMetadata': lambda: pa.table({'a': pa.array([3], pa.int32()), 'b': ['z']}).cast(pa.schema([pa.field('a', pa.int32(), metadata={'f': '1'}), ('b', pa.string())])),
    }
    for po in ('none', 'default', 'permissive'):
        for name, fn in other.items():
            add(f'concat.{po}.{name}', lambda po=po, fn=fn: pa.concat_tables([A(), fn()], promote_options=po))
    add('concat.empty', lambda: pa.concat_tables([]))
    add('concat.single', lambda: pa.concat_tables([A()]))
    add('concat.badOption', lambda: pa.concat_tables([A()], promote_options='bad'))
    add('concat.emptySlice', lambda: pa.concat_tables([A().slice(0, 0), A()]))
    add('concat.nonNullFirst', lambda: pa.concat_tables([other['nonNull'](), A()], promote_options='default'))
    add('concat.three', lambda: pa.concat_tables([A(), other['missing'](), other['extra']()], promote_options='default'))
    add('concat.chunked', lambda: pa.concat_tables([CHUNKED(), CHUNKED().slice(1)]))
    add('concat.permissive.dictionary', lambda: pa.concat_tables([
        pa.table({'d': pa.array(['a']).dictionary_encode()}),
        pa.table({'d': pa.array(['b']).dictionary_encode().cast(pa.dictionary(pa.int8(), pa.string()))})], promote_options='permissive'))

    # concat_batches
    b1 = lambda: pa.record_batch({'a': [1]}).replace_schema_metadata({'m': '1'})
    b2 = lambda: pa.record_batch({'a': [2, 3]})
    add('concatBatches.metadataFirst', lambda: pa.concat_batches([b1(), b2()]))
    add('concatBatches.noMetadataFirst', lambda: pa.concat_batches([b2(), b1()]))
    add('concatBatches.empty', lambda: pa.concat_batches([]))
    add('concatBatches.names', lambda: pa.concat_batches([b1(), pa.record_batch({'b': [1]})]))
    add('concatBatches.types', lambda: pa.concat_batches([b1(), pa.record_batch({'a': pa.array([1], pa.int8())})]))
    add('concatBatches.dictionary', lambda: pa.concat_batches([pa.record_batch({'d': pa.array(['a', 'b']).dictionary_encode()}), pa.record_batch({'d': pa.array(['b', 'c']).dictionary_encode()})]))

    # unify_schemas
    s1 = lambda: pa.schema([('a', pa.int32()), ('b', pa.string())], metadata={'m': '1'})
    s2 = lambda: pa.schema([pa.field('b', pa.string(), metadata={'f': '2'}), ('c', pa.null()), ('a', pa.int32())], metadata={'m': '2', 'n': '3'})
    add('unify.basic', lambda: pa.unify_schemas([s1(), s2()]))
    add('unify.reverse', lambda: pa.unify_schemas([s2(), s1()]))
    add('unify.none', lambda: pa.unify_schemas([s1(), s2()], promote_options='none'))
    add('unify.empty', lambda: pa.unify_schemas([]))
    add('unify.dupFirst', lambda: pa.unify_schemas([pa.schema([('a', pa.int8()), ('a', pa.int8())])]))
    add('unify.dupLater', lambda: pa.unify_schemas([s1(), pa.schema([('a', pa.int8()), ('a', pa.int8())])]))
    add('unify.nullability', lambda: pa.unify_schemas([pa.schema([pa.field('a', pa.int8(), False)]), pa.schema([pa.field('a', pa.int8())])]))
    add('unify.nullToNonNull', lambda: pa.unify_schemas([pa.schema([pa.field('a', pa.null())]), pa.schema([pa.field('a', pa.int8(), False)])]))
    add('unify.nonNullWiden', lambda: pa.unify_schemas([pa.schema([pa.field('a', pa.int16(), False)]), pa.schema([pa.field('a', pa.int8(), False)])], promote_options='permissive'))
    add('unify.structDefault', lambda: pa.unify_schemas([pa.schema([('s', pa.struct([('x', pa.int8())]))]), pa.schema([('s', pa.struct([('y', pa.string()), ('x', pa.null())]))])]))
    add('unify.tzMismatch', lambda: pa.unify_schemas([pa.schema([('t', pa.timestamp('s', 'UTC'))]), pa.schema([('t', pa.timestamp('s', '+01:00'))])], promote_options='permissive'))
    add('unify.tzMissing', lambda: pa.unify_schemas([pa.schema([('t', pa.timestamp('s', 'UTC'))]), pa.schema([('t', pa.timestamp('s'))])], promote_options='permissive'))
    add('unify.listFieldName', lambda: pa.unify_schemas([pa.schema([('l', pa.list_(pa.field('item', pa.int8())))]), pa.schema([('l', pa.list_(pa.field('element', pa.null())))])]))
    names = list(TYPES)
    for po in ('default', 'permissive'):
        for i, n1 in enumerate(names):
            for n2 in names[i + 1:]:
                add(f'unify.{po}.{n1}.{n2}', lambda po=po, n1=n1, n2=n2: pa.unify_schemas(
                    [pa.schema([('x', TYPES[n1])]), pa.schema([('x', TYPES[n2])])], promote_options=po).field('x'))

    # schema / field
    f = lambda: pa.field('c', pa.int8())
    add('schema.append', lambda: SCH().append(f()))
    add('schema.insert.0', lambda: SCH().insert(0, f()))
    add('schema.insert.end', lambda: SCH().insert(2, f()))
    add('schema.insert.past', lambda: SCH().insert(3, f()))
    add('schema.insert.negative', lambda: SCH().insert(-1, f()))
    add('schema.remove.0', lambda: SCH().remove(0))
    add('schema.remove.end', lambda: SCH().remove(2))
    add('schema.remove.negative', lambda: SCH().remove(-1))
    add('schema.set.0', lambda: SCH().set(0, f()))
    add('schema.set.end', lambda: SCH().set(2, f()))
    add('schema.set.past', lambda: SCH().set(3, f()))
    add('schema.set.negative', lambda: SCH().set(-1, f()))
    add('schema.field.negative', lambda: SCH().field(-1))
    add('schema.field.past', lambda: SCH().field(5))
    add('schema.field.missing', lambda: SCH().field('z'))
    add('schema.withMetadata', lambda: SCH().with_metadata({'n': '2'}))
    add('schema.emptyTable', lambda: SCH().empty_table())
    add('schema.emptyTable.nested', lambda: pa.schema([('d', pa.dictionary(pa.int8(), pa.string())), ('l', pa.list_(pa.int8())), ('s', pa.struct([('x', pa.int8())]))]).empty_table())
    add('schema.equals.emptyMetadata', lambda: SCH().equals(SCH().with_metadata({}), check_metadata=True))
    add('field.flatten.struct', lambda: pa.field('s', pa.struct([pa.field('x', pa.int8(), False, {'k': 'v'}), ('y', pa.string())]), False, {'a': 'b'}).flatten())
    add('field.flatten.nullableParent', lambda: pa.field('s', pa.struct([pa.field('x', pa.int8(), False)])).flatten())
    add('field.flatten.plain', lambda: pa.field('n', pa.int64(), False).flatten())

    # buffers
    hw = lambda: pa.py_buffer(b'hello world')
    add('buffer.basic', lambda: [hw().size, hw().is_mutable, hw().hex().decode(), jv(hw().to_pybytes())])
    add('buffer.slice', lambda: [norm(hw().slice(6)), norm(hw().slice(6).parent), norm(hw().slice(6).slice(1).parent)])
    add('buffer.slice.atEnd', lambda: hw().slice(11))
    add('buffer.slice.pastEnd', lambda: hw().slice(12))
    add('buffer.slice.negative', lambda: hw().slice(-1))
    add('buffer.slice.tooLong', lambda: hw().slice(2, 20))
    add('buffer.slice.negativeLength', lambda: hw().slice(2, -1))
    add('buffer.equals', lambda: [hw().equals(pa.py_buffer(b'hello world')), hw().equals(hw().slice(1)), hw() == pa.py_buffer(b'hello world')])
    add('buffer.index', lambda: [hw()[1], hw()[-1]])
    add('buffer.index.past', lambda: hw()[11])
    add('buffer.allocate', lambda: pa.allocate_buffer(5))
    add('buffer.allocate.sliceImmutable', lambda: pa.allocate_buffer(4).slice(1))
    add('buffer.allocate.zero', lambda: pa.allocate_buffer(0))
    add('buffer.allocate.negative', lambda: pa.allocate_buffer(-1))
    add('buffer.resizable', lambda: (lambda r: (r.resize(5), r)[1])(pa.allocate_buffer(3, resizable=True)))
    add('buffer.resizable.shrink', lambda: (lambda r: (r.resize(2), r)[1])(pa.allocate_buffer(3, resizable=True)))
    add('buffer.resizable.negative', lambda: pa.allocate_buffer(3, resizable=True).resize(-1))
    add('buffer.hex.empty', lambda: pa.py_buffer(b'').hex().decode())

    # codecs
    data = b'hello hello hello hello world' * 3 + bytes(range(256))
    for name in ('lz4', 'lz4_frame', 'LZ4', 'lz4_raw', 'zstd', 'Zstd', 'snappy', 'gzip'):
        add(f'codec.{name}.info', lambda name=name: [pa.Codec(name).name, pa.Codec.is_available(name), pa.Codec.supports_compression_level(name)])
        add(f'codec.{name}.roundTrip', lambda name=name: pa.decompress(pa.compress(data, codec=name), decompressed_size=len(data), codec=name))
        add(f'codec.{name}.fromPyArrow', lambda name=name: {'compressed': pa.compress(data, codec=name).hex().decode(), 'size': len(data), 'plain': data.hex()})
        add(f'codec.{name}.noSize', lambda name=name: pa.decompress(pa.compress(data, codec=name), codec=name))
        if name != 'snappy':  # PyArrow: ArrowInvalid for snappy, OSError otherwise
            add(f'codec.{name}.tooSmall', lambda name=name: pa.Codec(name).decompress(pa.Codec(name).compress(data), decompressed_size=len(data) - 1))
        add(f'codec.{name}.empty', lambda name=name: pa.decompress(pa.compress(b'', codec=name), decompressed_size=0, codec=name))
        add(f'codec.{name}.emptyFromPyArrow', lambda name=name: {'compressed': pa.compress(b'', codec=name).hex().decode(), 'size': 0, 'plain': ''})
    for name in ('lz4', 'zstd', 'gzip'):
        add(f'codec.{name}.levels', lambda name=name: [pa.Codec.minimum_compression_level(name), pa.Codec.maximum_compression_level(name), pa.Codec.default_compression_level(name), pa.Codec(name).compression_level, pa.Codec(name, compression_level=3).compression_level])
        add(f'codec.{name}.level3', lambda name=name: {'compressed': pa.Codec(name, compression_level=3).compress(data).hex().decode(), 'size': len(data), 'plain': data.hex()})
    add('codec.snappy.level', lambda: pa.Codec('snappy').compression_level)
    add('codec.snappy.withLevel', lambda: pa.Codec('snappy', compression_level=3))
    add('codec.snappy.defaultLevel', lambda: pa.Codec.default_compression_level('snappy'))
    add('codec.snappy.minLevel', lambda: pa.Codec.minimum_compression_level('snappy'))
    for name in ('none', 'uncompressed', 'foo'):
        add(f'codec.invalid.{name}', lambda name=name: pa.Codec(name))
        add(f'codec.invalid.{name}.isAvailable', lambda name=name: pa.Codec.is_available(name))
    for path in ('a.gz', 'a.lz4', 'a.zst', 'a.zstd', 'a', 'A.GZ'):
        add(f'codec.detect.{path}', lambda path=path: pa.Codec.detect(path).name)
    add('codec.gzip.corrupt', lambda: pa.Codec('gzip').decompress(b'garbage', decompressed_size=5))
    add('codec.compressBuffer', lambda: pa.decompress(pa.compress(pa.py_buffer(b'abc'), codec='zstd'), decompressed_size=3, codec='zstd'))
    return c


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', default=str(ROOT / 'test/conformance/fixtures/tabular_pyarrow.json'))
    args = parser.parse_args()
    if pa.__version__ != '26.0.0':
        raise RuntimeError('Expected PyArrow 26.0.0')
    records = []
    seen = set()
    for id, fn in cases():
        assert id not in seen, id
        seen.add(id)
        try:
            expected = {'ok': norm(fn())}
        except Exception as error:  # noqa: BLE001 - classified below
            expected = {'error': error_class(error)}
        records.append({'id': id, 'expected': expected})
    Path(args.output).write_text(json.dumps(records, indent=1, sort_keys=True, ensure_ascii=True) + '\n')


if __name__ == '__main__':
    main()
