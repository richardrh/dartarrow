#!/usr/bin/env python3
"""PyArrow 26 oracle for the semantics slice: construction coercions,
type inference, the cast matrix, time zones and error classes.

Every expected value is produced by PyArrow; Dart never participates. Each
case carries a host-neutral `input` (tagged JSON the Dart test replays) and
the PyArrow `expected` result: `{"ok": <normalized>}` or
`{"error": "<Dart class>"}`. Cast cases run with `safe=True`; `unsafe` holds
the `safe=False` result when it differs (absent means identical).

Run: .venv/bin/python tool/conformance/oracle_semantics.py
"""
import argparse
import datetime as dt
import json
import math
import struct
import sys
from decimal import Decimal
from pathlib import Path

import pyarrow as pa

sys.path.insert(0, str(Path(__file__).resolve().parent))
from generate_fixtures import descriptor as _descriptor  # noqa: E402


def _strip(d):
    if isinstance(d, list):
        return [_strip(x) for x in d]
    if isinstance(d, dict):
        return {k: _strip(v) for k, v in d.items() if not (k == 'metadata' and v == {})}
    return d


def descriptor(t):
    """Datatype descriptor without empty field metadata (absent in Dart)."""
    return _strip(_descriptor(t))

UTC = dt.timezone.utc
D = Decimal


# ---------------------------------------------------------------- encoding

class Pairs(list):
    """Map entries: Python list of tuples, Dart list of records."""


