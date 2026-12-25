#!/usr/bin/env python3
"""PyArrow 26 oracle for the numeric, conditional, set lookup and cast
functions of pyarrow.compute.

`types` tabulates the result type (or error class) of each function over
every input type of oracle_compute.TYPES, on one-row all-null arrays.
`cases` holds values; arguments, options and results travel as base64
Arrow IPC streams. Results of libm functions (exp, sin, ...) are rounded to
12 significant digits (5 for float32) so that the fixture does not depend
on the CPU that glibc picks a code path for.

    .venv/bin/python tool/conformance/oracle_compute_math.py
"""
import base64
import decimal
import json
import math
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from oracle_compute import TYPES, attempt, normalized  # noqa: E402
from oracle_compute import stream as table_stream  # noqa: E402

OUT = Path('test/conformance/fixtures/compute_math_pyarrow.json')
NAN, INF = math.nan, math.inf
D = decimal.Decimal
A = pa.array
S = pa.scalar

LIBM = {'exp', 'expm1', 'ln', 'log10', 'log1p', 'log2', 'logb', 'sin', 'cos', 'tan',
        'asin', 'acos', 'atan', 'atan2', 'sinh', 'cosh', 'tanh', 'asinh', 'acosh',
        'atanh', 'power', 'hypot', 'cbrt'}


def is_libm(fn):
    return fn.removesuffix('_checked') in LIBM


DATA = []
DATA_INDEX = {}
SCHEMAS = []


def split(kind, encoded):
    """[kind, schema index in SCHEMAS, base64 rest of the stream]: the
    schema message, shared by many streams, is stored once."""
    raw = base64.b64decode(encoded)
    end = 8 + int.from_bytes(raw[4:8], 'little')
    schema = base64.b64encode(raw[:end]).decode()
    if schema not in SCHEMAS:
        SCHEMAS.append(schema)
    return (kind, SCHEMAS.index(schema), base64.b64encode(raw[end:]).decode())


def stream(value):
    """Index in DATA of the [kind, base64 IPC stream] of an Array,
    ChunkedArray or Scalar; equal streams are stored once."""
    if isinstance(value, pa.Scalar):
        encoded = ('scalar', table_stream(pa.repeat(value, 1))[1])
    else:
        encoded = tuple(table_stream(value))
    encoded = split(*encoded)
    if encoded not in DATA_INDEX:
        DATA_INDEX[encoded] = len(DATA)
        DATA.append(list(encoded))
    return DATA_INDEX[encoded]


def schema_stream(t):
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, pa.schema([('t', t)])):
        pass
    return base64.b64encode(sink.getvalue().to_pybytes()).decode()


def encode(value):
    """JSON form of an option value: types and data as IPC streams."""
    if isinstance(value, pa.DataType):
        return {'type': schema_stream(value)}
    if isinstance(value, (pa.Array, pa.ChunkedArray, pa.Scalar)):
        return {'datum': stream(value)}
    if isinstance(value, (list, tuple)):
        return [encode(v) for v in value]
    return value


def rounded(value):
    """Floats of a libm result to 12 (float32: 5) significant digits."""
    if isinstance(value, pa.ChunkedArray):
        return pa.chunked_array([rounded(c) for c in value.chunks], value.type)
    t = value.type
    if not pa.types.is_floating(t):
        return value
    digits = 5 if t == pa.float32() else 12
    fix = lambda v: v if v is None or not math.isfinite(v) or v == 0 else float(f'{v:.{digits}g}')
    if isinstance(value, pa.Scalar):
        return S(fix(value.as_py()), t)
    return A([fix(v) for v in value.to_pylist()], t)


def outcome(result, approximate=False):
    if isinstance(result, dict):
        return result
    if approximate:
        result = rounded(result)
    if isinstance(result, pa.ChunkedArray):
        return {'value': stream(normalized(result)), 'chunks': [len(c) for c in result.chunks]}
    return {'value': stream(normalized(result))}


class Oracle:
    def __init__(self):
        self.cases = []
        self.ids = set()

    def case(self, name, fn, args, options=None, **kwargs):
        """One call of `fn` through pc.call_function; options as
        (OptionsClass name, kwargs)."""
        cls, kw = options or (None, {})
        make = lambda: getattr(pc, cls)(**kw) if cls else None
        result = attempt(lambda: pc.call_function(fn, args, make()))
        self.add(f'{fn}.{name}', fn, args, cls, kw, outcome(result, is_libm(fn)), **kwargs)

    def helper(self, name, fn, args, kwargs):
        """One call of the module function pc.<fn>(*args, **kwargs)."""
        result = attempt(lambda: getattr(pc, fn)(*args, **kwargs))
        self.add(f'helper.{fn}.{name}', fn, args, 'helper', kwargs, outcome(result))

    def add(self, id, fn, args, cls, kw, expected, **extra):
        assert id not in self.ids, id
        self.ids.add(id)
        row = {'id': id, 'fn': fn, 'args': [stream(a) for a in args],
               'options': None if cls is None else {'class': cls, **{k: encode(v) for k, v in kw.items()}},
               'expected': expected}
        if is_libm(fn):
            row['approx'] = True
        row.update(extra)
        self.cases.append(row)


def result_type(call):
    result = attempt(lambda: str(call().type))
    return result['error'] if isinstance(result, dict) else result


class TypeTable:
    """Result types of rows of calls over the one-row null arrays of TYPES.
    An argument '$x' is the typed input; options are (class, kwargs) where
    a kwarg value '$x' is the input too."""

    def __init__(self):
        self.names = []
        self.rows = []

    def compact(self, results):
        for r in results:
            if r not in self.names:
                self.names.append(r)
        return [self.names.index(r) for r in results]

    def row(self, label, fn, args=('$x',), options=None, skip=()):
        cls, kw = options or (None, {})

        def call(x):
            put = lambda v: x if isinstance(v, str) and v == '$x' else v
            obj = getattr(pc, cls)(**{k: put(v) for k, v in kw.items()}) if cls else None
            return pc.call_function(fn, [put(a) for a in args], obj)

        results = ['crash' if i in skip else result_type(lambda: call(pa.nulls(1, t)))
                   for i, t in enumerate(TYPES)]
        self.rows.append({'label': label, 'fn': fn,
                          'args': [a if isinstance(a, str) else stream(a) for a in args],
                          'options': None if cls is None else {
                              'class': cls, **{k: v if isinstance(v, str) and v == '$x' else encode(v)
                                               for k, v in kw.items()}},
                          'results': self.compact(results)})

    def binary(self, fn):
        rows = [pa.nulls(1, t) for t in TYPES]
        return [self.compact([result_type(lambda: pc.call_function(fn, [x, y])) for y in rows])
                for x in rows]

    def document(self, binary):
        schema = pa.schema([(str(i), t) for i, t in enumerate(TYPES)])
        return {'schema': table_stream(schema.empty_table())[1], 'results': self.names,
                'rows': self.rows, 'binary': {f: self.binary(f) for f in binary}}


