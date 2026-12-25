#!/usr/bin/env python3
"""PyArrow 26 oracle for the temporal functions of pyarrow.compute.

`types` tabulates the result type (or error class) of every function over
every input type on one-row all-null arrays (binary functions over pairs).
`cases` holds values: arguments and results are indexes into `arrays`,
base64 Arrow IPC streams.

PyArrow cannot wrap the month_interval and day_time_interval types, so
`pc.month_interval_between` and `pc.day_time_interval_between` raise
KeyError in Python; their values are taken from Acero through the C stream
interface, reinterpreted as int32 / int64 (`as` in the case).

Zone data: Arrow reads the system tz database, dartarrow package:timezone.
Both keep the last offset after 2037, but they disagree before a zone's
first transition (local mean time), so named zones other than Europe/Paris
only get instants after 1900.

    .venv/bin/python tool/conformance/oracle_compute_temporal.py
"""
import base64
import ctypes
import datetime as dt
import json
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.acero as acero
import pyarrow.compute as pc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

OUT = Path('test/conformance/fixtures/compute_temporal_pyarrow.json')

UNARY = ['year', 'us_year', 'iso_year', 'quarter', 'month', 'week', 'iso_week',
         'us_week', 'day', 'day_of_week', 'day_of_year', 'hour', 'minute',
         'second', 'millisecond', 'microsecond', 'nanosecond', 'subsecond',
         'iso_calendar', 'year_month_day', 'is_leap_year', 'is_dst',
         'local_timestamp', 'strftime', 'floor_temporal', 'ceil_temporal',
         'round_temporal']
BETWEEN = ['years_between', 'quarters_between', 'month_interval_between',
           'weeks_between', 'days_between', 'hours_between', 'minutes_between',
           'seconds_between', 'milliseconds_between', 'microseconds_between',
           'nanoseconds_between', 'month_day_nano_interval_between',
           'day_time_interval_between']
REINTERPRET = {'month_interval_between': pa.int32(),
               'day_time_interval_between': pa.int64()}

TYPES = [
    pa.null(), pa.int32(), pa.int64(), pa.float64(), pa.string(),
    pa.large_string(), pa.string_view(), pa.binary(),
    pa.date32(), pa.date64(), pa.time32('s'), pa.time32('ms'),
    pa.time64('us'), pa.time64('ns'),
    pa.timestamp('s'), pa.timestamp('ms'), pa.timestamp('us'), pa.timestamp('ns'),
    pa.timestamp('s', 'UTC'), pa.timestamp('ms', 'Europe/Paris'),
    pa.timestamp('us', '+05:30'), pa.timestamp('ns', 'America/New_York'),
    pa.timestamp('s', 'Bad/Zone'),
    pa.duration('s'), pa.duration('ms'), pa.duration('us'), pa.duration('ns'),
    pa.month_day_nano_interval(), pa.dictionary(pa.int8(), pa.date32()),
]


def stream(value):
    """[kind, base64 IPC stream] of an Array, ChunkedArray or Scalar."""
    if isinstance(value, pa.ChunkedArray):
        kind, table = 'chunked', pa.table([value], names=['c'])
    elif isinstance(value, pa.Scalar):
        kind, table = 'scalar', pa.table([pa.array([value], value.type)], names=['c'])
    else:
        kind, table = 'array', pa.table([value], names=['c'])
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return [kind, base64.b64encode(sink.getvalue().to_pybytes()).decode()]


def normalized(value):
    """`value` with zeros beneath null slots."""
    if isinstance(value, pa.ChunkedArray):
        return pa.chunked_array([normalized(c) for c in value.chunks], value.type)
    if isinstance(value, pa.Array) and value.null_count:
        rows = [i if ok else None for i, ok in enumerate(value.is_valid().to_pylist())]
        return value.take(pa.array(rows, pa.int64()))
    return value


