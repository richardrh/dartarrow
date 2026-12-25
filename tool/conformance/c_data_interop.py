"""PyArrow side of tool/conformance/c_data_interop.dart.

The Dart tool embeds the Python interpreter, imports this module and calls
its functions with addresses of C Data Interface structs it allocated. Every
function returns a string: a base64 Arrow IPC stream of the expected value,
or "ok" / an error description for checks of what Dart exported.
"""

import base64
import ctypes
import datetime
import decimal
import threading

import pyarrow as pa


def _union(mode):
    children = [pa.array([1, None, 3, 4]), pa.array(["a", "b", None, "d"])]
    ids = pa.array([5, 9, 9, 5], pa.int8())
    if mode == "sparse":
        return pa.UnionArray.from_sparse(ids, children, ["i", "s"], [5, 9])
    offsets = pa.array([0, 0, 1, 1], pa.int32())
    return pa.UnionArray.from_dense(ids, offsets, children, ["i", "s"], [5, 9])


_long = "a string longer than twelve bytes"
_struct = pa.array(
    [{"a": 1, "b": "x"}, None, {"a": None, "b": "z"}, {"a": 4, "b": None}],
    pa.struct([pa.field("a", pa.int8(), metadata={"m": "1"}),
               pa.field("b", pa.string(), nullable=False)]),
)

# Each case builds the array PyArrow exports; slices exercise offsets.
CASES = {
    "null": lambda: pa.nulls(4),
    "bool": lambda: pa.array([True, None, False, True, True]),
    "bool_slice": lambda: pa.array([True, None, False, True] * 5).slice(3, 9),
    "int8": lambda: pa.array([-128, None, 127], pa.int8()),
    "uint16": lambda: pa.array([0, None, 65535], pa.uint16()),
    "int32_slice": lambda: pa.array([1, 2, None, 4, 5], pa.int32()).slice(1, 3),
    "uint32": lambda: pa.array([0, 4294967295, None], pa.uint32()),
    "int64": lambda: pa.array([-(2**63), None, 2**63 - 1]),
    "uint64": lambda: pa.array([0, 2**64 - 1, None], pa.uint64()),
    "float16": lambda: pa.array([1.5, None, -0.0], pa.float16()),
    "float32": lambda: pa.array([1.5, None, float("inf")], pa.float32()),
    # NaN is left out: equals() is false for NaN on both sides.
    "float64": lambda: pa.array([1.5, None, float("-inf"), -0.0]),
    "decimal32": lambda: pa.array([decimal.Decimal("1.25"), None], pa.decimal32(5, 2)),
    "decimal64": lambda: pa.array([decimal.Decimal("-1.5"), None], pa.decimal64(18, 1)),
    "decimal128": lambda: pa.array([decimal.Decimal("123.45"), None], pa.decimal128(38, 2)),
    "decimal256": lambda: pa.array([decimal.Decimal("-9.99"), None], pa.decimal256(76, 2)),
    "string": lambda: pa.array(["a", None, "ccc", ""]),
    "string_slice": lambda: pa.array(["a", None, "ccc", "dd"]).slice(1, 2),
    "large_string": lambda: pa.array(["a", None, "bb"], pa.large_string()),
    "binary": lambda: pa.array([b"\x00\x01", None, b""], pa.binary()),
    "large_binary_slice": lambda: pa.array([b"a", b"bc", None], pa.large_binary()).slice(1),
    "string_view": lambda: pa.array(["short", None, _long, _long + "!"], pa.string_view()),
    "string_view_slice": lambda: pa.array(["s", _long, None, _long], pa.string_view()).slice(1, 2),
    "binary_view": lambda: pa.array([b"x", None, _long.encode()], pa.binary_view()),
    "fixed_size_binary": lambda: pa.array([b"ab", None, b"cd"], pa.binary(2)),
    "date32": lambda: pa.array([datetime.date(2020, 1, 2), None], pa.date32()),
    "date64": lambda: pa.array([datetime.date(2020, 1, 2), None], pa.date64()),
    "time32_s": lambda: pa.array([1, None], pa.time32("s")),
    "time32_ms": lambda: pa.array([1, None], pa.time32("ms")),
    "time64_us": lambda: pa.array([1, None], pa.time64("us")),
    "time64_ns": lambda: pa.array([1, None], pa.time64("ns")),
    "timestamp_s": lambda: pa.array([1, None], pa.timestamp("s")),
    "timestamp_ms_utc": lambda: pa.array([1, None], pa.timestamp("ms", "UTC")),
    "timestamp_us_tz": lambda: pa.array([1, None], pa.timestamp("us", "Europe/Paris")),
    "timestamp_ns_offset": lambda: pa.array([1, None], pa.timestamp("ns", "+05:30")),
    "duration": lambda: pa.array([1, None, -3], pa.duration("ms")),
    "month_day_nano": lambda: pa.array([pa.MonthDayNano([1, -2, 3]), None]),
    "list": lambda: pa.array([[1, 2], None, [], [3]]),
    "list_slice": lambda: pa.array([[1, 2], None, [], [3, None]]).slice(1, 3),
    "large_list": lambda: pa.array([["a"], None, ["b", None]], pa.large_list(pa.string())),
    "list_view": lambda: pa.array([[1, 2], None, [3]], pa.list_view(pa.int16())),
    "large_list_view_slice": lambda: pa.array(
        [[1], [2, 3], None, []], pa.large_list_view(pa.int8())).slice(1),
    "fixed_size_list": lambda: pa.array([[1, 2], None, [3, None]], pa.list_(pa.int32(), 2)),
    "struct": lambda: _struct,
    "struct_slice": lambda: _struct.slice(1, 3),
    "map": lambda: pa.array([[("a", 1)], None, [("b", None), ("c", 3)]],
                            pa.map_(pa.string(), pa.int64())),
    "map_sorted": lambda: pa.array([[(1, "x")], []], pa.map_(pa.int8(), pa.string(), keys_sorted=True)),
    "sparse_union": lambda: _union("sparse"),
    "sparse_union_slice": lambda: _union("sparse").slice(1, 2),
    "dense_union": lambda: _union("dense"),
    "dense_union_slice": lambda: _union("dense").slice(2),
    "run_end": lambda: pa.RunEndEncodedArray.from_arrays([2, 3, 6], ["x", None, "y"]),
    "run_end_slice": lambda: pa.RunEndEncodedArray.from_arrays(
        pa.array([2, 3, 6], pa.int16()), [1, None, 2]).slice(1, 4),
    "dictionary": lambda: pa.array(["a", "b", None, "a"]).dictionary_encode(),
    "dictionary_ordered": lambda: pa.DictionaryArray.from_arrays(
        pa.array([1, 0, None], pa.int8()), pa.array(["x", "y"]), ordered=True),
    "dictionary_slice": lambda: pa.array(["a", "b", None, "a"]).dictionary_encode().slice(1, 2),
    "nested": lambda: pa.array(
        [[{"k": "a", "v": [1]}], None, [{"k": None, "v": None}]],
        pa.list_(pa.struct([("k", pa.dictionary(pa.int16(), pa.string())),
                            ("v", pa.large_list(pa.int64()))]))),
    "uuid": lambda: pa.array([b"\x01" * 16, None], pa.uuid()),
    "json": lambda: pa.array(['{"a": 1}', None], pa.json_()),
    "bool8": lambda: pa.array([1, 0, None], pa.bool8()),
    "opaque": lambda: pa.ExtensionArray.from_storage(
        pa.opaque(pa.int8(), "t", "v"), pa.array([1, None], pa.int8())),
    "unregistered_extension": lambda: pa.ExtensionArray.from_storage(
        pa.fixed_shape_tensor(pa.int8(), [2]), pa.array([[1, 2], None], pa.list_(pa.int8(), 2))),
    "empty": lambda: pa.array([], pa.string()),
    "empty_view": lambda: pa.array([], pa.binary_view()),
    "all_null": lambda: pa.array([None, None], pa.int32()),
}