def write(out, types, cases):
    lines = [f'"types": {json.dumps(types)}',
             f'"schemas": {json.dumps(SCHEMAS)}',
             '"data": [\n' + ',\n'.join(json.dumps(d) for d in DATA) + '\n]',
             '"cases": [\n' + ',\n'.join(json.dumps(c) for c in cases) + '\n]']
    out.write_text('{\n' + ',\n'.join(lines) + '\n}\n')
    print(f'{out}: {len(cases)} cases, {len(types["rows"])} type rows, '
          f'{len(types["binary"])} binary tables')


# --------------------------------------------------------------------------

UNARY_MATH = ['sqrt', 'exp', 'expm1', 'ln', 'log10', 'log1p', 'log2', 'sin', 'cos', 'tan',
              'asin', 'acos', 'atan', 'sinh', 'cosh', 'tanh', 'asinh', 'acosh', 'atanh']
CHECKED_MATH = ['sqrt', 'ln', 'log10', 'log1p', 'log2', 'sin', 'cos', 'tan', 'asin', 'acos',
                'acosh', 'atanh']
ROUNDING = ['floor', 'ceil', 'trunc', 'round', 'round_to_multiple']
MODES = ['down', 'up', 'towards_zero', 'towards_infinity', 'half_down', 'half_up',
         'half_towards_zero', 'half_towards_infinity', 'half_to_even', 'half_to_odd']
BINARY = ['power', 'power_checked', 'atan2', 'hypot', 'logb', 'logb_checked', 'bit_wise_and',
          'bit_wise_or', 'bit_wise_xor', 'shift_left', 'shift_left_checked', 'shift_right',
          'shift_right_checked', 'modulo', 'modulo_checked', 'remainder', 'remainder_checked',
          'round_binary', 'max_element_wise', 'min_element_wise', 'coalesce']
OTHER_UNARY = ['bit_wise_not', 'is_finite', 'is_inf', 'true_unless_null', 'fill_null_forward',
               'fill_null_backward']

INT_RANGES = [(pa.int8(), -128, 127), (pa.int16(), -2**15, 2**15 - 1),
              (pa.int32(), -2**31, 2**31 - 1), (pa.int64(), -2**63, 2**63 - 1),
              (pa.uint8(), 0, 255), (pa.uint16(), 0, 2**16 - 1),
              (pa.uint32(), 0, 2**32 - 1), (pa.uint64(), 0, 2**64 - 1)]
FLOATS = [0.0, -0.0, 0.5, -0.5, 1.0, -1.0, 2.0, 3.0, 10.0, 100.0, 1e-10, -1e-300, 1e300,
          -1e300, 710.0, -710.0, 2.5, -2.5, 0.1, 0.9999, NAN, INF, -INF, None]


def dec(values, t):
    return A([None if v is None else D(v) for v in values], t)


def type_rows(table):
    for f in UNARY_MATH + [f + '_checked' for f in CHECKED_MATH] + ROUNDING + OTHER_UNARY:
        table.row(f, f)
    for mode in ('down', 'half_up'):
        table.row(f'round.{mode}', 'round', options=('RoundOptions', {'ndigits': -1, 'round_mode': mode}))
        table.row(f'round_to_multiple.{mode}', 'round_to_multiple',
                  options=('RoundToMultipleOptions', {'multiple': 2, 'round_mode': mode}))
    table.row('round_to_multiple.scalar', 'round_to_multiple',
              options=('RoundToMultipleOptions', {'multiple': S(2, pa.int32())}))
    table.row('max_element_wise.1', 'max_element_wise')
    table.row('min_element_wise.3', 'min_element_wise', ['$x', '$x', '$x'])
    table.row('coalesce.1', 'coalesce')
    table.row('coalesce.3', 'coalesce', ['$x', '$x', '$x'])
    table.row('if_else', 'if_else', [A([None], pa.bool_()), '$x', '$x'])
    table.row('if_else.cond', 'if_else', ['$x', A([1]), A([2])])
    table.row('if_else.null', 'if_else', [A([True]), '$x', pa.nulls(1)])
    table.row('choose', 'choose', [A([0], pa.int8()), '$x', '$x'])
    table.row('choose.index', 'choose', ['$x', A([1]), A([2])])
    cond = pa.StructArray.from_arrays([A([True])], names=['a'])
    table.row('case_when', 'case_when', [cond, '$x', '$x'])
    table.row('case_when.cond', 'case_when', ['$x', A([1])])
    table.row('replace_with_mask', 'replace_with_mask', ['$x', A([True]), '$x'])
    table.row('replace_with_mask.mask', 'replace_with_mask', [A([1]), '$x', A([2])])
    for f in ('is_in', 'index_in'):
        table.row(f, f, options=('SetLookupOptions', {'value_set': '$x'}))
        table.row(f'{f}.int64set', f, options=('SetLookupOptions', {'value_set': A([1])}))
        table.row(f'{f}_meta_binary', f'{f}_meta_binary', ['$x', '$x'])
    table.row('cast.int64', 'cast', options=('CastOptions', {'target_type': pa.int64()}))
    table.row('cast.string', 'cast', options=('CastOptions', {'target_type': pa.string()}))


def unary_math_cases(o):
    inputs = {'float64': A(FLOATS), 'float32': A(FLOATS, pa.float32())}
    for t, lo, hi in INT_RANGES:
        inputs[str(t)] = A([None, 0, 1, 2, 10, lo, hi] + ([-1] if lo else []), t)
    inputs['decimal128'] = dec(['1.50', '-2.25', None, '999.99', '0.01', '0'], pa.decimal128(5, 2))
    inputs['decimal256'] = dec(['1.5', '-2.25', None, '1e20'], pa.decimal256(40, 5))
    inputs['decimal32'] = dec(['1.5', '0.25', None], pa.decimal32(5, 2))
    inputs['decimal64'] = dec(['1.5', '0.25', None], pa.decimal64(12, 3))
    inputs['dictionary'] = A([4, None, 1, 4], pa.int32()).dictionary_encode()
    for f in UNARY_MATH:
        for name, x in inputs.items():
            o.case(name, f, [x])
        o.case('null', f, [pa.nulls(3)])
        o.case('empty', f, [A([], pa.float64())])
        o.case('slice', f, [inputs['float64'][3:9]])
        o.case('chunked', f, [pa.chunked_array([[1.0, 4.0], [], [None, 0.25]])])
        o.case('scalar', f, [S(0.5)])
        o.case('scalarNull', f, [S(None, pa.float64())])
        o.case('scalarInt', f, [S(4, pa.uint8())])
        o.case('arity', f, [A([1.0]), A([1.0])])
    for f in CHECKED_MATH:
        f += '_checked'
        for i, v in enumerate(FLOATS):
            o.case(f'float64.{i}', f, [A([v, None])])
        o.case('float32', f, [A([0.5, None], pa.float32())])
        o.case('float32.bad', f, [A([-5.0], pa.float32())])
        for v in (0, -1, 1, 2):
            o.case(f'int8.{v}', f, [A([v], pa.int8())])
        o.case('decimal', f, [dec(['0.50', None], pa.decimal128(5, 2))])
        o.case('decimal.bad', f, [dec(['-2.00'], pa.decimal128(5, 2))])
        o.case('null', f, [pa.nulls(2)])
        o.case('scalar', f, [S(0.5)])
        o.case('chunked', f, [pa.chunked_array([[0.5], [None]])])