def attempt(call):
    try:
        return call()
    except pa.ArrowInvalid as error:
        # Acero reports a missing kernel as Invalid while binding.
        if 'has no kernel matching' in str(error):
            return {'error': 'ArrowNotImplementedError'}
        return {'error': error_class(error)}
    except Exception as error:
        return {'error': error_class(error)}


# ------------------------------------------------- C stream (Acero) --

class _Schema(ctypes.Structure):
    pass


_Schema._fields_ = [('format', ctypes.c_char_p), ('name', ctypes.c_char_p),
                    ('metadata', ctypes.c_char_p), ('flags', ctypes.c_int64),
                    ('n_children', ctypes.c_int64), ('children', ctypes.c_void_p),
                    ('dictionary', ctypes.c_void_p), ('release', ctypes.c_void_p),
                    ('private_data', ctypes.c_void_p)]


class _Array(ctypes.Structure):
    _fields_ = [('length', ctypes.c_int64), ('null_count', ctypes.c_int64),
                ('offset', ctypes.c_int64), ('n_buffers', ctypes.c_int64),
                ('n_children', ctypes.c_int64), ('buffers', ctypes.c_void_p),
                ('children', ctypes.c_void_p), ('dictionary', ctypes.c_void_p),
                ('release', ctypes.c_void_p), ('private_data', ctypes.c_void_p)]


class _Stream(ctypes.Structure):
    pass


_Stream._fields_ = [
    ('get_schema', ctypes.CFUNCTYPE(ctypes.c_int, ctypes.POINTER(_Stream), ctypes.POINTER(_Schema))),
    ('get_next', ctypes.CFUNCTYPE(ctypes.c_int, ctypes.POINTER(_Stream), ctypes.POINTER(_Array))),
    ('get_last_error', ctypes.CFUNCTYPE(ctypes.c_char_p, ctypes.POINTER(_Stream))),
    ('release', ctypes.c_void_p),
    ('private_data', ctypes.c_void_p)]


def via_acero(fn, a, b):
    """`fn(a, b)` computed by Acero, read back as REINTERPRET[fn] values."""
    table = pa.table({'a': a, 'b': b})
    expression = pc.Expression._call(fn, [pc.field('a'), pc.field('b')])
    plan = acero.Declaration.from_sequence([
        acero.Declaration('table_source', acero.TableSourceNodeOptions(table)),
        acero.Declaration('project', acero.ProjectNodeOptions([expression], ['x']))])
    reader = plan.to_reader()
    s = _Stream()
    reader._export_to_c(ctypes.addressof(s))
    chunks = []
    while True:
        array = _Array()
        if s.get_next(ctypes.byref(s), ctypes.byref(array)) != 0:
            message = s.get_last_error(ctypes.byref(s)).decode()
            if 'differing time zone' in message:
                raise pa.ArrowTypeError(message)
            raise pa.ArrowInvalid(message)
        if not array.release:
            break
        batch = pa.RecordBatch._import_from_c(
            ctypes.addressof(array), pa.schema([('x', REINTERPRET[fn])]))
        chunks.append(batch.column(0))
    return pa.concat_arrays(chunks) if chunks else pa.array([], REINTERPRET[fn])


# ------------------------------------------------------ type tables --

def result_type(call):
    result = attempt(lambda: str(call().type))
    return result['error'] if isinstance(result, dict) else result


def unary_call(f, x):
    if f == 'strptime':
        return pc.strptime(x, format='%Y', unit='s')
    if f == 'assume_timezone':
        return pc.assume_timezone(x, 'UTC')
    return getattr(pc, f)(x)


def binary_type(f, x, y):
    if f in REINTERPRET:
        result = attempt(lambda: via_acero(f, x, y))
        if isinstance(result, dict):
            return result['error']
        return 'month_interval' if f == 'month_interval_between' else 'day_time_interval'
    return result_type(lambda: getattr(pc, f)(x, y))