_live = {}


def _ipc(table):
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return base64.b64encode(sink.getvalue().to_pybytes()).decode()


def _ipc_schema(schema):
    sink = pa.BufferOutputStream()
    pa.ipc.new_stream(sink, schema).close()
    return base64.b64encode(sink.getvalue().to_pybytes()).decode()


# ChunkedArray has only the PyCapsule protocol; these move a stream between
# a capsule and the struct at an address.
_capsule_name = b"arrow_array_stream"
_api = ctypes.pythonapi
_api.PyCapsule_GetPointer.restype = ctypes.c_void_p
_api.PyCapsule_GetPointer.argtypes = [ctypes.py_object, ctypes.c_char_p]
_api.PyCapsule_New.restype = ctypes.py_object
_api.PyCapsule_New.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p]
_stream_size = 40
_release_at = 24


def _capsule_to(capsule, address):
    source = _api.PyCapsule_GetPointer(capsule, _capsule_name)
    ctypes.memmove(address, source, _stream_size)
    ctypes.c_void_p.from_address(source + _release_at).value = None


def _capsule_from(address):
    return _api.PyCapsule_New(address, _capsule_name, None)


def _field(name):
    return pa.field("f", CASES[name]().type, metadata={"k": "v"})


def case_names():
    return ",".join(CASES)


def export_array(name, array, schema):
    """Exports case [name] and returns it as an IPC stream."""
    value = CASES[name]()
    value._export_to_c(array, schema)
    return _ipc(pa.table({"c": value}))