def rounding_cases(o):
    xf = A([1.5, 2.5, -1.5, -2.5, 0.5, -0.5, 1.25, 1.35, 12345.678, -12345.678, 0.0, -0.0,
            1e300, -1e300, NAN, INF, -INF, None, 2.675, 5e-324, 0.15, -0.0049])
    xi = A([None, 0, 5, 15, 25, -5, -15, -25, 149, 150, -151, 1234, 2**62, -2**63, 2**63 - 1])
    xu = A([None, 0, 5, 15, 25, 249, 250, 255], pa.uint8())
    xs = A([None, -128, -125, -5, 5, 124, 125, 127], pa.int8())
    xd = dec(['1.505', '-1.505', '2.500', '-2.500', '0.005', None, '9999.999', '-9999.999', '0.000',
              '1.234', '-0.050'], pa.decimal128(7, 3))
    xd256 = dec(['1.50000', '-2.50000', None, '12345678901234567890.12345'], pa.decimal256(40, 5))
    xd_neg = dec(['1200', '-1500', None], pa.decimal128(4, -2))
    for f in ('floor', 'ceil', 'trunc'):
        for name, x in (('float64', xf), ('float32', xf.cast(pa.float32())), ('int64', xi),
                        ('uint8', xu), ('int8', xs), ('decimal128', xd), ('decimal256', xd256),
                        ('decimalNegativeScale', xd_neg)):
            o.case(name, f, [x])
        o.case('null', f, [pa.nulls(2)])
        o.case('scalar', f, [S(-1.5)])
        o.case('chunked', f, [pa.chunked_array([[1.5], [], [None, -0.5]])])
        o.case('dictionary', f, [A([1.5, None, 1.5]).dictionary_encode()])
    for mode in MODES:
        for nd in (-2, -1, 0, 1, 2):
            opts = ('RoundOptions', {'ndigits': nd, 'round_mode': mode})
            o.case(f'float64.{mode}.{nd}', 'round', [xf], opts)
            o.case(f'decimal128.{mode}.{nd}', 'round', [xd], opts)
        for nd in (0, 1):
            o.case(f'float32.{mode}.{nd}', 'round', [xf.cast(pa.float32())],
                   ('RoundOptions', {'ndigits': nd, 'round_mode': mode}))
        for nd in (-1, -2):
            opts = ('RoundOptions', {'ndigits': nd, 'round_mode': mode})
            o.case(f'int64.{mode}.{nd}', 'round', [xi], opts)
            o.case(f'decimal256.{mode}.{nd}', 'round', [xd256], opts)
        for v in sorted(set(xs.to_pylist() + xu.to_pylist()) - {None}):
            for t in (pa.int8(), pa.uint8()):
                if (t == pa.uint8() and v < 0) or (t == pa.int8() and v > 127):
                    continue
                o.case(f'{t}.{v}.{mode}', 'round', [A([v], t)],
                       ('RoundOptions', {'ndigits': -1, 'round_mode': mode}))
        for m in (2, 0.5, 0.3, 10):
            o.case(f'float64.{mode}.{m}', 'round_to_multiple', [xf],
                   ('RoundToMultipleOptions', {'multiple': m, 'round_mode': mode}))
        o.case(f'int64.{mode}', 'round_to_multiple', [xi],
               ('RoundToMultipleOptions', {'multiple': 10, 'round_mode': mode}))
        o.case(f'int8.{mode}', 'round_to_multiple', [xs],
               ('RoundToMultipleOptions', {'multiple': 10, 'round_mode': mode}))
        o.case(f'uint8.{mode}', 'round_to_multiple', [xu],
               ('RoundToMultipleOptions', {'multiple': 10, 'round_mode': mode}))
        o.case(f'decimal128.{mode}', 'round_to_multiple', [xd],
               ('RoundToMultipleOptions', {'multiple': S(D('0.02'), pa.decimal128(3, 2)), 'round_mode': mode}))
        o.case(f'{mode}', 'round_binary', [xf, A([(i % 5) - 2 for i in range(len(xf))])],
               ('RoundBinaryOptions', {'round_mode': mode}))
        o.case(f'decimal.{mode}', 'round_binary', [xd, A([(i % 5) - 2 for i in range(len(xd))], pa.int32())],
               ('RoundBinaryOptions', {'round_mode': mode}))
    for nd in (-400, -20, 20, 400, 3, 4, 5):
        o.case(f'float64.{nd}', 'round', [xf], ('RoundOptions', {'ndigits': nd}))
        o.case(f'int64.{nd}', 'round', [xi], ('RoundOptions', {'ndigits': nd}))
        o.case(f'decimal128.{nd}', 'round', [xd], ('RoundOptions', {'ndigits': nd}))
        o.case(f'int8.{nd}', 'round', [xs], ('RoundOptions', {'ndigits': nd}))
    o.case('decimalNegativeScale', 'round', [xd_neg], ('RoundOptions', {'ndigits': -3}))
    o.case('default', 'round', [xf])
    o.case('null', 'round', [pa.nulls(2)])
    o.case('scalar', 'round', [S(2.5)], ('RoundOptions', {'ndigits': 0, 'round_mode': 'half_up'}))
    o.case('chunked', 'round', [pa.chunked_array([[2.5], [None]])])
    o.case('dictionary', 'round', [A([25, None, 25]).dictionary_encode()], ('RoundOptions', {'ndigits': -1}))
    o.case('badMode', 'round', [xf], ('RoundOptions', {'round_mode': 'nope'}))
    for m in (0, -2, 2.5, 1e30, S(3, pa.int8()), S(3.5, pa.float32()), S(None, pa.int64()),
              S('x'), S(D('0.5'), pa.decimal128(5, 1))):
        o.case(f'multiple.{m!r}', 'round_to_multiple', [A([7, None, 125], pa.int8())],
               ('RoundToMultipleOptions', {'multiple': m}))
        o.case(f'multiple.float.{m!r}', 'round_to_multiple', [A([7.25, None])],
               ('RoundToMultipleOptions', {'multiple': m}))
        o.case(f'multiple.decimal.{m!r}', 'round_to_multiple', [xd],
               ('RoundToMultipleOptions', {'multiple': m}))
    o.case('overflow', 'round_to_multiple', [A([2**63 - 5])], ('RoundToMultipleOptions', {'multiple': 10}))
    o.case('uint64', 'round_to_multiple', [A([2**64 - 5, 3], pa.uint64())],
           ('RoundToMultipleOptions', {'multiple': 10}))
    o.case('null', 'round_to_multiple', [pa.nulls(2)])
    for name, x, s in (
        ('int', A([125, 1234, None, 5]), A([-1, -2, 0, None])),
        ('int.positive', A([125, 1234]), A([1, 30])),
        ('int.huge', A([125, 1234]), A([-30, -19])),
        ('float.int8', xf[:4], A([0, 1, -1, 2], pa.int8())),
        ('float.float', xf[:4], A([0.0, 1.0, -1.0, 2.0])),
        ('float32', xf.cast(pa.float32())[:4], A([0, 1, -1, 2])),
        ('scalar', S(1.25), S(1)),
        ('scalarArray', S(1.25), A([0, 1, None])),
        ('arrayScalar', xf, S(1, pa.uint8())),
        ('chunked', pa.chunked_array([[1.25], [2.5, None]]), A([1, 0, 0])),
        ('decimal.scalar', xd, S(-1, pa.int64())),
        ('decimal256', xd256, S(2)),
        ('null', pa.nulls(2), A([1, 2])),
        ('nullDigits', A([1.5]), pa.nulls(1)),
        ('uint8', xu, S(-1)),
    ):
        o.case(name, 'round_binary', [x, s])
    o.case('mismatch', 'round_binary', [A([1.5, 2]), A([1])])