def tag(v):
    if v is None or isinstance(v, (bool, str)):
        return v
    if isinstance(v, int):
        return v if abs(v) < 2**53 else {'int': str(v)}
    if isinstance(v, float):
        return {'float': struct.pack('>d', v).hex()}
    if isinstance(v, bytes):
        return {'bytes': v.hex()}
    if isinstance(v, Decimal):
        return {'decimal': str(v)}
    if isinstance(v, dt.datetime):
        assert v.tzinfo is UTC, 'Dart DateTime cases must be UTC instants'
        return {'datetime': v.isoformat()}
    if isinstance(v, dt.timedelta):
        return {'duration': v // dt.timedelta(microseconds=1)}
    if isinstance(v, pa.MonthDayNano):
        return {'interval': [v.months, v.days, v.nanoseconds]}
    if isinstance(v, Pairs):
        return {'pairs': [[tag(k), tag(x)] for k, x in v]}
    if isinstance(v, list):
        return [tag(x) for x in v]
    if isinstance(v, dict):
        return {'struct': [[k, tag(x)] for k, x in v.items()]}
    raise TypeError(type(v))


def pyvalue(v):
    if isinstance(v, Pairs):
        return [(pyvalue(k), pyvalue(x)) for k, x in v]
    if isinstance(v, list):
        return [pyvalue(x) for x in v]
    if isinstance(v, dict):
        return {k: pyvalue(x) for k, x in v.items()}
    return v


def unscaled(d, scale):
    sign, digits, exp = d.as_tuple()
    n = int(''.join(map(str, digits)) or '0') * 10 ** (exp + scale) if exp + scale >= 0 else None
    if n is None:
        n = int(''.join(map(str, digits)) or '0') // 10 ** -(exp + scale)
    return -n if sign else n


def norm(s):
    if not s.is_valid:
        return None
    t = s.type
    if pa.types.is_dictionary(t) or pa.types.is_run_end_encoded(t):
        return norm(s.value)
    if pa.types.is_boolean(t):
        return s.as_py()
    if pa.types.is_integer(t):
        return str(s.as_py())
    if pa.types.is_floating(t):
        v = s.as_py()
        return 'nan' if math.isnan(v) else struct.pack('>d', v).hex()
    if pa.types.is_decimal(t):
        return str(unscaled(s.as_py(), t.scale))
    if pa.types.is_string(t) or pa.types.is_large_string(t) or pa.types.is_string_view(t):
        return s.as_py()
    if (pa.types.is_binary(t) or pa.types.is_large_binary(t) or pa.types.is_binary_view(t)
            or pa.types.is_fixed_size_binary(t)):
        return s.as_py().hex()
    if pa.types.is_temporal(t) and not pa.types.is_interval(t):
        width = pa.int32() if pa.types.is_date32(t) or pa.types.is_time32(t) else pa.int64()
        return str(pa.array([s], t).view(width)[0].as_py())
    if pa.types.is_interval(t):
        v = s.as_py()
        return [v.months, v.days, str(v.nanoseconds)]
    if pa.types.is_map(t):
        return [[norm(e['key']), norm(e['value'])] for e in s.values]
    if (pa.types.is_list(t) or pa.types.is_large_list(t) or pa.types.is_fixed_size_list(t)
            or pa.types.is_list_view(t) or pa.types.is_large_list_view(t)):
        return [norm(x) for x in s.values]
    if pa.types.is_struct(t):
        return [[t.field(i).name, norm(s[i])] for i in range(t.num_fields)]
    raise TypeError(t)


def out_array(a):
    if isinstance(a, pa.ChunkedArray):
        return {'type': descriptor(a.type), 'chunks': [len(c) for c in a.chunks],
                'values': [norm(a[i]) for i in range(len(a))]}
    return {'type': descriptor(a.type), 'values': [norm(a[i]) for i in range(len(a))]}


def error_class(e):
    if isinstance(e, pa.ArrowNotImplementedError):
        return 'ArrowNotImplementedError'
    if isinstance(e, (pa.ArrowTypeError, TypeError)):
        return 'ArrowTypeError'
    if isinstance(e, IndexError):
        return 'RangeError'
    if isinstance(e, KeyError):
        return 'ArgumentError'
    if isinstance(e, (pa.ArrowInvalid, ValueError, OverflowError)):
        return 'ArrowInvalid'
    raise e


def run(thunk):
    try:
        return {'ok': thunk()}
    except Exception as e:  # noqa: BLE001 - classified or re-raised
        return {'error': error_class(e)}


# ---------------------------------------------------------------- types

def ts(unit, tz=None):
    return pa.timestamp(unit, tz)


TYPES = {
    'null': pa.null(), 'bool': pa.bool_(),
    'int8': pa.int8(), 'int16': pa.int16(), 'int32': pa.int32(), 'int64': pa.int64(),
    'uint8': pa.uint8(), 'uint32': pa.uint32(), 'uint64': pa.uint64(),
    'f16': pa.float16(), 'f32': pa.float32(), 'f64': pa.float64(),
    'dec32': pa.decimal32(5, 2), 'dec64': pa.decimal64(12, 3), 'dec128': pa.decimal128(10, 2),
    'dec256': pa.decimal256(40, 2),
    'str': pa.string(), 'lstr': pa.large_string(), 'sview': pa.string_view(),
    'bin': pa.binary(), 'lbin': pa.large_binary(), 'bview': pa.binary_view(), 'fsb': pa.binary(3),
    'd32': pa.date32(), 'd64': pa.date64(),
    't32s': pa.time32('s'), 't32ms': pa.time32('ms'), 't64us': pa.time64('us'), 't64ns': pa.time64('ns'),
    'tss': ts('s'), 'tsms': ts('ms'), 'tsus': ts('us'), 'tsns': ts('ns'),
    'tsutc': ts('ns', 'UTC'), 'tsny': ts('s', 'America/New_York'), 'tsoff': ts('ms', '+05:30'),
    'durs': pa.duration('s'), 'durms': pa.duration('ms'), 'durns': pa.duration('ns'),
    'mdn': pa.month_day_nano_interval(),
    'list': pa.list_(pa.int32()), 'llist': pa.large_list(pa.int32()), 'fsl': pa.list_(pa.int32(), 2),
    'lview': pa.list_view(pa.int32()), 'llview': pa.large_list_view(pa.int32()),
    'liststr': pa.list_(pa.string()),
    'struct': pa.struct([('a', pa.int32())]), 'struct2': pa.struct([('a', pa.int64()), ('b', pa.string())]),
    'map': pa.map_(pa.string(), pa.int32()),
    'dictstr': pa.dictionary(pa.int8(), pa.string()), 'dictint': pa.dictionary(pa.int32(), pa.int64()),
    'ree': pa.run_end_encoded(pa.int32(), pa.int64()),
}

# Source samples per type key, each a list of host values for pa.array.
SAMPLES = {
    'null': [[None, None]],
    'bool': [[True, False, None]],
    'int8': [[0, 1, -1, 127, None]],
    'int16': [[0, 300, -300, None]],
    'int32': [[0, 1, -1, 100000, None], [86399, 3600]],
    'int64': [[0, 1, -1, 1577934245, None], [2**62, -2**62]],
    'uint8': [[0, 1, 255, None]],
    'uint32': [[0, 4000000000, None]],
    'uint64': [[0, 1, 2**64 - 1, None]],
    'f16': [[0.5, -1.5, None], [math.nan, math.inf, -0.0]],
    'f32': [[0.5, -1.5, 1e10, None], [math.nan, -math.inf, -0.0], [0.1, 3.4e38]],
    'f64': [[0.5, -1.5, 1e10, None], [math.nan, math.inf, -0.0], [0.1, 1e300, 5e-324], [1e16, 123456.789]],
    'dec32': [[D('1.23'), D('-0.05'), D('0.00'), None], [D('999.99')]],
    'dec64': [[D('1.234'), D('-123456789.000'), None]],
    'dec128': [[D('1.23'), D('-0.05'), D('100.00'), None], [D('99999999.99')]],
    'dec256': [[D('1.23'), D('-12345678901234567890123456789012345678.00'), None]],
    'str': [['1', '-2', '0', None], ['1.5', '-1e3', 'nan', 'inf'], ['true', 'false', 'TRUE', '1', '0'],
            ['2020-01-02', '1969-12-31'], ['2020-01-02 03:04:05', '2020-01-02T03:04:05.123456789'],
            ['abc', '', None], ['12:34:56'], ['1.23', '-4.5']],
    'lstr': [['1', '-2', None], ['abc', '2020-01-02']],
    'sview': [['1', '-2', None], ['abc', '2020-01-02', 'a much longer string value']],
    'bin': [[b'12', b'', None], [b'\xff', b'abc']],
    'lbin': [[b'12', None], [b'\xff']],
    'bview': [[b'12', None], [b'\xff', b'a much longer binary value!']],
    'fsb': [[b'abc', b'\x00\x01\x02', None], [b'123', b'\xff\xfe\xfd']],
    'd32': [[0, 18263, -1, None], [-719162]],
    'd64': [[0, 18263 * 86400000, -86400000, None]],
    't32s': [[0, 3661, 86399, None]],
    't32ms': [[0, 3661001, 86399999, None]],
    't64us': [[0, 3661000001, None]],
    't64ns': [[0, 3661000000001, 86399999999999, None]],
    'tss': [[0, 1577934245, -1, None], [-62135596800, 253402300799]],
    'tsms': [[0, 1577934245123, -1, None], [1577934245000]],
    'tsus': [[0, 1577934245123456, -1, None], [1577934245123000]],
    'tsns': [[0, 1577934245123456789, -1, None], [1577934245000000000, 1000]],
    'tsutc': [[0, 1577934245123456789, -1, None]],
    'tsny': [[1577934245, 1583650800, 1604210400, -1, None]],
    'tsoff': [[0, -1, 1577934245123, None]],
    'durs': [[0, 1, -1, 86400, None]],
    'durms': [[0, 1500, -1, None]],
    'durns': [[0, 1, -1, 1500000000, None], [1000000000]],
    'mdn': [[pa.MonthDayNano([1, 2, 3]), None]],
    'list': [[[1, 2], None, [], [None]], [[1, 2], [3, 4]]],
    'llist': [[[1, 2], None, []]],
    'fsl': [[[1, 2], None, [3, None]]],
    'lview': [[[1, 2], None, []]],
    'llview': [[[1, 2], None]],
    'liststr': [[['1', '2'], None]],
    'struct': [[{'a': 1}, None, {'a': None}]],
    'struct2': [[{'a': 1, 'b': 'x'}, None]],
    'map': [[Pairs([('a', 1)]), None, Pairs()]],
    'dictstr': [['a', 'b', 'a', None], ['1', '2']],
    'dictint': [[1, 2, 1, None], [300]],
    'ree': [[1, 1, 2, None]],
}

ZONES = ['UTC', 'America/New_York', 'Europe/London', 'Asia/Kolkata', 'Asia/Kathmandu',
         'Australia/Lord_Howe', 'America/Sao_Paulo', 'Etc/GMT+5', '+05:30', '-0800', '+00:00']
BAD_ZONES = ['Mars/Phobos', 'utc', 'Z', '+25:00', 'America/New York', '']
# Instants (seconds) around DST transitions, pre-1970 and leap days.
INSTANTS = [0, -1, -86401, 951782400, 1583650799, 1583650800, 1604210399, 1604210400,
            1616281200, 1633190400, 1711846800, 1729990800, 4102444800]
# 1900-01-01, before some zones' first standard offset (local mean time).
LMT_INSTANT = -2208988800


def cases():
    out = []

    def add(id, inp, thunk, unsafe=None):
        c = {'id': id, 'input': inp, 'expected': run(thunk)}
        if unsafe is not None:
            u = run(unsafe)
            if u != c['expected']:
                c['unsafe'] = u
        out.append(c)

    def arr_input(values, type=None, **kw):
        d = {'op': 'array', 'values': tag(values)}
        if type is not None:
            d['type'] = descriptor(type)
        d.update(kw)
        return d

    # ---- construction coercions: every target type x host kind
    hosts = {
        'int': 5, 'negInt': -3, 'bigInt': 2**70, 'uint64Max': 2**64 - 1,
        'float': 1.5, 'floatNeg': -1.7, 'floatSmallNeg': -0.5, 'floatHuge': 1e20,
        'nan': math.nan, 'inf': math.inf, 'bool': True, 'numericString': '12', 'string': 'abc',
        'bytes': b'12', 'badUtf8': b'\xff', 'decimal': D('5.00'), 'decimalFraction': D('5.5'),
        'decimalNegFraction': D('-5.5'), 'datetime': dt.datetime(2020, 1, 2, 3, 4, 5, 6, tzinfo=UTC),
        'datetimePre1970': dt.datetime(1969, 12, 31, 23, 0, 0, 1, tzinfo=UTC),
        'duration': dt.timedelta(seconds=3, microseconds=7),
        'durationNeg': dt.timedelta(microseconds=-1500),
        'interval': pa.MonthDayNano([1, 2, 3]),
        'list': [1, 2], 'struct': {'a': 1}, 'pairs': Pairs([('a', 1)]),
    }
    targets = ['null', 'bool', 'int8', 'int64', 'uint8', 'uint64', 'f16', 'f32', 'f64', 'dec128',
               'dec256', 'str', 'lstr', 'sview', 'bin', 'lbin', 'bview', 'fsb', 'd32', 'd64', 't32s',
               't64us', 't64ns', 'tss', 'tsms', 'tsus', 'tsns', 'tsutc', 'tsny', 'durs', 'durus',
               'durns', 'mdn', 'list', 'struct', 'map', 'dictstr', 'dictint']
    extra = {'durus': pa.duration('us')}
    for tn in targets:
        t = TYPES.get(tn) or extra[tn]
        for hn, h in hosts.items():
            add(f'construct.{tn}.{hn}', arr_input([h, None], t),
                lambda t=t, h=h: out_array(pa.array([pyvalue(h), None], type=t)),
                unsafe=None)
    for tn, t in [('int8', pa.int8()), ('int64', pa.int64()), ('uint8', pa.uint8()),
                  ('dec128', pa.decimal128(4, 1)), ('tss', ts('s')), ('durs', pa.duration('s'))]:
        for hn, h in [('int300', 300), ('float', 1.5), ('floatNeg', -1.7), ('float300', 300.0),
                      ('decimalFraction', D('5.55')), ('datetimeMicros', dt.datetime(2020, 1, 1, 0, 0, 0, 5, tzinfo=UTC)),
                      ('durationMicros', dt.timedelta(microseconds=-5))]:
            add(f'constructUnsafe.{tn}.{hn}', arr_input([h], t, safe=False),
                lambda t=t, h=h: out_array(pa.array([pyvalue(h)], type=t, safe=False)))
    # Float bounds near the int64/uint64 limits; exact float-to-integer truncation.
    for v in [9.2e18, 9.3e18, -9.2e18, -9.3e18, 1.8e19, 1.9e19, 0.9999999999999999, -0.9999999999999999, 4503599627370495.5]:
        for tn in ['int64', 'uint64', 'int32', 'tsns', 'd32', 'durns']:
            add(f'constructFloat.{tn}.{v!r}', arr_input([v], TYPES[tn]),
                lambda v=v, tn=tn: out_array(pa.array([v], type=TYPES[tn])))
    # Integers into floats: exactly-representable bounds.
    for v in [2**53, 2**53 + 1, -(2**53) - 1, 2**24 + 1, 2**11 + 1, 2**63 - 1]:
        for tn in ['f16', 'f32', 'f64']:
            add(f'constructIntFloat.{tn}.{v}', arr_input([v], TYPES[tn]),
                lambda v=v, tn=tn: out_array(pa.array([v], type=TYPES[tn])))
    # Time values beyond one day build but fail full validation.
    for tn, v in [('t32s', 90000), ('t32s', -3), ('t64ns', 86400 * 10**9)]:
        add(f'constructTimeRange.{tn}.{v}', arr_input([v], TYPES[tn]),
            lambda tn=tn, v=v: (pa.array([v], type=TYPES[tn]).validate(full=True), None)[1])
    # Scalars follow the array builder.
    for tn, h in [('int64', 1.5), ('f64', True), ('str', b'ab'), ('int64', D('2.5')), ('d32', 1.5),
                  ('int8', True), ('str', 1), ('tss', dt.datetime(2020, 1, 1, 0, 0, 0, 999999, tzinfo=UTC))]:
        add(f'scalar.{tn}.{tag(h)!s}', {'op': 'scalar', 'value': tag(h), 'type': descriptor(TYPES[tn])},
            lambda tn=tn, h=h: out_array(pa.array([pa.scalar(h, type=TYPES[tn])])))
    # Nested containers coerce their children too.
    for tn, t, v in [('listInt', pa.list_(pa.int64()), [[1.5, True]]), ('listInt', pa.list_(pa.int64()), [[1.5, D('2.5')]]),
                     ('structFloat', pa.struct([('a', pa.float64())]), [{'a': True}]),
                     ('mapStr', pa.map_(pa.string(), pa.string()), [Pairs([(b'k', b'v')])]),
                     ('listStr', pa.list_(pa.string()), [[b'x', None]])]:
        add(f'constructNested.{tn}.{json.dumps(tag(v))}', arr_input(v, t),
            lambda t=t, v=v: out_array(pa.array(pyvalue(v), type=t)))

    # ---- inference
    dtu = dt.datetime(2020, 1, 1, tzinfo=UTC)
    infer_cases = {
        'empty': [], 'none': [None, None], 'int': [1, None, 2], 'float': [1.5], 'nan': [math.nan],
        'intFloat': [1, 1.5], 'floatInt': [1.5, 1], 'intBool': [1, True], 'boolInt': [True, 1],
        'floatBool': [1.5, True], 'boolFloat': [True, 1.5], 'intString': [1, 'a'], 'stringInt': ['a', 1],
        'stringBytes': ['a', b'b'], 'bytesString': [b'b', 'a'], 'stringBadBytes': ['a', b'\xff'],
        'noneStringInt': [None, 'a', 1], 'boolString': [True, 'a'], 'bytesBool': [b'a', True],
        'intDatetime': [1, dtu], 'datetimeInt': [dtu, 1], 'durationInt': [dt.timedelta(1), 1],
        'intDuration': [1, dt.timedelta(1)], 'datetime': [dtu], 'duration': [dt.timedelta(1)],
        'datetimeDuration': [dtu, dt.timedelta(1)], 'durationDatetime': [dt.timedelta(1), dtu],
        'interval': [pa.MonthDayNano([1, 2, 3])], 'intInterval': [1, pa.MonthDayNano([1, 2, 3])],
        'bigInt': [2**63], 'bigIntFloat': [1.5, 2**64], 'listMixed': [[1], [1.5]], 'listEmpty': [[]],
        'listNone': [[None]], 'listList': [[1], [[1]]], 'listBytes': [[1], b'a'], 'bytesList': [b'a', [1]],
        'stringList': ['a', [1]], 'listOfStringBytes': [['a', b'b']], 'listsBytesString': [[b'a'], ['b']],
        'listBoolInt': [[True], [1]], 'listIntBool': [[1], [True]], 'listIntStringFloat': [[1, 'a', 1.5]],
        'struct': [{'a': 1}, {'b': 'x'}], 'structEmpty': [{}], 'structMixed': [{'a': 1}, {'a': 1.5}],
        'structStringBytes': [{'a': 'x'}, {'a': b'y'}], 'structInt': [{'a': 1}, 1], 'intStruct': [1, {'a': 1}],
        'structBoolInt': [{'a': True}, {'a': 1}], 'nested': [[{'a': [1]}]], 'structList': [{'a': [1]}, {'a': [None]}],
        'decimal': [D('5.00')], 'decimalSmall': [D('0.01')], 'decimalZero': [D('0')], 'decimalZeroScale': [D('0.000')],
        'decimalNeg': [D('-5')], 'decimalExp': [D('1E+3')], 'decimalTiny': [D('1E-10')], 'decimalMix': [D('1.5'), D('123.456')],
        'decimalExpMix': [D('1E+3'), D('0.1')], 'decimalNegExp': [D('1.5'), D('-1E+5')], 'decimal38': [D('9' * 38)],
        'decimal40': [D('1' * 40)], 'decimal39Fraction': [D('1.' + '1' * 38)], 'decimalInt': [D('1.5'), 1],
        'intDecimal': [1, D('1.5')], 'decimalBigInt': [D('1.5'), 1000], 'decimalFloat': [D('1.5'), 1.5],
        'floatDecimal': [1.5, D('1.5')], 'decimalList': [D(1), [1]], 'decimalFractionInt': [D('0.5'), 5],
        'decimal77': [D('1' * 77)],
    }
    for name, values in infer_cases.items():
        add(f'inferType.{name}', {'op': 'infer', 'values': tag(values)},
            lambda v=values: {'type': descriptor(pa.infer_type(pyvalue(v)))})
        add(f'inferArray.{name}', arr_input(values),
            lambda v=values: out_array(pa.array(pyvalue(v))))
    for name, values in [('int8', [pa.scalar(1, pa.int8()), None]),
                         ('int8Null', [pa.scalar(1, pa.int8()), pa.scalar(None, pa.int8())]),
                         ('mixedTypes', [pa.scalar(1, pa.int8()), pa.scalar(2, pa.int16())]),
                         ('scalarNative', [pa.scalar(1), 2]), ('nativeScalar', [2, pa.scalar(1)])]:
        inp = [None if v is None else ({'scalar': tag(v.as_py()), 'type': descriptor(v.type)} if isinstance(v, pa.Scalar) else tag(v)) for v in values]
        add(f'inferType.scalars.{name}', {'op': 'infer', 'values': inp},
            lambda v=values: {'type': descriptor(pa.infer_type(v))})
        add(f'inferArray.scalars.{name}', {'op': 'array', 'values': inp},
            lambda v=values: out_array(pa.array(v)))

    # ---- tabular from row lists
    for name, rows, schema in [('emptyDicts', [{}, {}], None), ('empty', [], None),
                               ('emptyThenKey', [{}, {'a': 1}], None), ('keys', [{'a': 1}, {'b': 'x'}], None),
                               ('emptyDictsSchema', [{}, {}], pa.schema([('a', pa.int64())]))]:
        for kind, cls in [('table', pa.Table), ('batch', pa.RecordBatch)]:
            inp = {'op': 'fromList', 'kind': kind, 'rows': tag(rows)}
            if schema is not None:
                inp['schema'] = [[f.name, descriptor(f.type)] for f in schema]

            def tabular(rows=rows, schema=schema, cls=cls):
                t = cls.from_pylist(rows, schema=schema)
                return {'numRows': t.num_rows, 'columns': [[f.name, out_array(c)] for f, c in zip(t.schema, t.columns)]}
            add(f'fromList.{kind}.{name}', inp, tabular)

    # ---- cast matrix
    targets = list(TYPES)
    for sn, samples in SAMPLES.items():
        st = TYPES[sn]
        for si, values in enumerate(samples):
            src = arr_input(values, st)
            for tn in targets:
                t = TYPES[tn]
                add(f'cast.{sn}.{si}.{tn}', {'op': 'cast', 'source': src, 'type': descriptor(t)},
                    lambda v=values, st=st, t=t: out_array(pa.array(pyvalue(v), type=st).cast(t, safe=True)),
                    unsafe=lambda v=values, st=st, t=t: out_array(pa.array(pyvalue(v), type=st).cast(t, safe=False)))
    # Sliced and chunked sources.
    for sn, tn in [('int32', 'str'), ('str', 'int64'), ('list', 'llist'), ('struct', 'struct2'), ('tsny', 'str'), ('dictstr', 'str')]:
        values = SAMPLES[sn][0]
        src = {'op': 'slice', 'source': arr_input(values, TYPES[sn]), 'offset': 1, 'length': len(values) - 1}
        add(f'castSlice.{sn}.{tn}', {'op': 'cast', 'source': src, 'type': descriptor(TYPES[tn])},
            lambda v=values, s=TYPES[sn], t=TYPES[tn]: out_array(pa.array(pyvalue(v), type=s).slice(1).cast(t)),
            unsafe=lambda v=values, s=TYPES[sn], t=TYPES[tn]: out_array(pa.array(pyvalue(v), type=s).slice(1).cast(t, safe=False)))
    add('castChunked.int32.str', {'op': 'cast', 'source': {'op': 'chunked', 'chunks': [arr_input([1, None], pa.int32()), arr_input([], pa.int32()), arr_input([3], pa.int32())]}, 'type': descriptor(pa.string())},
        lambda: out_array(pa.chunked_array([pa.array([1, None], pa.int32()), pa.array([], pa.int32()), pa.array([3], pa.int32())]).cast(pa.string())))
    # Struct field selection, reordering and introduction; fixed-size list sizes.
    for name, values, st, t in [
        ('introduce', [{'a': 1}, None], pa.struct([('a', pa.int64())]), pa.struct([('b', pa.int64())])),
        ('subset', [{'a': 1, 'b': 2}], pa.struct([('a', pa.int64()), ('b', pa.int64())]), pa.struct([('b', pa.int64())])),
        ('reorder', [{'a': 1, 'b': 2}], pa.struct([('a', pa.int64()), ('b', pa.int64())]), pa.struct([('b', pa.int64()), ('a', pa.int64())])),
        ('addField', [{'a': 1}], pa.struct([('a', pa.int64())]), pa.struct([('a', pa.int64()), ('c', pa.string())])),
        ('nonNullableIntroduce', [{'a': 1}], pa.struct([('a', pa.int64())]), pa.struct([pa.field('b', pa.int64(), nullable=False)])),
        ('dupNames', [{'a': 1}], pa.struct([('a', pa.int64())]), pa.struct([('a', pa.int64()), ('a', pa.int8())])),
        ('fslSize', [[1, 2]], pa.list_(pa.int8(), 2), pa.list_(pa.int8(), 3)),
        ('listToFsl', [[1, 2], [3]], pa.list_(pa.int64()), pa.list_(pa.int64(), 2)),
        ('listToFslOk', [[1, 2], None], pa.list_(pa.int64()), pa.list_(pa.int64(), 2)),
        ('fslToList', [[1, 2], None], pa.list_(pa.int64(), 2), pa.list_(pa.string())),
        ('mapToList', [Pairs([('a', 1)])], pa.map_(pa.string(), pa.int64()), pa.list_(pa.struct([('key', pa.string()), ('value', pa.int64())]))),
        ('mapRename', [Pairs([('a', 1)])], pa.map_(pa.string(), pa.int64()), pa.map_(pa.large_string(), pa.float64())),
        ('listNamedChild', [[1]], pa.list_(pa.int64()), pa.list_(pa.field('x', pa.int64()))),
        ('dictToDict', ['a', 'b'], pa.dictionary(pa.int8(), pa.string()), pa.dictionary(pa.int32(), pa.large_string())),
        ('intToDict', [1, 2, 1], pa.int64(), pa.dictionary(pa.int8(), pa.int64())),
        ('strToDict', ['a', 'b', 'a', None], pa.string(), pa.dictionary(pa.int8(), pa.string())),
        ('reeToRee', [1, 1, 2], pa.run_end_encoded(pa.int32(), pa.int64()), pa.run_end_encoded(pa.int64(), pa.float64())),
    ]:
        add(f'castShape.{name}', {'op': 'cast', 'source': arr_input(values, st), 'type': descriptor(t)},
            lambda v=values, st=st, t=t: out_array(pa.array(pyvalue(v), type=st).cast(t)),
            unsafe=lambda v=values, st=st, t=t: out_array(pa.array(pyvalue(v), type=st).cast(t, safe=False)))

    # ---- string parsing variants (each value alone so errors stay isolated)
    ts_texts = ['2020-01-02', '2020-01-02 03:04', '2020-01-02T03:04', '2020-01-02T03:04:05', '2020-01-02 03:04:05.1',
                '2020-01-02 03:04:05.123456789', '2020-01-02 03:04:05.1234567891', '2020-01-02T03:04:05Z',
                '2020-01-02T03:04:05.5Z', '2020-01-02T03:04:05+01:00', '2020-01-02T03:04:05+0100',
                '2020-01-02T03:04:05-05', '2020-01-02T03:04:05 +01:00', '2020-01-02 03', '2020-01-02T03Z',
                ' 2020-01-02', '2020-1-2', '1969-12-31 23:59:59', '1900-02-28T12:00:00', '2020-01-02T24:00:00',
                '2020-02-30', '2020-02-29', '2021-02-29', '10000-01-01', '0001-01-01', '2020-01-02T03:04:60',
                '2020-01-02t03:04:05', '20200102', '2020-01-02T03:04:05.', '2020-01-02T03:04:05,5',
                '2262-04-11T23:47:16.854775808', '1677-09-21T00:12:43.145224191']
    for text in ts_texts:
        for tn, t in [('tss', ts('s')), ('tsms', ts('ms')), ('tsns', ts('ns')), ('tsutc', ts('s', 'UTC')),
                      ('tsny', ts('us', 'America/New_York')), ('d32', pa.date32()), ('d64', pa.date64())]:
            add(f'parse.{tn}.{text}', {'op': 'cast', 'source': arr_input([text], pa.string()), 'type': descriptor(t)},
                lambda text=text, t=t: out_array(pa.array([text]).cast(t)),
                unsafe=lambda text=text, t=t: out_array(pa.array([text]).cast(t, safe=False)))
    for text in ['true', 'false', 'TRUE', 'True', 'tRuE', 'FALSE', '1', '0', 't', 'f', 'yes', 'no', '', ' true', '2', '-1', '1.0']:
        add(f'parse.bool.{text}', {'op': 'cast', 'source': arr_input([text], pa.string()), 'type': descriptor(pa.bool_())},
            lambda text=text: out_array(pa.array([text]).cast(pa.bool_())))

    # ---- time zones: timestamp -> string/date/time/naive/other zone
    zone_targets = [('str', pa.string()), ('lstr', pa.large_string()), ('d32', pa.date32()), ('d64', pa.date64()),
                    ('t32s', pa.time32('s')), ('t64us', pa.time64('us')), ('t64ns', pa.time64('ns')),
                    ('tsNaive', ts('s')), ('tsUtcNs', ts('ns', 'UTC')), ('tsTokyo', ts('ms', 'Asia/Tokyo')), ('i64', pa.int64())]
    for zone in ZONES:
        for unit, scale in [('s', 1), ('ns', 10**9)]:
            values = [v * scale + (123456789 if unit == 'ns' else 0) for v in INSTANTS] + [None]
            st = ts(unit, zone)
            for tn, t in zone_targets:
                add(f'zone.{zone}.{unit}.{tn}', {'op': 'cast', 'source': arr_input(values, st), 'type': descriptor(t)},
                    lambda v=values, st=st, t=t: out_array(pa.array(v, type=st).cast(t)),
                    unsafe=lambda v=values, st=st, t=t: out_array(pa.array(v, type=st).cast(t, safe=False)))
        # Strings with and without offsets into this zone.
        for text in ['2020-03-08 02:30:00', '2020-01-02T03:04:05Z', '2020-01-02T03:04:05+01:00', '2020-11-01 01:30:00']:
            add(f'zoneParse.{zone}.{text}', {'op': 'cast', 'source': arr_input([text], pa.string()), 'type': descriptor(ts('s', zone))},
                lambda text=text, zone=zone: out_array(pa.array([text]).cast(ts('s', zone))))
        # Local mean time, kept apart because tz databases differ before 1970.
        add(f'zoneLmt.{zone}', {'op': 'cast', 'source': arr_input([LMT_INSTANT], ts('s', zone)), 'type': descriptor(pa.string())},
            lambda zone=zone: out_array(pa.array([LMT_INSTANT], type=ts('s', zone)).cast(pa.string())))
        # Naive dates and times into this zone.
        for sn in ['d32', 'tss']:
            values = SAMPLES[sn][0]
            add(f'zoneFrom.{zone}.{sn}', {'op': 'cast', 'source': arr_input(values, TYPES[sn]), 'type': descriptor(ts('ms', zone))},
                lambda v=values, s=TYPES[sn], zone=zone: out_array(pa.array(v, type=s).cast(ts('ms', zone))))
    for zone in BAD_ZONES:
        st = ts('s', zone)
        for tn, t in zone_targets:
            add(f'badZone.{zone}.{tn}', {'op': 'cast', 'source': arr_input([0, None], st), 'type': descriptor(t)},
                lambda st=st, t=t: out_array(pa.array([0, None], type=st).cast(t)))
        add(f'badZoneTarget.{zone}', {'op': 'cast', 'source': arr_input([0], ts('s')), 'type': descriptor(st)},
            lambda st=st: out_array(pa.array([0], type=ts('s')).cast(st)))
        add(f'badZoneParse.{zone}', {'op': 'cast', 'source': arr_input(['2020-01-01'], pa.string()), 'type': descriptor(st)},
            lambda st=st: out_array(pa.array(['2020-01-01']).cast(st)))

    # ---- error classes of lookup paths
    for name in ERROR_PROBES:
        add(f'error.{name}', {'op': 'error', 'name': name}, lambda name=name: (ERROR_PROBES[name](), None)[1])
    return out


def _table():
    return pa.table({'a': [1], 'b': [2]})


ERROR_PROBES = {
    'arrayIndexHigh': lambda: pa.array([1, 2, 3])[5],
    'arrayIndexLow': lambda: pa.array([1, 2, 3])[-4],
    'chunkedIndex': lambda: pa.chunked_array([[1], [2]])[5],
    'chunkIndex': lambda: pa.chunked_array([[1], [2]]).chunk(5),
    'tableColumnIndex': lambda: _table().column(5),
    'tableColumnName': lambda: _table().column('x'),
    'tableColumnDuplicate': lambda: pa.table([pa.array([1]), pa.array([2])], names=['a', 'a']).column('a'),
    'batchColumnIndex': lambda: pa.record_batch({'a': [1]}).column(5),
    'batchColumnName': lambda: pa.record_batch({'a': [1]}).column('x'),
    'schemaFieldName': lambda: _table().schema.field('x'),
    'schemaFieldIndex': lambda: _table().schema.field(5),
    'sliceNegativeOffset': lambda: pa.array([1, 2, 3]).slice(-1),
    'sliceNegativeLength': lambda: pa.array([1, 2, 3]).slice(0, -1),
    'tableSelectName': lambda: _table().select(['x']),
    'tableSelectIndex': lambda: _table().select([5]),
    'castIntToStruct': lambda: pa.array([1]).cast(pa.struct([('a', pa.int8())])),
    'castIntToBinary': lambda: pa.array([1]).cast(pa.binary()),
    'scalarIntToString': lambda: pa.scalar(1, pa.string()),
    'scalarOverflow': lambda: pa.scalar(300, pa.int8()),
    'scalarCastParse': lambda: pa.scalar('x').cast(pa.int8()),
    'scalarCastUnsupported': lambda: pa.scalar(1).cast(pa.binary()),
    'chunkedEmptyNoType': lambda: pa.chunked_array([]),
    'concatMixed': lambda: pa.concat_arrays([pa.array([1]), pa.array(['a'])]),
    'tableUnequal': lambda: pa.table({'a': [1], 'b': [1, 2]}),
    'fromBuffersBadUtf8': lambda: pa.Array.from_buffers(pa.string(), 1, [None, pa.py_buffer(b'\0\0\0\0\1\0\0\0'), pa.py_buffer(b'\xff')]).validate(full=True),
    'fromBuffersBadUtf8Large': lambda: pa.Array.from_buffers(pa.large_string(), 1, [None, pa.py_buffer(bytes(8) + b'\1' + bytes(7)), pa.py_buffer(b'\xc3')]).validate(full=True),
}


def main():
    parser = argparse.ArgumentParser()
    root = Path(__file__).resolve().parents[2]
    parser.add_argument('--output', type=Path, default=root / 'test/conformance/fixtures/semantics_pyarrow.json')
    args = parser.parse_args()
    assert pa.__version__ == '26.0.0', pa.__version__
    data = cases()
    ids = [c['id'] for c in data]
    assert len(ids) == len(set(ids)), 'duplicate case ids'
    text = '[\n' + ',\n'.join(json.dumps(c, separators=(',', ':'), sort_keys=True) for c in data) + '\n]\n'
    args.output.write_text(text)
    print(f'{len(data)} cases -> {args.output}')


if __name__ == '__main__':
    main()