def type_tables():
    rows = [pa.nulls(1, t) for t in TYPES]
    schema = pa.schema([(str(i), t) for i, t in enumerate(TYPES)])
    names = []

    def compact(results):
        for r in results:
            if r not in names:
                names.append(r)
        return [names.index(r) for r in results]

    unary = {f: compact([result_type(lambda: unary_call(f, x)) for x in rows])
             for f in UNARY + ['strptime', 'assume_timezone']}
    binary = {f: [compact([binary_type(f, x, y) for y in rows]) for x in rows]
              for f in BETWEEN}
    return {'schema': stream(schema.empty_table())[1], 'results': names,
            'unary': unary, 'binary': binary}


# ------------------------------------------------------------ values --

ARRAYS = []
ARRAY_INDEX = {}
CASES = []


def arg(value):
    key = (type(value).__name__, stream(value)[1])
    if key not in ARRAY_INDEX:
        ARRAY_INDEX[key] = len(ARRAYS)
        ARRAYS.append(stream(value))
    return ARRAY_INDEX[key]


def case(name, fn, args, options=None):
    options = options or {}
    entry = {'id': f'{fn}.{name}', 'fn': fn, 'options': options,
             'args': [arg(a) for a in args]}
    if fn in REINTERPRET:
        result = attempt(lambda: via_acero(fn, *args))
        entry['as'] = str(REINTERPRET[fn])
    elif fn == 'year_month_day' and isinstance(args[0], pa.Array) and len(args[0]) > 8:
        # Arrow 26 reserves one row per struct field and appends past it,
        # corrupting the heap beyond 8 rows: compute in slices of 8.
        result = pa.concat_arrays([pc.year_month_day(args[0][i:i + 8])
                                   for i in range(0, len(args[0]), 8)])
    else:
        result = attempt(lambda: getattr(pc, fn)(*args, **options))
    if isinstance(result, pa.Array) and pa.types.is_time(result.type):
        # Rounding times can leave the day, which IPC readers reject: the
        # counters travel as integers of the same width.
        entry['as'] = str(result.type)
        result = result.view(pa.int32() if result.type.bit_width == 32 else pa.int64())
    if isinstance(result, pa.ChunkedArray):
        result = {'value': arg(normalized(result)),
                  'chunks': [len(c) for c in result.chunks]}
    elif not isinstance(result, dict):
        result = {'value': arg(normalized(result))}
    entry['expected'] = result
    CASES.append(entry)


def seconds(*args):
    return int(dt.datetime(*args, tzinfo=dt.timezone.utc).timestamp())


# Instants (UTC seconds) around 1900-2100: year and ISO week boundaries,
# leap days, DST transitions of Europe and America, Lord Howe's half hour.
MODERN = [seconds(1970, 1, 1), seconds(1969, 12, 31, 23, 59, 59), seconds(1900, 3, 1, 12),
          seconds(2000, 2, 29, 13, 45, 30), seconds(2004, 12, 31, 23), seconds(2005, 1, 2),
          seconds(2008, 12, 29, 6), seconds(2010, 1, 3, 23, 30), seconds(2015, 12, 31, 22, 30),
          seconds(2016, 1, 1, 0, 30), seconds(2020, 3, 29, 0, 59, 59), seconds(2020, 3, 29, 1, 0, 1),
          seconds(2020, 10, 25, 0, 30), seconds(2020, 10, 25, 1, 30), seconds(2021, 3, 14, 6, 59),
          seconds(2021, 3, 14, 7, 1), seconds(2021, 11, 7, 5, 30), seconds(2021, 11, 7, 6, 30),
          seconds(2023, 4, 1, 14, 59), seconds(2023, 10, 31, 23, 59, 59), seconds(1950, 7, 15, 9, 7, 3),
          seconds(2037, 12, 31, 23), seconds(2099, 6, 30, 12)]
# Far from the epoch: day counts and years wrap in Arrow's arithmetic.
FAR = [-62135596800, -62135596801, -62167219200 - 86400 * 400, 253402300799, 253402300800,
       -2**40, 2**40, 10**15, -10**15, 2**62, -2**62, 2**63 - 1, -2**63 + 1, -2**63]