def binary_cases(o):
    ints = {str(t): A([None, 0, 1, 2, 3, 7, 100, lo, hi] + ([-1, -2, -7] if lo else []), t)
            for t, lo, hi in INT_RANGES}
    for f in ('power', 'power_checked'):
        for name, x in ints.items():
            t = x.type
            for e in (0, 2, 7, 63, 64, -1):
                if e < 0 and not pa.types.is_signed_integer(t):
                    continue
                if e > 64 and t.bit_width < 64:
                    continue
                o.case(f'{name}.{e}', f, [x, S(e, t)] if f == 'power' else [x.filter(pc.is_valid(x))[:4], S(e, t)])
        xf = A(FLOATS)
        o.case('float64', f, [xf, A(list(reversed(FLOATS)))])
        o.case('float64.half', f, [xf, S(0.5)])
        o.case('float32', f, [xf.cast(pa.float32()), S(2.0, pa.float32())])
        o.case('float.int', f, [xf, S(2)])
        o.case('int.float', f, [A([2, None, 4]), S(0.5)])
        o.case('mixed', f, [A([2, 3], pa.int8()), A([3, 2], pa.uint16())])
        o.case('decimal', f, [dec(['1.5', '2.0', None], pa.decimal128(5, 2)), S(2)])
        o.case('decimal.decimal', f, [dec(['1.5'], pa.decimal128(5, 2)), dec(['2.0'], pa.decimal128(5, 2))])
        o.case('null', f, [pa.nulls(2), A([1, 2])])
        o.case('scalars', f, [S(2), S(10)])
        o.case('chunked', f, [pa.chunked_array([[2], [None, 3]]), S(3)])
        o.case('negativeOne', f, [A([-1, 1, 0]), S(-1)])
        o.case('zeroNegative', f, [A([0]), S(-1)])
        o.case('zeroNegative.float', f, [A([0.0, -0.0]), S(-1.0)])
        o.case('negative.half', f, [A([-8.0]), S(1 / 3)])
        o.case('overflowInt64', f, [A([3]), S(40)])
    xf = A(FLOATS)
    yf = A(list(reversed(FLOATS)))
    for f in ('atan2', 'hypot', 'logb', 'logb_checked'):
        o.case('float64', f, [xf, yf])
        o.case('float32', f, [xf.cast(pa.float32()), yf.cast(pa.float32())])
        o.case('int', f, [A([1, 2, 8, None, 0, -3]), A([2, 2, 2, 2, 3, 4])])
        o.case('mixed', f, [A([1, 2], pa.int8()), A([0.5, 2], pa.float32())])
        o.case('decimal', f, [dec(['1.5', None], pa.decimal128(5, 2)), S(2)])
        o.case('scalars', f, [S(8.0), S(2.0)])
        o.case('null', f, [pa.nulls(2), A([1.0, 2.0])])
        o.case('chunked', f, [pa.chunked_array([[8.0], [None]]), S(2.0)])
    for v, b in ((0.0, 2.0), (-1.0, 2.0), (8.0, 1.0), (8.0, 0.0), (8.0, -2.0), (0.0, 0.0), (1.0, 1.0)):
        o.case(f'{v}.{b}', 'logb_checked', [A([v]), A([b])])
    for f in ('bit_wise_and', 'bit_wise_or', 'bit_wise_xor', 'shift_left', 'shift_left_checked',
              'shift_right', 'shift_right_checked'):
        for name, x in ints.items():
            t = x.type
            o.case(name, f, [x, x[::-1]])
            for s in sorted({0, 1, 3, 7, t.bit_width - 1, t.bit_width, t.bit_width + 1} | ({-1} if pa.types.is_signed_integer(t) else set())):
                o.case(f'{name}.{s}', f, [x, S(s, t) if s < 2 ** (t.bit_width - 1) else S(s)])
        o.case('mixed', f, [A([1, 2], pa.int8()), A([3, 1], pa.uint16())])
        o.case('mixed.signed', f, [A([-1, 2], pa.int8()), A([3, 1], pa.uint8())])
        o.case('scalars', f, [S(12), S(2)])
        o.case('null', f, [pa.nulls(2), A([1, 2])])
        o.case('chunked', f, [pa.chunked_array([[5], [None, 6]]), S(1)])
        o.case('float', f, [A([1.0]), S(1)])
        o.case('dictionary', f, [A([5, None, 5]).dictionary_encode(), S(1)])
    for name, x in ints.items():
        o.case(name, 'bit_wise_not', [x])
    o.case('null', 'bit_wise_not', [pa.nulls(2)])
    o.case('scalar', 'bit_wise_not', [S(5, pa.uint8())])
    o.case('chunked', 'bit_wise_not', [pa.chunked_array([[1], [None]])])
    for f in ('modulo', 'modulo_checked', 'remainder', 'remainder_checked'):
        for name, x in ints.items():
            t = x.type
            nz = x.filter(pc.not_equal(x, S(0, t)))
            for d in (1, 3, 7, -1, -3, 0):
                if d < 0 and not pa.types.is_signed_integer(t):
                    continue
                o.case(f'{name}.{d}', f, [x if d else nz, S(d, t)])
                if name in ('int8', 'uint64'):
                    o.case(f'{name}.{d}.swapped', f, [S(d, t), nz])
        o.case('float64', f, [xf, yf])
        o.case('float64.zero', f, [A([1.0, -1.0, 0.0]), S(0.0)])
        o.case('float64.signs', f, [A([7.5, -7.5, 7.5, -7.5, -0.0, 0.0]), A([2.0, 2.0, -2.0, -2.0, 3.0, -3.0])])
        o.case('float32', f, [xf.cast(pa.float32()), S(2.5, pa.float32())])
        o.case('mixed', f, [A([7, -7], pa.int8()), A([3, 3], pa.uint16())])
        o.case('int.float', f, [A([7, -7]), S(2.5)])
        o.case('decimal', f, [dec(['7.50', '-7.50', None], pa.decimal128(5, 2)), dec(['2.0', '2.0', '1.0'], pa.decimal128(5, 1))])
        o.case('decimal.zero', f, [dec(['7.50'], pa.decimal128(5, 2)), S(D('0'), pa.decimal128(3, 0))])
        o.case('decimal.int', f, [dec(['7.50', '-7.50'], pa.decimal128(5, 2)), S(2)])
        o.case('decimal256', f, [dec(['7.50', '-7.50'], pa.decimal256(45, 2)), S(2)])
        o.case('scalars', f, [S(7), S(-2)])
        o.case('null', f, [pa.nulls(2), A([1, 2])])
        o.case('chunked', f, [pa.chunked_array([[7], [None, -7]]), S(3)])
        o.case('minOverMinusOne', f, [A([-2**63]), S(-1)])
        o.case('duration', f, [A([7], pa.duration('s')), A([2], pa.duration('s'))])


