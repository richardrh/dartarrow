# PyArrow parity

Target: Apache Arrow / PyArrow **26.0.0**. Goal: every call that is valid in
PyArrow gives PyArrow's result and raises the matching error class, except
for the deliberate differences listed below. Python-only features (numpy,
pandas, Tensor/SparseTensor), native-only ones (CUDA, Gandiva, HDFS, memory
pools) and Substrait/Acero and Flight are out of scope.

## Status by PyArrow module

| PyArrow | dartarrow | State |
| --- | --- | --- |
| `pyarrow` core: types, `Field`, `Schema`, `Array`, `Scalar`, `ChunkedArray`, `RecordBatch`, `Table`, `Buffer`, `Codec` | `package:dartarrow/arrow.dart` | Done |
| `pyarrow.types` | `package:dartarrow/types.dart` | Done |
| `pyarrow.ipc` | `package:dartarrow/ipc.dart` | Done, except tensors |
| `pyarrow.feather` | `package:dartarrow/feather.dart` | Done, except writing V1 |
| `pyarrow.compute` | `package:dartarrow/compute.dart` | Every function of `list_functions()` except `hash_*`, which `Table.group_by` uses, and expressions, without Substrait |
| `pyarrow.parquet` | `package:dartarrow/parquet.dart` | Reading and writing files: done, with `write_to_dataset`, without encryption, content-defined chunking and `metadata_collector` |
| `pyarrow.csv` | `package:dartarrow/csv.dart` | Done |
| `pyarrow.json` | `package:dartarrow/ndjson.dart` | Done; `json.dart` is this package's own codec |
| `pyarrow.orc` | `package:dartarrow/orc.dart` | Done |
| `pyarrow.dataset` | `package:dartarrow/dataset.dart` | Done |
| `pyarrow.fs` | `package:dartarrow/fs.dart` | Local and sub-directory file systems, and `FileSystem` to extend, as `PyFileSystem` is with a handler; not S3, GCS, Azure and HDFS |
| C Data Interface import/export (`_import_from_c`, `_export_to_c`) | `package:dartarrow/arrow_c.dart` | Done, without PyCapsules and the device interface |

## Spelling

Import `package:dartarrow/arrow.dart` as `pa`. snake_case becomes
camelCase and keyword arguments become named parameters
(`cast(type, safe: false)`, `sortBy('a', nullPlacement: 'at_start')`).
Names that clash with Dart keywords or builtins get a suffix: `boolType()`,
`nullType()`, `listType(...)`, `mapType(...)`, `jsonType()`. Python
conversions are `toDartList`/`toDartMap`/`fromDartList`/`fromDartMap`
(`to_pylist`, `to_pydict`, ...). `str(obj)` is `toString()`; `to_string(...)`
with options is `toArrowString(...)`. Python tuples are Dart records:
`sortBy([('a', 'descending'), ('b', 'ascending', 'at_start')])`.

`Array` and `ChunkedArray` expose a lazy `.scalars` iterable instead of
implementing `Iterable`, because `Iterable.cast<R>()` clashes with Arrow's
`cast(type)`.

## Errors

Each PyArrow exception class maps to one Dart class; subclasses are kept:

| PyArrow | Dart |
| --- | --- |
| `ArrowInvalid` | `ArrowInvalid` (an `ArgumentError`) |
| plain `ValueError` from pyarrow's Python layer | `ArgumentError` |
| `ArrowTypeError`, `TypeError` | `ArrowTypeError` (an `ArgumentError`) |
| `ArrowIndexError`, `IndexError` | `RangeError` |
| `ArrowKeyError`, `KeyError` | `ArgumentError` |
| `ArrowNotImplementedError` | `ArrowNotImplementedError` (an `UnsupportedError`) |

IPC readers report malformed input as `FormatException`.

## Dart host types

- Wide integers are `BigInt`; decimals are `DecimalValue` (unscaled `BigInt`
  and scale), never `double`.
- `DateTime` is an instant: a timestamp column stores that instant, so a
  local `DateTime` is not a naive wall-clock value as a naive Python
  `datetime` is. Date columns store the `DateTime`'s own calendar date.
- `Scalar.asDart()` gives `DateTime`/`Duration` where exactly representable
  and `TemporalValue` otherwise; `Scalar.value` is the raw counter.