SUBSECONDS = [0, 1, 999, 123456, 999999999, 500000000, 5]


def counters(unit, far=True):
    scale = {'s': 1, 'ms': 10**3, 'us': 10**6, 'ns': 10**9}[unit]
    values = []
    for i, s in enumerate(MODERN):
        sub = SUBSECONDS[i % len(SUBSECONDS)] * scale // 10**9
        v = s * scale + sub
        if -2**63 <= v < 2**63:
            values.append(v)
    if far:
        values += [v for v in FAR if -2**63 <= v < 2**63]
    return values


def timestamps(unit, tz=None, far=True):
    values = counters(unit, far)
    return pa.array(values[:3] + [None] + values[3:], pa.timestamp(unit, tz))


DATE32 = pa.array([0, -1, None, 10957, 11016, 11322, 12783, 14242, 16800, 17166, 59, 60, -719162,
                   -719528, -719529, -719893, 2932896, 2932897, 2**31 - 1, -2**31, 2**30,
                   -2**30, 1000000, -1000000], pa.date32())
DATE64 = pa.array([None if v is None else v * 86400000 for v in
                   [0, -1, None, 10957, 11016, 11322, 12783, -719162, -719528, 2932897,
                    2**31 - 1, -2**31, 10**9, -10**9]] + [2**63 - 1, -2**63, 86400000 * 5 + 1],
                  pa.date64())


def times():
    # Only counters within one day: dartarrow rejects others as invalid data.
    return {
        pa.time32('s'): [0, 1, None, 3599, 3600, 43199, 43200, 45296, 86399],
        pa.time32('ms'): [0, 1, None, 3600001, 43200000, 45296789, 86399999],
        pa.time64('us'): [0, 1, None, 3600000001, 45296789012, 86399999999],
        pa.time64('ns'): [0, 1, None, 3600000000001, 45296789012345, 86399999999999],
    }


ZONED = [('s', 'UTC'), ('ms', 'Europe/Paris'), ('us', '+05:30'), ('ns', '-00:30'),
         ('s', 'America/New_York'), ('ms', 'Australia/Lord_Howe'), ('us', 'Asia/Kathmandu'),
         ('ns', 'Etc/GMT+3'), ('s', 'Europe/London')]


def zoned(unit, tz):
    # Paris and fixed offsets agree everywhere; other names only after 1900.
    far = tz in ('UTC', 'Europe/Paris', '+05:30', '-00:30')
    x = timestamps(unit, tz, far)
    if far:
        return x
    scale = {'s': 1, 'ms': 10**3, 'us': 10**6, 'ns': 10**9}[unit]
    return pa.array([v for v in x.cast(pa.int64()).to_pylist()
                     if v is None or v >= seconds(1920, 1, 1) * scale], x.type)


def temporal_inputs():
    inputs = {'date32': DATE32, 'date64': DATE64}
    for t, values in times().items():
        inputs[str(t)] = pa.array(values, t)
    for unit in ('s', 'ms', 'us', 'ns'):
        inputs[f'timestamp[{unit}]'] = timestamps(unit)
    for unit, tz in ZONED:
        inputs[f'timestamp[{unit},{tz}]'] = zoned(unit, tz)
    return inputs


DATE_FUNCTIONS = ['year', 'us_year', 'iso_year', 'quarter', 'month', 'week', 'iso_week',
                  'us_week', 'day', 'day_of_week', 'day_of_year', 'iso_calendar',
                  'year_month_day', 'is_leap_year']
TIME_FUNCTIONS = ['hour', 'minute', 'second', 'millisecond', 'microsecond', 'nanosecond',
                  'subsecond']