def predicate_cases(o):
    xf = A(FLOATS)
    for f in ('is_finite', 'is_inf', 'true_unless_null'):
        o.case('float64', f, [xf])
        o.case('float32', f, [xf.cast(pa.float32())])
        o.case('float16', f, [A([1, None, INF], pa.float16())])
        o.case('int', f, [A([1, None, 3], pa.uint16())])
        o.case('decimal', f, [dec(['1.5', None], pa.decimal128(5, 2))])
        o.case('duration', f, [A([1, None], pa.duration('ms'))])
        o.case('null', f, [pa.nulls(3)])
        o.case('scalar', f, [S(INF)])
        o.case('scalarNull', f, [S(None, pa.float64())])
        o.case('chunked', f, [pa.chunked_array([[INF], [], [None, 1.0]])])
        o.case('slice', f, [xf[17:]])
        o.case('string', f, [A(['a', None])])
        o.case('dictionary', f, [A([1.0, None, INF]).dictionary_encode()])
        o.case('list', f, [A([[1], None, []])])


def element_wise_cases(o):
    for f in ('max_element_wise', 'min_element_wise'):
        for skip in (True, False):
            opts = ('ElementWiseAggregateOptions', {'skip_nulls': skip})
            sk = f'skip{skip}'
            o.case(f'int.{sk}', f, [A([1, None, 3, None]), A([2, 1, None, None]), A([0, 5, 2, None])], opts)
            o.case(f'float.{sk}', f, [A([1.0, NAN, -0.0, 0.0, None, NAN]), A([NAN, 2.0, 0.0, -0.0, 1.0, None])], opts)
            o.case(f'mixed.{sk}', f, [A([1, None], pa.int8()), A([2.5, 1.5], pa.float32()), S(2)], opts)
            o.case(f'scalars.{sk}', f, [S(1), S(None, pa.int64()), S(3)], opts)
            o.case(f'string.{sk}', f, [A(['b', None, 'a']), A(['a', 'c', None])], opts)
            o.case(f'decimal.{sk}', f, [dec(['1.5', None], pa.decimal128(5, 2)), dec(['1.25', '2'], pa.decimal128(6, 3))], opts)
            o.case(f'chunked.{sk}', f, [pa.chunked_array([[1], [None, 3]]), A([2, 2, 2])], opts)
        o.case('single', f, [A([3, None])])
        o.case('none', f, [])
        o.case('mismatch', f, [A([1, 2]), A([1])])
        o.case('int.uint', f, [A([-1, 5]), A([3, 2], pa.uint64())])
        o.case('int.decimal', f, [A([-1, 5]), dec(['1.5', None], pa.decimal128(5, 2))])
        o.case('float.decimal', f, [A([-1.0, 5.0]), dec(['1.5', None], pa.decimal128(5, 2))])
        o.case('date', f, [A([1, None], pa.date32()), A([0, 3], pa.date32())])
        o.case('timestamp', f, [A([1, None], pa.timestamp('s')), A([999, 3], pa.timestamp('ms'))])
        o.case('timestamp.zones', f, [A([1], pa.timestamp('s', 'UTC')), A([999], pa.timestamp('s'))])
        o.case('duration', f, [A([1, None], pa.duration('s')), A([999, 3], pa.duration('ms'))])
        o.case('time', f, [A([1, None], pa.time32('s')), A([999, 3], pa.time32('ms'))])
        o.case('binary', f, [A([b'a', b'\xff']), A([b'b', b'\x00'])])
        o.case('large', f, [A(['a', 'z']), A(['b', 'c'], pa.large_string())])
        o.case('fixed', f, [A([b'ab', b'zz'], pa.binary(2)), A([b'ba', b'aa'], pa.binary(2))])
        o.case('dictionary', f, [A([1, 2]).dictionary_encode(), A([2, 1])])
        o.case('bool', f, [A([True, False, None]), A([False, False, True])])
        o.case('null', f, [pa.nulls(2), A([1, 2])])
        o.case('nulls', f, [pa.nulls(2), pa.nulls(2)])