- Map scalars convert to a `List` of `(key, value)` records; intervals to
  `IntervalValue`.

## Deliberate differences

Where PyArrow's behaviour is a bug, depends on Python, or cannot be
expressed in Dart, dartarrow does something else:

- **Printing.** `toString()` of a nanosecond time, timestamp or duration
  scalar with a sub-microsecond part prints all nine digits; PyArrow's
  `str()` raises because Python's `datetime` stops at microseconds.
- **Equality.** Only `DataType`, `Field`, `Schema` and `Scalar` define `==`;
  compare arrays, chunked arrays, batches and tables with `equals`.
- **Array arguments.** `Array.take`, `Array.filter` and `Array.fillNull`
  reject a `ChunkedArray` argument (PyArrow returns a `ChunkedArray`); call
  the method on `chunkedArray([array])` instead. Struct arrays flatten with
  `flattenFields()`, since `flatten()` returns one `Array`.
- **Supersets.** These work here where PyArrow raises
  `ArrowNotImplementedError`: integer to dictionary casts; dictionary
  unification with null or nested values in `concatArrays`/`combineChunks`;
  `take`, `filter` and `fillNull` on view and run-end encoded arrays; `sort`
  on views and float16; `unique`, `valueCounts`, `dictionaryEncode` and
  `index` on nested types; an empty Dart list as indices or mask.
- **PyArrow bugs not reproduced.** `dropColumns(['a', 'a'])` drops `a`
  once (PyArrow drops an unrelated column); hashing a `string_view` keeps
  nulls (PyArrow turns them into `""`); union `typeCodes`/`offsets` honour
  the slice offset; `nulls(-1)` raises `ArrowInvalid`; `from_arrays`
  constructors reject out-of-range offsets and short masks instead of
  building invalid arrays; time values outside one day are rejected;
  date64 from a pre-1970 `DateTime` stores its calendar date (PyArrow
  truncates toward the epoch); `take` on a zero-column table returns one row
  per index; `decompress` with a wrong `decompressedSize` raises
  `FormatException` (PyArrow pads with uninitialized bytes);
  `Codec('lz4_raw').compressionLevel` is the real level (PyArrow: INT_MIN);
  `RecordBatch.fromStructArray` applies parent nulls to union and run-end
  encoded children (PyArrow aborts or ignores them).
- **Compute.** `and_`/`or_` are `and`/`or`. Groups are numbered strictly by
  first occurrence; PyArrow's hash table sometimes numbers them slightly
  differently. A time of day plus or minus a duration ignores null slots;
  PyArrow range-checks the arbitrary bytes beneath them. `variance` and
  `stddev` can differ in the last digits. `groupBy` has no `use_threads`:
  it is always single-threaded, so `first` and `last` always work.
- **NumPy.** `to_numpy` is `toTypedList`, which returns a Dart typed list.
  Temporal arrays with nulls, which NumPy shows as NaT, raise `ArrowInvalid`;
  strings, decimals and nested types raise `ArrowTypeError`. `ArrayBuilder`
  and `RecordBatchBuilder` have no PyArrow counterpart beyond
  `StringBuilder`.
- **ORC.** LZO is not supported. An unknown column name is an
  `ArgumentError`, where PyArrow raises `OSError`. `stripeSize` measures the
  Arrow data, so stripes end at other rows than PyArrow's; `batchSize` and
  `paddingTolerance` have no effect. Any `compressionBlockSize` works, and
  `writeTable` also takes a `RecordBatch`. Files name the C++ writer, as
  PyArrow's do, so that readers treat them the same. Slices of struct
  columns are written correctly, where PyArrow 26 ignores the offset.
- **Math and vector functions.** Trigonometric, exponential and statistical
  results can differ in the last digits, more so for float32, which is
  computed as float64 and rounded. The order that PyArrow leaves open is
  stable here: ties in `selectKUnstable` and both sides of
  `partitionNthIndices`, which PyArrow 26 gets wrong for chunked arrays.
  `callFunction('random', [n], options)` takes the length as its argument and
  uses Dart's generator. `CastOptions` maps its flags to safe or unsafe casts
  of the conversions they govern.