def unary_cases(inputs):
    for name, x in inputs.items():
        t = x.type
        fns = list(TIME_FUNCTIONS) + ['strftime']
        if not pa.types.is_time(t):
            fns += DATE_FUNCTIONS
        else:
            fns = [f for f in fns]
        if pa.types.is_timestamp(t):
            fns += ['is_dst', 'local_timestamp', 'assume_timezone']
        for f in fns:
            if f == 'assume_timezone':
                # Far values overflow int64 in Arrow's zone lookups.
                close = pa.array([v for v in x.cast(pa.int64()).to_pylist()
                                 if v is None or abs(v) < 2**53], x.type)
                for tz in ('UTC', 'Europe/Paris', '+01:00'):
                    case(f"{name}.{tz}", f, [close if tz == 'Europe/Paris' else x],
                         {'timezone': tz})
                continue
            if f in TIME_FUNCTIONS and pa.types.is_date(t):
                continue
            case(name, f, [near(x) if f == 'strftime' else x])
    x = inputs['timestamp[s]']
    for options in [{'week_starts_monday': False}, {'count_from_zero': True},
                    {'first_week_is_fully_in_year': True},
                    {'week_starts_monday': False, 'first_week_is_fully_in_year': True},
                    {'count_from_zero': True, 'first_week_is_fully_in_year': True},
                    {'week_starts_monday': False, 'count_from_zero': True,
                     'first_week_is_fully_in_year': True}]:
        key = '.'.join(f'{k}={v}' for k, v in options.items())
        for name in ('date32', 'timestamp[s]', 'timestamp[ms,Europe/Paris]',
                     'timestamp[s,America/New_York]'):
            case(f'{name}.{key}', 'week', [inputs[name]], options)
    for start in range(0, 9):
        for zero in (True, False):
            for name in ('date32', 'timestamp[us]', 'timestamp[ms,Australia/Lord_Howe]'):
                case(f'{name}.{start}.{zero}', 'day_of_week', [inputs[name]],
                     {'week_start': start, 'count_from_zero': zero})
    # Slices, chunks, scalars, empties.
    case('slice', 'year', [x[5:12]])
    case('chunked', 'month', [pa.chunked_array([x[:4], x[4:4], x[4:]])])
    case('chunked.empty', 'month', [pa.chunked_array([], x.type)])
    case('scalar', 'day', [x[4]])
    case('scalar.null', 'day', [pa.scalar(None, x.type)])
    case('scalar', 'iso_calendar', [x[4]])
    case('scalar.null', 'year_month_day', [pa.scalar(None, x.type)])
    case('empty.badZone', 'year', [pa.array([], pa.timestamp('s', 'Bad/Zone'))])
    case('null.badZone', 'year', [pa.array([None], pa.timestamp('s', 'Bad/Zone'))])
    case('badZone', 'second', [pa.array([1], pa.timestamp('s', 'Bad/Zone'))])
    case('dictionary', 'year', [pa.array([0], pa.date32()).dictionary_encode()])
    case('naive', 'is_dst', [x])
    case('zoned', 'assume_timezone', [inputs['timestamp[s,UTC]']], {'timezone': 'UTC'})
    case('badZone', 'assume_timezone', [x], {'timezone': 'Nowhere/X'})
    case('badChoice', 'assume_timezone', [x], {'timezone': 'UTC', 'ambiguous': 'x'})


def local(*args):
    return int(dt.datetime(*args).replace(tzinfo=dt.timezone.utc).timestamp())