def conditional_cases(o):
    cond = A([True, False, None, True, False])
    lists = A([[1], [], None, [2, 3], [4]])
    data = {
        'int8': (A([1, 2, None, 4, 5], pa.int8()), A([-1, None, -3, -4, -5], pa.int8())),
        'float': (A([1.5, NAN, None, 4.0, 5.0]), A([-1.0, None, -3.0, -0.0, -5.0])),
        'bool': (A([True, None, False, True, False]), A([False, False, True, None, True])),
        'string': (A(['a', 'bb', None, '', 'é']), A(['x', None, 'z', 'w', 'v'])),
        'large_string': (A(['a', 'bb', None, '', 'é'], pa.large_string()), A(['x', None, 'z', 'w', 'v'], pa.large_string())),
        'binary_view': (A([b'a', b'b' * 20, None, b'', b'c'], pa.binary_view()), A([b'x' * 15, None, b'z', b'w', b'v'], pa.binary_view())),
        'fixed': (A([b'ab', b'cd', None, b'ef', b'gh'], pa.binary(2)), A([b'zz', None, b'yy', b'xx', b'ww'], pa.binary(2))),
        'decimal': (dec(['1.5', None, '2', '3', '4'], pa.decimal128(5, 2)), dec(['-1', '-2', '-3', None, '-5'], pa.decimal128(5, 2))),
        'decimal256': (dec(['1.5', None, '2', '3', '4'], pa.decimal256(45, 2)), dec(['-1', '-2', '-3', None, '-5'], pa.decimal256(45, 2))),
        'date': (A([1, 2, None, 4, 5], pa.date32()), A([10, None, 30, 40, 50], pa.date32())),
        'timestamp': (A([1, 2, None, 4, 5], pa.timestamp('ms', 'UTC')), A([10, None, 30, 40, 50], pa.timestamp('ms', 'UTC'))),
        'interval': (A([(1, 2, 3), None, (4, 5, 6), (0, 0, 0), (7, 8, 9)], pa.month_day_nano_interval()), A([None, (1, 1, 1), (2, 2, 2), (3, 3, 3), None], pa.month_day_nano_interval())),
        'list': (lists, A([None, [9], [8, 7], [], [6]])),
        'large_list': (lists.cast(pa.large_list(pa.int64())), A([None, [9], [8, 7], [], [6]], pa.large_list(pa.int64()))),
        'list_view': (A([[1], [], None, [2, 3], [4]], pa.list_view(pa.int64())), A([None, [9], [8, 7], [], [6]], pa.list_view(pa.int64()))),
        'fixed_list': (A([[1, 2], None, [3, 4], [5, None], [7, 8]], pa.list_(pa.int64(), 2)), A([[9, 9], [8, 8], None, [7, 7], [6, 6]], pa.list_(pa.int64(), 2))),
        'struct': (A([{'a': 1, 'b': 'x'}, None, {'a': None, 'b': 'y'}, {'a': 3, 'b': None}, {'a': 4, 'b': 'z'}]),
                   A([{'a': 9, 'b': 'q'}, {'a': 8, 'b': None}, None, {'a': 7, 'b': 'r'}, {'a': 6, 'b': 's'}])),
        'map': (A([[(1, 'a')], None, [], [(2, 'b'), (3, None)], [(4, 'c')]], pa.map_(pa.int64(), pa.string())),
                A([[(9, 'z')], [(8, 'y')], None, [], [(7, 'x')]], pa.map_(pa.int64(), pa.string()))),
        'dictionary': (A(['a', 'b', None, 'a', 'c']).dictionary_encode(), A(['c', None, 'd', 'a', 'e']).dictionary_encode()),
        'sparse_union': (pa.UnionArray.from_sparse(A([0, 1, 0, 1, 0], pa.int8()), [A([1, 2, 3, 4, 5]), A(['a', 'b', 'c', 'd', 'e'])]),
                         pa.UnionArray.from_sparse(A([1, 1, 0, 0, 1], pa.int8()), [A([10, 20, 30, 40, 50]), A(['v', 'w', 'x', 'y', 'z'])])),
        'dense_union': (pa.UnionArray.from_dense(A([0, 1, 0, 1, 0], pa.int8()), A([0, 0, 1, 1, 2], pa.int32()), [A([1, 3, 5]), A(['b', 'd'])]),
                        pa.UnionArray.from_dense(A([1, 1, 0, 0, 1], pa.int8()), A([0, 1, 0, 1, 2], pa.int32()), [A([30, 40]), A(['v', 'w', 'z'])])),
        'null': (pa.nulls(5), pa.nulls(5)),
        'ree': (pc.run_end_encode(A([1, 1, 2, 2, 3])), pc.run_end_encode(A([4, 4, 4, 5, 5]))),
        'extension': (A([b'0123456789abcdef', None, b'f' * 16, b'0' * 16, b'1' * 16], pa.uuid()), A([b'a' * 16, b'b' * 16, None, b'c' * 16, b'd' * 16], pa.uuid())),
    }
    for name, (x, y) in data.items():
        o.case(name, 'if_else', [cond, x, y])
        o.case(f'{name}.scalarLeft', 'if_else', [cond, x[0], y])
        o.case(f'{name}.scalarRight', 'if_else', [cond, x, y[3]])
        o.case(f'{name}.scalarCond', 'if_else', [S(True), x, y])
        o.case(f'{name}.nullCond', 'if_else', [S(None, pa.bool_()), x, y])
        o.case(f'{name}.allScalar', 'if_else', [S(False), x[0], y[0]])
        o.case(f'{name}.slice', 'if_else', [cond[1:], x[1:], y[:4]])
        o.case(name, 'coalesce', [x, y])
        o.case(f'{name}.scalar', 'coalesce', [x, y[0]])
        o.case(f'{name}.three', 'coalesce', [x, pa.nulls(5, x.type), y])
        o.case(name, 'choose', [A([0, 1, None, 1, 0], pa.int8()), x, y])
        o.case(f'{name}.scalars', 'choose', [A([0, 1, None, 1, 0]), x[0], y[1]])
        conds = pa.StructArray.from_arrays([A([True, False, None, False, False]), A([False, True, True, None, False])], names=['a', 'b'])
        o.case(name, 'case_when', [conds, x, y])
        o.case(f'{name}.else', 'case_when', [conds, x, y, x])
        o.case(f'{name}.scalars', 'case_when', [conds, x[0], y[1]])
        o.case(name, 'replace_with_mask', [x, A([False, True, None, True, False]), y[:2]])
        o.case(f'{name}.scalar', 'replace_with_mask', [x, A([False, True, None, True, False]), y[:1]])
        o.case(name, 'fill_null_forward', [x])
        o.case(name, 'fill_null_backward', [x])
    x, y = data['int8']
    for c in (cond, pa.chunked_array([cond[:2], cond[2:]])):
        o.case(f'chunked.{type(c).__name__}', 'if_else', [c, pa.chunked_array([x[:3], x[3:]]), y])
    o.case('mixed', 'if_else', [cond, x, A([1, 2, 3, 4, 5], pa.int64())])
    o.case('mixed.float', 'if_else', [cond, x, A([1, 2, 3, 4, 5], pa.float32())])
    o.case('mixed.uint', 'if_else', [cond, x, A([1, 2, 3, 4, 5], pa.uint8())])
    o.case('mixed.string', 'if_else', [cond, x, A(['a'] * 5)])
    o.case('mixed.strings', 'if_else', [cond, A(['a'] * 5), A(['a'] * 5, pa.large_string())])
    o.case('mixed.decimal', 'if_else', [cond, data['decimal'][0], dec(['1'] * 5, pa.decimal128(7, 4))])
    o.case('mixed.decimalInt', 'if_else', [cond, data['decimal'][0], A([1] * 5)])
    o.case('mixed.timestamp', 'if_else', [cond, A([1] * 5, pa.timestamp('s')), A([1] * 5, pa.timestamp('ms'))])
    o.case('mixed.dictionary', 'if_else', [cond, data['dictionary'][0], A(['q'] * 5)])
    o.case('mixed.dictionaryIndex', 'if_else', [cond, data['dictionary'][0], A(['q'] * 5).dictionary_encode().cast(pa.dictionary(pa.int8(), pa.string()))])
    o.case('mixed.list', 'if_else', [cond, lists, A([[1.5]] * 5)])
    o.case('mixed.struct', 'if_else', [cond, data['struct'][0], A([{'a': 1}] * 5)])
    o.case('hostScalars', 'if_else', [cond, S(1), S(2.5)])
    o.case('mismatch', 'if_else', [cond, x[:2], y])
    o.case('notBool', 'if_else', [A([1, 0]), A([1, 2]), A([3, 4])])
    o.case('arity', 'if_else', [cond, x])
    o.case('empty', 'if_else', [cond[:0], x[:0], y[:0]])
    o.case('nested', 'coalesce', [pa.chunked_array([x[:2], x[2:]]), S(7, pa.int8())])
    o.case('mixed', 'coalesce', [x, A([1, 2, 3, 4, 5], pa.int64())])
    o.case('mixed.decimal', 'coalesce', [data['decimal'][0], A([1.5] * 5)])
    o.case('scalars', 'coalesce', [S(None, pa.int64()), S(None, pa.int64()), S(3)])
    o.case('none', 'coalesce', [])
    o.case('float.nan', 'coalesce', [A([NAN, None]), A([1.0, 2.0])])
    o.case('mismatch', 'coalesce', [x, A(['a'] * 5)])
    o.case('index.out', 'choose', [A([0, 2]), x[:2], y[:2]])
    o.case('index.negative', 'choose', [A([0, -1]), x[:2], y[:2]])
    o.case('index.float', 'choose', [A([0.0, 1.0]), x[:2], y[:2]])
    o.case('index.uint', 'choose', [A([0, 1], pa.uint64()), x[:2], y[:2]])
    o.case('index.null', 'choose', [pa.nulls(2, pa.int64()), x[:2], y[:2]])
    o.case('index.scalar', 'choose', [S(1), x, y])
    o.case('index.chunked', 'choose', [pa.chunked_array([[0], [1, 1, 0, 0]]), x, y])
    o.case('mixed', 'choose', [A([0, 1]), A([1, 2], pa.int8()), A([3.5, 4.5])])
    o.case('only', 'choose', [A([0, 1])])
    conds = pa.StructArray.from_arrays([A([True, False, None]), A([False, True, True])], names=['a', 'b'])
    nullconds = pa.StructArray.from_arrays([A([True, False, True]), A([False, True, True])], names=['a', 'b'], mask=A([False, True, False]))
    o.case('structNull', 'case_when', [nullconds, A([1, 2, 3]), A([4, 5, 6]), A([7, 8, 9])])
    o.case('scalarCond', 'case_when', [conds[1], A([1, 2, 3]), A([4, 5, 6])])
    o.case('scalarAll', 'case_when', [conds[1], S(1), S(2)])
    o.case('noCases', 'case_when', [conds])
    o.case('notStruct', 'case_when', [A([True]), A([1])])
    o.case('tooFew', 'case_when', [conds, A([1, 2, 3])])
    o.case('tooMany', 'case_when', [conds, A([1, 2, 3]), A([1, 2, 3]), A([1, 2, 3]), A([1, 2, 3])])
    o.case('notBool', 'case_when', [pa.StructArray.from_arrays([A([1, 0, 1])], names=['a']), A([1, 2, 3])])
    o.case('mixed', 'case_when', [conds, A([1, 2, 3], pa.int8()), A([1.5, 2.5, 3.5])])
    o.case('chunked', 'case_when', [pa.chunked_array([conds[:1], conds[1:]]), A([1, 2, 3]), A([4, 5, 6])])
    o.case('chunked.values', 'case_when', [conds, pa.chunked_array([[1], [2, 3]]), A([4, 5, 6])])
    o.case('mismatch', 'replace_with_mask', [x, A([True, True]), y])
    o.case('tooFew', 'replace_with_mask', [x, A([True] * 5), y[:2]])
    o.case('tooMany', 'replace_with_mask', [x, A([True, False] * 2 + [False]), y])
    o.case('scalarMask', 'replace_with_mask', [x, S(True), y])
    o.case('scalarMaskNull', 'replace_with_mask', [x, S(None, pa.bool_()), y])
    o.case('scalarMaskFalse', 'replace_with_mask', [x, S(False), y[:0]])
    o.case('scalarReplacement', 'replace_with_mask', [x, A([True, False, True, None, False]), S(9, pa.int8())])
    o.case('typeMismatch', 'replace_with_mask', [x, A([True] * 5), A([1, 2, 3, 4, 5])])
    o.case('chunked', 'replace_with_mask', [pa.chunked_array([x[:2], x[2:]]), A([True, False, True, None, True]), y[:3]])
    o.case('chunkedMask', 'replace_with_mask', [x, pa.chunked_array([[True], [False, True, None, True]]), y[:3]])
    o.case('notBool', 'replace_with_mask', [x, A([1] * 5), y])
    o.case('slice', 'replace_with_mask', [x[1:], A([True, False, True, None, True])[1:], y[2:]])
    for f in ('fill_null_forward', 'fill_null_backward'):
        o.case('leading', f, [A([None, None, 1, None, 2, None, None])])
        o.case('chunked', f, [pa.chunked_array([[None, 1], [None], [], [None, 2, None]])])
        o.case('scalar', f, [S(1)])
        o.case('empty', f, [A([], pa.int8())])
        o.case('slice', f, [A([1, None, None, 2, None, 3])[1:5]])
        o.case('nan', f, [A([NAN, None, 1.0, None])])