def export_field(name, schema):
    field = _field(name)
    field._export_to_c(schema)
    return _ipc_schema(pa.schema([field]))


def export_type(name, schema):
    CASES[name]().type._export_to_c(schema)
    return "ok"


def _check(got, expected):
    if got.type != expected.type:
        return f"type {got.type} != {expected.type}"
    got.validate(full=True)
    if not got.equals(expected):
        return f"value {got} != {expected}"
    return "ok"


def _expected(name):
    """Case [name] as Dart holds it: an extension type Dart has not
    registered is its storage, as in Dart's and PyArrow's IPC readers; only
    a field's metadata carries the annotation."""
    value = CASES[name]()
    if name == "unregistered_extension":
        return value.storage
    return value


def check_array(name, array, schema):
    """Imports what Dart exported for case [name] and compares."""
    got = pa.Array._import_from_c(array, schema)
    return _check(got, _expected(name))


def check_field(name, schema):
    got = pa.Field._import_from_c(schema)
    expected = _field(name)
    return "ok" if got.equals(expected, check_metadata=True) else f"{got} != {expected}"


def check_type(name, schema):
    got = pa.DataType._import_from_c(schema)
    expected = _expected(name).type
    return "ok" if got == expected else f"{got} != {expected}"


_batch_names = ["int64", "string_slice", "struct", "dictionary", "string_view",
                "dense_union", "run_end", "uuid"]


def _batch():
    columns = [CASES[n]() for n in _batch_names]
    length = min(len(c) for c in columns)
    return pa.record_batch([c.slice(0, length) for c in columns], names=_batch_names,
                           metadata={"schema": "meta"})


def _batches():
    batch = _batch()
    return [batch, batch.slice(1), batch.slice(0, 0)]


def export_batch(array, schema):
    batch = _batch()
    batch._export_to_c(array, schema)
    return _ipc(pa.Table.from_batches([batch]))


def check_batch(array, schema):
    got = pa.RecordBatch._import_from_c(array, schema)
    got.validate(full=True)
    expected = _batch()
    return "ok" if got.equals(expected, check_metadata=True) else f"{got} != {expected}"


def export_stream(stream):
    batches = _batches()
    pa.RecordBatchReader.from_batches(batches[0].schema, batches)._export_to_c(stream)
    return _ipc(pa.Table.from_batches(batches))


def check_stream(stream, in_thread):
    """Reads Dart's stream, on another thread when [in_thread] is "1"."""
    result = []

    def read():
        reader = pa.RecordBatchReader._import_from_c(stream)
        result.append([b for b in reader])

    if in_thread == "1":
        thread = threading.Thread(target=read)
        thread.start()
        thread.join()
    else:
        read()
    got = pa.Table.from_batches(result[0], schema=_batch().schema)
    expected = pa.Table.from_batches(_batches())
    if len(result[0]) != 3:
        return f"{len(result[0])} batches"
    return "ok" if got.equals(expected, check_metadata=True) else f"{got} != {expected}"


def _chunked():
    return pa.chunked_array([CASES["string"](), CASES["string_slice"](), pa.array([], pa.string())])


def export_chunked(stream):
    chunked = _chunked()
    _capsule_to(chunked.__arrow_c_stream__(), stream)
    return _ipc(pa.table({"c": chunked}))


def check_chunked(stream):
    got = pa.ChunkedArray._import_from_c_capsule(_capsule_from(stream))
    got.validate(full=True)
    expected = _chunked()
    if got.num_chunks != expected.num_chunks:
        return f"{got.num_chunks} chunks"
    return "ok" if got.equals(expected) else f"{got} != {expected}"


def released_errors(array, schema, stream):
    """PyArrow's errors for structs Dart released."""
    out = []
    for call in (lambda: pa.Array._import_from_c(array, pa.int64()),
                 lambda: pa.DataType._import_from_c(schema),
                 lambda: pa.RecordBatchReader._import_from_c(stream)):
        try:
            call()
            out.append("no error")
        except Exception as error:
            out.append(f"{type(error).__name__}: {error}")
    return "\n".join(out)


def allocated():
    return str(pa.total_allocated_bytes())


def export_big(array, schema):
    pa.array(range(1000), pa.int64())._export_to_c(array, schema)
    return "ok"


def drop_in_thread(array, schema):
    """Imports Dart's export on a thread that never entered Dart."""
    result = []
    thread = threading.Thread(
        target=lambda: result.append(len(pa.Array._import_from_c(array, schema))))
    thread.start()
    thread.join()
    return str(result[0])


def import_and_drop(array, schema):
    return str(len(pa.Array._import_from_c(array, schema)))