- **CSV and JSON.** Reading is serial, so `useThreads` has no effect, except
  that `InvalidRow.number` is null with it, as in PyArrow. Encodings are
  UTF-8, Latin-1 and ASCII, and compressed paths `.gz`, `.lz4` and `.zst`. A
  null `quoteChar` or `escapeChar` is PyArrow's `False`.
- **String functions.** Patterns that match the empty string work in
  `splitPatternRegex` and `replaceSubstring`, where PyArrow 26 does not
  return. `binaryJoinElementWise` with `nullHandling: 'skip'` gives `''` for
  a row of nulls, which PyArrow drops from the result, and `binarySlice` with
  a step beyond the input is not zero-filled. In regular expressions `\C` is
  a code point, not a byte, and `(?i)` on part of a pattern covers simple
  upper and lower case only.
- **Temporal functions.** `monthIntervalBetween` and
  `dayTimeIntervalBetween` give results that Python cannot hold and PyArrow
  raises `KeyError` for. Rounding to a multiple of 0 raises `ArrowInvalid`;
  PyArrow 26 crashes. Only the `C` locale exists. Before a zone's first
  transition (New York before 1883) offsets may differ, because the time zone
  data does.
- **C Data Interface.** Export copies buffers into native memory, since Dart
  cannot pin its heap, and copies every batch of a stream at once. Imported
  memory is released after a garbage collection, and not at all if the
  isolate exits first. An unregistered extension type is imported as its
  storage type; field metadata keeps the annotation.
- **Expressions.** Dart fixes the result of `==` to a `bool`, so comparisons
  are `equal` and `notEqual`; the other operators are PyArrow's. `field`
  takes a list for a path into structs. Options are always printed, also
  those PyArrow leaves out because they were not given.
- **Datasets.** Files are read one after the other, in order. A row group is
  skipped if its bounds exclude a value even if it has nulls, which PyArrow 26
  reads. Partitioning by file name also works with field names only, where
  PyArrow 26 finds no values. `count_rows` by an expression that is not a
  condition raises; PyArrow 26 returns a wrong number. An iterable of batches
  can be written but not opened as a dataset.
- **Joins.** Rows come in left row order, each with its matches in right row
  order, then unmatched right rows; PyArrow's order is unspecified. Payload
  columns may be of any type, where PyArrow refuses nested ones. There is no
  `use_threads`, and keys are names, not indices.
  `joinAsof` checks the order of every row, where PyArrow can miss the last
  one, and a null `by` key matches only null.
- **Parquet.** Reading is single-threaded and synchronous, from a path or
  bytes. `readTable` gives one chunk per row group. `filters` may also name struct fields (`'point.x'`).
  Page indexes and Bloom filters are written but not used for reading. Pages
  end at other rows than in PyArrow's files. Statistics of dictionary columns
  leave out values that only null slots refer to, and an `ARROW:schema` key
  in the schema metadata is dropped, since PyArrow cannot read its own file
  with one. An unknown codec name is an `ArgumentError`. Brotli, LZO, ALP, encryption and
  12-byte timestamps raise `ArrowNotImplementedError`. Data pages without
  values are skipped, as the format requires; PyArrow 26 stops at them and
  drops the rows that follow. Dictionaries nested in other types are read
  from files of several row groups, which PyArrow rejects.
- **Float to decimal** rounds the exact binary value; PyArrow's result can
  differ in the last digits of very large unscaled values (seen from about 1e28 up).
- **Unspecified results.** Unsafe out-of-range float to integer casts wrap
  modulo 2^bitWidth, out-of-range float to decimal gives 0, and decimals
  narrowed beyond their precision raise `ArrowInvalid`; PyArrow's results
  there are undefined.
- **Time zones** come from `package:timezone`, which has no local mean time
  before a zone's first transition (e.g. Asia/Kathmandu in 1900).
- **String to float32/float16** rounds through the nearest double, so a
  string within a hair of a rounding midpoint can be one step off.
- **Compression.** Brotli and bz2 are unavailable (`Codec.isAvailable`
  false, `ArrowNotImplementedError`); levels outside libcompress's range are
  clamped. Compressed bytes differ from PyArrow's but decompress in both.
- **Metadata.** `ByteMetadata` also accepts `String` keys in `[]`,
  `containsKey` and `containsValue`, looking them up by their UTF-8 bytes.