def set_lookup_cases(o):
    values = {
        'int64': (A([1, 2, None, 3, 2, 5]), A([2, None, 4, 2])),
        'int8': (A([1, 2, None, 3], pa.int8()), A([2, 3], pa.int8())),
        'uint64': (A([2**64 - 1, 0, None], pa.uint64()), A([2**64 - 1], pa.uint64())),
        'float': (A([0.0, -0.0, NAN, None, 1.5]), A([-0.0, NAN, None])),
        'float32': (A([0.5, NAN, None], pa.float32()), A([NAN, 0.5], pa.float32())),
        'bool': (A([True, False, None]), A([False])),
        'string': (A(['a', 'b', None, 'é', '']), A(['é', '', None, 'é'])),
        'large_string': (A(['a', 'b', None], pa.large_string()), A(['b'], pa.large_string())),
        'string_view': (A(['a', 'b' * 20, None], pa.string_view()), A(['b' * 20], pa.string_view())),
        'binary': (A([b'a', b'\xff', None]), A([b'\xff'])),
        'fixed': (A([b'ab', b'cd', None], pa.binary(2)), A([b'cd'], pa.binary(2))),
        'decimal': (dec(['1.5', '2.25', None], pa.decimal128(5, 2)), dec(['2.25'], pa.decimal128(5, 2))),
        'decimal256': (dec(['1.5', '2.25', None], pa.decimal256(45, 2)), dec(['2.25'], pa.decimal256(45, 2))),
        'date': (A([1, 2, None], pa.date32()), A([2], pa.date32())),
        'timestamp': (A([1, 2, None], pa.timestamp('ms', 'UTC')), A([2], pa.timestamp('ms', 'UTC'))),
        'duration': (A([1, 2, None], pa.duration('s')), A([2], pa.duration('s'))),
        'time': (A([1, 2, None], pa.time64('us')), A([2], pa.time64('us'))),
        'interval': (A([(1, 2, 3), None], pa.month_day_nano_interval()), A([(1, 2, 3)], pa.month_day_nano_interval())),
        'null': (pa.nulls(3), pa.nulls(1)),
        'nullEmpty': (pa.nulls(3), pa.nulls(0)),
        'dictionary': (A(['a', 'b', None, 'a']).dictionary_encode(), A(['a', None])),
        'dictionarySet': (A(['a', 'b', None]), A(['a', None]).dictionary_encode()),
        'list': (A([[1], [2, 3], None, []]), A([[2, 3], []])),
        'struct': (A([{'a': 1}, {'a': 2}, None]), A([{'a': 2}])),
        'extension': (A([b'0' * 16, None], pa.uuid()), A([b'0' * 16], pa.uuid())),
        'int.float': (A([1, 2, None]), A([2.0, 3.5])),
        'int.uint': (A([1, -1, None]), A([1, 2], pa.uint8())),
        'int.int8': (A([1, 300, None]), A([1, 44], pa.int8())),
        'int8.int64': (A([1, 2, None], pa.int8()), A([2, 300])),
        'string.binary': (A(['a', 'b']), A([b'a'])),
        'string.int': (A(['a', 'b']), A([1])),
        'string.large': (A(['a', 'b']), A(['a'], pa.large_string())),
        'timestamp.units': (A([1000, 2], pa.timestamp('ms')), A([1], pa.timestamp('s'))),
        'decimal.scales': (dec(['1.5', '2.25'], pa.decimal128(5, 2)), dec(['1.5'], pa.decimal128(5, 1))),
        'chunkedSet': (A([1, 2, 3]), pa.chunked_array([[1], [3]])),
        'chunked': (pa.chunked_array([[1, 2], [None, 3]]), A([2, None])),
        'scalar': (S(2), A([2, 1])),
        'scalarNull': (S(None, pa.int64()), A([2, None])),
        'emptySet': (A([1, None]), A([], pa.int64())),
        'empty': (A([], pa.int64()), A([1])),
        'slice': (A([0, 1, 2, None, 3])[1:4], A([0, 9, 2, 3])[1:3]),
    }
    for name, (x, s) in values.items():
        for f in ('is_in', 'index_in'):
            for skip in (False, True):
                o.case(f'{name}.skip{skip}', f, [x], ('SetLookupOptions', {'value_set': s, 'skip_nulls': skip}))
            if not isinstance(s, pa.ChunkedArray) and not isinstance(x, pa.Scalar):
                o.case(name, f + '_meta_binary', [x, s])
    o.case('noOptions', 'is_in', [A([1])])
    # The set is cast to the input's type, or else the input to the set's.
    mixed = {
        'int64': A([1, 2, None]), 'int8': A([1, 2], pa.int8()), 'uint64': A([1, 2], pa.uint64()),
        'double': A([1.0, 2.5]), 'letters': A(['1', 'x']), 'digits': A(['1', '2']),
        'large_string': A(['1', '2'], pa.large_string()), 'binary': A([b'1', b'2']), 'bool': A([True, False]),
        'date32': A([1, 2], pa.date32()), 'seconds': A([86400, 1], pa.timestamp('s')),
        'millis': A([86400000, 1], pa.timestamp('ms')), 'time32': A([1, 2], pa.time32('s')),
        'duration': A([1, 2], pa.duration('s')), 'decimal': A([1, 2]).cast(pa.decimal128(21, 1)),
        'fixed': A([b'1', b'2'], pa.binary(1)), 'null': pa.nulls(2),
    }
    for left, x in mixed.items():
        for right, s in mixed.items():
            if left != right:
                o.case(f'mixed.{left}.{right}', 'is_in', [x], ('SetLookupOptions', {'value_set': s}))
    for f in ('and', 'or', 'xor', 'and_not', 'and_kleene', 'or_kleene', 'and_not_kleene'):
        o.case('null', f, [A([True, None]), S(None)])
        o.case('nulls', f, [pa.nulls(2), A([True, None])])
    o.case('scalarSet', 'is_in_meta_binary', [A([1]), S(1)])
    o.case('chunkedSet', 'index_in_meta_binary', [A([1]), pa.chunked_array([[1]])])
    o.case('duplicates', 'index_in', [A([1, 2, 3])], ('SetLookupOptions', {'value_set': A([3, 1, 3, 2, 1])}))