def assume_cases():
    gaps = [local(2021, 3, 28, 2, 30), local(2021, 3, 28, 2, 0), local(2021, 3, 28, 1, 59, 59),
            local(2021, 3, 28, 3, 0)]
    overlaps = [local(2021, 10, 31, 2, 30), local(2021, 10, 31, 2, 0), local(2021, 10, 31, 3, 0),
                local(2021, 10, 31, 1, 59, 59)]
    ny = [local(2021, 3, 14, 2, 30), local(2021, 11, 7, 1, 30), local(2021, 6, 1)]
    for unit in ('s', 'ms', 'us', 'ns'):
        scale = {'s': 1, 'ms': 10**3, 'us': 10**6, 'ns': 10**9}[unit]
        for name, values, tz in [('gap', gaps, 'Europe/Paris'), ('overlap', overlaps, 'Europe/Paris'),
                                 ('ny', ny, 'America/New_York'),
                                 ('lordHowe', [local(2021, 4, 4, 1, 45), local(2021, 10, 3, 2, 15)],
                                  'Australia/Lord_Howe')]:
            x = pa.array([v * scale + scale // 3 for v in values] + [None], pa.timestamp(unit))
            for ambiguous in ('raise', 'earliest', 'latest'):
                for nonexistent in ('raise', 'earliest', 'latest'):
                    case(f'{unit}.{name}.{ambiguous}.{nonexistent}', 'assume_timezone', [x],
                         {'timezone': tz, 'ambiguous': ambiguous, 'nonexistent': nonexistent})


ROUND_INPUTS = ['date32', 'time64[ns]', 'timestamp[s]',
                'timestamp[ms,Europe/Paris]', 'timestamp[s,America/New_York]']
UNITS = ['nanosecond', 'microsecond', 'millisecond', 'second', 'minute', 'hour', 'day',
         'week', 'month', 'quarter', 'year']


def round_cases(inputs):
    option_sets = [{}, {'multiple': 2, 'calendar_based_origin': True},
                   {'multiple': -3, 'week_starts_monday': False, 'ceil_is_strictly_greater': True},
                   {'multiple': 7, 'calendar_based_origin': True, 'week_starts_monday': False}]
    for name in ROUND_INPUTS:
        x = inputs[name]
        if 'ns' in name and 'timestamp' in name or name in ('date64', 'timestamp[s]'):
            # Keep the far values out where Arrow overflows int64 counters.
            x = x.filter(pc.and_(pc.less(x.cast(pa.int64()), 2**53),
                                 pc.greater(x.cast(pa.int64()), -2**53)))
        for unit in UNITS:
            for i, options in enumerate(option_sets):
                for f in ('floor_temporal', 'ceil_temporal', 'round_temporal'):
                    case(f'{name}.{unit}.{i}', f, [x], {'unit': unit, **options})
    for unit in ('s', 'ns'):
        d = pa.array([0, 1, -1, None, 86399, 86400 * 9 + 7, -86400 * 13 - 5, 10**12, -10**12],
                     pa.duration(unit))
        for u in UNITS:
            for i, options in enumerate([{}, {'multiple': 3}, {'multiple': -2}]):
                for f in ('floor_temporal', 'ceil_temporal', 'round_temporal'):
                    case(f'duration[{unit}].{u}.{i}', f, [d], {'unit': u, **options})
        case(f'duration[{unit}].calendar', 'floor_temporal', [d], {'calendar_based_origin': True})
        case(f'duration[{unit}].weekOverflow', 'floor_temporal', [d],
             {'unit': 'week', 'multiple': 2**30})
    x = inputs['timestamp[s]']
    case('badUnit', 'floor_temporal', [x], {'unit': 'days'})
    case('tooLarge', 'floor_temporal', [x], {'multiple': 2**31})
    # multiple=0 is a division by zero (SIGFPE) in PyArrow 26: no case.


def between_cases(inputs):
    names = ['date32', 'date64', 'time32[s]', 'time64[ns]', 'timestamp[s]', 'timestamp[ms]',
             'timestamp[us]', 'timestamp[ns]', 'timestamp[ms,Europe/Paris]',
             'timestamp[s,America/New_York]', 'timestamp[ms,Australia/Lord_Howe]',
             'timestamp[us,+05:30]']
    for name in names:
        x = inputs[name]
        y = x[::-1]
        z = pa.concat_arrays([x[1:], x[:1]])
        for f in BETWEEN:
            case(name, f, [x, y])
            case(f'{name}.shift', f, [x, z])
            if f not in REINTERPRET:
                case(f'{name}.scalar', f, [x[4], x])
                case(f'{name}.scalar.right', f, [x, x[0]])
    x = inputs['timestamp[s]']
    for start in (1, 3, 7, 0, 8):
        case(f'weekStart{start}', 'weeks_between', [x, x[::-1]], {'week_start': start})
        case(f'date32.weekStart{start}', 'weeks_between', [DATE32, DATE32[::-1]],
             {'week_start': start, 'count_from_zero': False})
    case('zones', 'days_between', [x, inputs['timestamp[s,UTC]']])
    case('zones', 'hours_between', [inputs['timestamp[s,UTC]'], x])
    case('units', 'days_between', [x, inputs['timestamp[ms]']])
    case('length', 'days_between', [x, x[1:]])
    case('chunked', 'days_between', [pa.chunked_array([x[:3], x[3:]]), x[::-1]])
    case('scalars', 'days_between', [x[4], x[7]])
    case('null.scalar', 'days_between', [pa.scalar(None, x.type), x])


def near(x, limit=2**53):
    """`x` without counters beyond [limit], whose time of day overflows
    int64 in Arrow's formatting (undefined behaviour)."""
    return pa.array([v for v in x.view(pa.int32() if x.type.bit_width == 32 else pa.int64()).to_pylist()
                     if v is None or abs(v) < limit], x.type)


def strftime_cases(inputs):
    specs = ('%a|%A|%b|%B|%c|%C|%d|%D|%e|%F|%g|%G|%h|%H|%I|%j|%m|%M|%n|%p|%r|%R|%S|%t|%T|%u|'
             '%U|%V|%w|%W|%x|%X|%y|%Y|%%|%Ey|%EY|%EC|%Ex|%EX|%Ec|%Od|%Oe|%OH|%OI|%Om|%OM|%OS|%Ou|'
             '%Ow|%OU|%OV|%OW|%Oy|%OC|%OY|%Ea|%Ed|%OT|%EE|%E%|%q|%Q|%k|%-d|%5Y|%E|%O|%')
    for name in ('date32', 'date64', 'time32[s]', 'time64[us]', 'timestamp[s]', 'timestamp[ms]',
                 'timestamp[ns]', 'timestamp[ms,Europe/Paris]', 'timestamp[s,America/New_York]'):
        case(f'{name}.all', 'strftime', [near(inputs[name])], {'format': specs})
    for name, x in inputs.items():
        if pa.types.is_timestamp(x.type) and x.type.tz:
            # Abbreviations before a zone's first transition differ (LMT/PMT).
            scale = {'s': 1, 'ms': 10**3, 'us': 10**6, 'ns': 10**9}[x.type.unit]
            x = pa.array([v for v in x.cast(pa.int64()).to_pylist()
                          if v is None or seconds(1920, 1, 1) * scale <= v < 2**53], x.type)
            case(f'{name}.zone', 'strftime', [x], {'format': '%Y-%m-%dT%H:%M:%S %z %Z|%Ez|%Oz'})
    x = inputs['timestamp[s]']
    case('naive.z', 'strftime', [x], {'format': '%z'})
    case('naive.escaped', 'strftime', [x], {'format': '%%Z'})
    case('locale', 'strftime', [x], {'locale': 'xx_XX'})
    case('locale.c', 'strftime', [x], {'format': '%c', 'locale': 'xx_XX'})
    case('empty', 'strftime', [x], {'format': ''})
    case('literal', 'strftime', [x], {'format': 'day %d, é %Y'})


def strptime_cases():
    texts = ['2020-01-31 12:34:56', '1999-12-31 23:59:59', '2020-02-30 00:00:00', '0001-01-01 00:00:00',
             '9999-12-31 23:59:59', ' 2020-1-2 3:4:5', '2020-01-31T12:34:56', '2020-01-31 12:34',
             '2020-01-31 12:34:56 ', '2020-01-31 24:00:00', None, '', 'x', '2020-01-31 12:34:56\x00']
    for unit in ('s', 'ms', 'us', 'ns'):
        for error_is_null in (False, True):
            case(f'{unit}.{error_is_null}', 'strptime', [pa.array(texts)],
                 {'format': '%Y-%m-%d %H:%M:%S', 'unit': unit, 'error_is_null': error_is_null})
    for fmt, values in [
        ('%Y-%m-%d %H:%M:%S%z', ['2020-01-31 12:34:56+0130', '2020-01-31 12:34:56-05', '2020-01-31 12:34:56Z',
                                 '2020-01-31 12:34:56 +05:30', '2020-01-31 12:34:56+0560', '2020-01-31 12:34:56+123']),
        ('%d/%m/%y', ['31/12/68', '31/12/69', '1/1/00', '01/01/99']),
        ('%d %b %Y', ['3 Mar 2021', '3 march 2021', '3 MAR 2021', '3 Mart 2021', '3 Sept 2021']),
        ('%A %d %B %Y', ['Monday 01 February 2021', 'mon 01 feb 2021', 'Fri 01 Feb 2021']),
        ('%I:%M %p', ['12:00 AM', '12:00 PM', '01:30 pm', '11:59 am', '13:00 PM']),
        ('%H:%M %p', ['12:00 PM', '01:00 PM']),
        # A day of year or week past the year's end makes glibc read past
        # its month table (undefined): left out.
        ('%Y %j', ['2020 060', '2021 060', '2020 366', '2020 1']),
        ('%C%y', ['2001', '1999', '0012']), ('%C', ['20']),
        ('%Y %U %w', ['2021 01 1', '2021 10 3', '2021 51 6']),
        ('%Y %W %u', ['2021 01 1', '2021 10 7']),
        ('%s', ['0', '1600000000', '86399']),
        ('%c', ['Mon Feb  1 10:11:12 2021']), ('%D %T', ['02/01/21 10:11:12']),
        ('%F %R', ['2021-02-01 10:11']), ('%r', ['10:11:12 PM']),
        ('%Y%%%m', ['2021%02']), ('%Y %Z %m', ['2021 CET 02']), ('%Y%n%m', ['2021 \t02', '202102']),
        ('%G %V %g', ['2021 05 21']), ('%Ey-%Om-%Od', ['21-02-03']), ('%EY %Ez', ['2021 +01']),
        ('%Y-%Q', ['2021-1']), ('%5Y-%-m', ['2021-2']), ('%Y %', ['2021 ']),
    ]:
        case(fmt, 'strptime', [pa.array(values)], {'format': fmt, 'unit': 'ms', 'error_is_null': True})
    case('large', 'strptime', [pa.array(['2020-01-31', None], pa.large_string())],
         {'format': '%Y-%m-%d', 'unit': 'us'})
    case('chunked', 'strptime', [pa.chunked_array([['2020-01-31'], [None, '2021-01-01']])],
         {'format': '%Y-%m-%d', 'unit': 'us'})
    case('scalar', 'strptime', [pa.scalar('2020-01-31')], {'format': '%Y-%m-%d', 'unit': 'us'})
    case('badUnit', 'strptime', [pa.array(['2020'])], {'format': '%Y', 'unit': 'xs'})
    case('view', 'strptime', [pa.array(['2020'], pa.string_view())], {'format': '%Y', 'unit': 's'})


def main():
    inputs = temporal_inputs()
    unary_cases(inputs)
    assume_cases()
    round_cases(inputs)
    between_cases(inputs)
    strftime_cases(inputs)
    strptime_cases()
    document = {'types': type_tables(), 'arrays': ARRAYS, 'cases': CASES}
    lines = [f'"types": {json.dumps(document["types"])}']
    for name in ('arrays', 'cases'):
        rows = ',\n'.join(json.dumps(c) for c in document[name])
        lines.append(f'"{name}": [\n{rows}\n]')
    OUT.write_text('{\n' + ',\n'.join(lines) + '\n}\n')
    print(f'{OUT}: {len(CASES)} cases, {len(ARRAYS)} arrays, {len(TYPES)} types')


if __name__ == '__main__':
    main()