- **IPC.** Truncated input is a `FormatException`, where PyArrow raises
  `ArrowInvalid`, or `EOFError` for an empty message. Big-endian data is
  always swapped: `ensureNativeEndian: false` raises. `readRecordBatch`
  cannot read dictionary columns. `getRecordBatchSize` differs by a few bytes
  because the metadata is laid out differently. `readStreamAsync` has no
  counterpart in PyArrow. `feather.readTable(columns: [2, 0])` works, where
  PyArrow 26 raises `IndexError`. The default `IpcLimits` reject more than
  2 GiB per message, or 2^29 values or 2 GiB decompressed per read, which
  PyArrow accepts: pass larger `limits:`.
- **Predicates.** `types.isIntegerValue(true)` is false: a Dart `bool` is
  not an `int` as a Python `bool` is.

## Evidence

Every behaviour is checked against fixtures generated by pinned PyArrow
26.0.0 (`tool/conformance/requirements.txt`); Dart never generates its own
expectations. CI regenerates every fixture and fails on any change.

| Oracle | Cases | Covers |
| --- | --- | --- |
| `generate_fixtures.py` → `dart_probe.dart --require-full` | 300 | Physical layouts of every type family, slices, foreign buffers |
| `generate_api_fixtures.py` → `api_probe.dart` | 219 | Construction, inference, scalars, schemas, tables, metadata |
| `oracle_compute_math.py`, `oracle_compute_vector.py` | 5,765, and the result type of every function for 48 types | Rounding, math, conditions, set lookup, sorting, cumulative, nested and statistical functions |
| `oracle_compute_strings.py` | 3,651 values and 780 type combinations | String and binary functions over types, options, multi-byte text, patterns and errors |
| `oracle_compute_temporal.py` | 2,169 | Temporal functions over types, units, zones, options, nulls and errors |
| `oracle_csv.py`, `oracle_ndjson.py` | 883 | Reading and writing with every option, inference, block boundaries, conversions and errors |
| `oracle_parquet_statistics.py` | 314 | Column statistics, row groups skipped by filters, page checksums |
| `parquet_interop.py` | 894 and random tables | PyArrow reads Parquet files written by Dart and compares them with its own |
| `oracle_orc.py` | 299 read, 40 write | ORC files over types, encodings, compression, nesting, selection, and files of other writers from Apache's repository |
| `orc_interop.py` | 128 | PyArrow reads ORC files written by Dart |
| `oracle_ipcfull.py` | 141 | IPC options, versions, dictionaries, metadata, messages, big-endian files, Feather and argument errors |
| `arrow_ipc_interop.py` | 90 + 544 | Dart reads every PyArrow IPC file; PyArrow reads every Dart-written file, in each compression, version and framing |
| `c_data_interop.py` | 65 (live) | PyArrow in the same process exchanges structs both ways |
| `oracle_types.py` | 2,335 | Printing of every type and object, introspection, predicates, extension types |
| `oracle_semantics.py` | 6,339 | Host coercion matrix, inference, full cast matrix, time zones, error classes |
| `oracle_tabular.py` | 1,961 | Column editing, concat/unify promote options, `nbytes`, buffers, codecs |
| `oracle_arrayops.py` | 659 | Array/ChunkedArray selection, sorting, hashing, accessors, `from_arrays` |
| `oracle_compute.py` | 3,238 values and 15,744 type combinations | Arithmetic, comparisons, logic, aggregates and `group_by`, with the result type of every function for every input type |
| `oracle_dataset.py` | 939 | Expressions, partitioning, discovery, scans with filters and selection in every format, partitioned writing |
| `oracle_fs.py` | 89 | File system operations and their errors |
| `oracle_join.py` | 1,228 | Join types over key and payload types, naming, errors and random tables, and as-of joins |
| `oracle_parquet.py` | 830 | Parquet files over types, encodings, compression, page formats, random nesting, selection and filters, and files of other writers from Apache's parquet-testing |
| `oracle_selection.py` | 147 | Table/RecordBatch `take`, `filter`, `sortBy`, `dropNull` |

Error classes come from `tool/conformance/arrow_errors.py` (Python side) and
`test/support/arrow_error_class.dart` (Dart side), so every oracle maps an
exception the same way. Cases that differ by design are listed in the
oracle tests next to their reason and pinned by contract tests.