def cast_cases(o):
    for name, x, t, safe in (
        ('int.int8', A([1, 300, None]), pa.int8(), True),
        ('int.int8.unsafe', A([1, 300, None]), pa.int8(), False),
        ('float.int', A([1.5, 2.0, None]), pa.int32(), True),
        ('float.int.unsafe', A([1.5, 2.0, None]), pa.int32(), False),
        ('string.int', A(['1', 'x']), pa.int64(), True),
        ('int.string', A([1, None]), pa.string(), True),
        ('chunked', pa.chunked_array([[1], [2, None]]), pa.float32(), True),
        ('scalar', S(5), pa.string(), True),
        ('dictionary', A(['a', 'b', 'a']), pa.dictionary(pa.int8(), pa.string()), True),
        ('list', A([[1, 2], None]), pa.list_(pa.float64()), True),
        ('timestamp', A([1500], pa.timestamp('ms')), pa.timestamp('s'), True),
        ('timestamp.unsafe', A([1500], pa.timestamp('ms')), pa.timestamp('s'), False),
        ('none', A([1]), pa.struct([('a', pa.int8())]), True),
    ):
        kw = {'target_type': t}
        if not safe:
            kw.update(allow_int_overflow=True, allow_time_truncate=True, allow_time_overflow=True,
                      allow_decimal_truncate=True, allow_float_truncate=True, allow_invalid_utf8=True)
        o.case(name, 'cast', [x], ('CastOptions', kw))
    for flag in ('allow_int_overflow', 'allow_float_truncate', 'allow_time_truncate', 'allow_decimal_truncate'):
        for x, t in ((A([300, 1]), pa.uint8()), (A([1.5]), pa.int8()), (A([1500], pa.timestamp('ms')), pa.timestamp('s')),
                     (dec(['1.25'], pa.decimal128(5, 2)), pa.decimal128(5, 1))):
            o.case(f'{flag}.{t}', 'cast', [x], ('CastOptions', {'target_type': t, flag: True}))
    o.case('noTarget', 'cast', [A([1])], ('CastOptions', {}))
    o.case('noOptions', 'cast', [A([1])])


def main():
    o = Oracle()
    unary_math_cases(o)
    rounding_cases(o)
    binary_cases(o)
    predicate_cases(o)
    element_wise_cases(o)
    conditional_cases(o)
    set_lookup_cases(o)
    cast_cases(o)
    table = TypeTable()
    type_rows(table)
    write(OUT, table.document(BINARY), o.cases)


if __name__ == '__main__':
    main()
