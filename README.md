# dartarrow

A PyArrow-style API for [Apache Arrow](https://arrow.apache.org/) in pure Dart.

If you know `pyarrow`, the core will feel familiar: `pa.array`, `pa.schema`,
`pa.table`, `ipc.openStream`. Same object model, Dart spelling, same results:
behaviour is checked against PyArrow 26 itself. No native library; the only
runtime dependencies are pure Dart compression and time zone packages.

It covers PyArrow's core module, `pyarrow.types`, Arrow IPC, Feather,
Parquet, ORC, CSV and JSON files, joins, `group_by`,
every function of `pyarrow.compute`, and datasets over many files.

[Guide](https://richardrh.github.io/dartarrow/) ·
[API reference](https://richardrh.github.io/dartarrow/api/) ·
[PyArrow parity](doc/pyarrow-api-parity.md) ·
[Changelog](CHANGELOG.md)

## Install

```sh
dart pub add dartarrow
```

## Usage
The API looks like PyArrow but in Dart.

```dart
import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;

void main() {
  final values = pa.array([10, null, 30], type: pa.int32());
  print(values[1].isValid);            // false: a typed int32 null Scalar
  print(values.slice(1, 2).toDartList()); // [null, 30]

  final table = pa.table({
    'id': pa.chunkedArray([values.slice(0, 1), values.slice(1)]),
  });

  // Arrow IPC round trip (format V5, in memory)
  final bytes = (ipc.newStream(table.schema)..writeTable(table)).close();
  print(ipc.openStream(bytes).readAll().numRows); // 3
}
```

Compute functions and grouping:

```dart
import 'package:dartarrow/compute.dart' as pc;

final orders = pa.table({'city': ['Oslo', 'Rome', 'Oslo'], 'price': [10, 4, 7]});
pc.sum(orders.column('price')).asDart();                       // 21
orders.filter(pc.greater(orders.column('price'), 5));          // 2 rows
orders.groupBy('city').aggregate([('price', 'sum')]);          // Oslo 17, Rome 4
final cities = pa.table({'city': ['Oslo'], 'country': ['Norway']});
orders.join(cities, 'city', joinType: 'inner');                // the 2 Oslo rows
```

Reading Parquet files, from a path or bytes:

```dart
import 'package:dartarrow/parquet.dart' as pq;

final sales = pq.readTable(
  'sales.parquet',
  columns: ['city', 'price'],
  filters: [('year', '>=', 2024)],
);

final big = pq.ParquetFile('big.parquet');   // one row group in memory at a time
for (final batch in big.iterBatches(batchSize: 10000)) {
  print(batch.numRows);
}
big.close();

pq.writeTable(sales, 'copy.parquet', compression: 'zstd');
```

Many files as one table, where only the files, row groups and columns that
matter are read:

```dart
import 'package:dartarrow/dataset.dart' as ds;

ds.writeDataset(sales, 'sales', format: 'parquet',
    partitioning: ['year'], partitioningFlavor: 'hive');   // sales/year=2024/...

final data = ds.dataset('sales', partitioning: 'hive');
data.toTable(
  columns: ['city', 'price'],
  filter: (pc.field('year') >= 2024) & pc.field('city').isin(['Oslo', 'Rome']),
);
```

CSV and line-delimited JSON, with PyArrow's options:

```dart
import 'package:dartarrow/csv.dart' as csv;
import 'package:dartarrow/ndjson.dart' as json;

final people = csv.readCsv('people.csv.gz');
csv.writeCsv(people, 'out.csv');
final events = json.readJson('events.jsonl');
```

Fast access to the numbers in a column, and building columns row by row:

```dart
final ids = pa.array([1, 2, 3]).toTypedList() as Int64List; // a view, no copy

final rows = pa.RecordBatchBuilder(
  pa.schema([pa.field('id', pa.int64()), pa.field('name', pa.string())]),
);
rows
  ..append({'id': 1, 'name': 'Ada'})
  ..append([2, null]);
final batch = rows.finish();
```

More in [`example/`](example/).

## Features

| Area | Support |
| --- | --- |
| Types | All standard Arrow logical types: primitives, decimals 32–256, UTF-8/binary (incl. views), temporal, intervals, lists, structs, maps, unions, run-end, dictionaries, extensions (user-defined, registered, plus `uuid`, `json`, `bool8`, `opaque`) |
| Objects | `Array`, `Scalar`, `Schema`, `Field`, `RecordBatch`, `ChunkedArray`, `Table`, `Buffer`, `Codec`, printed exactly as PyArrow prints them |
| Host data | `toTypedList` views as `Int64List`, `Float64List`, ...; `ArrayBuilder` and `RecordBatchBuilder` |
| Operations | `cast` (PyArrow's full cast table, IANA time zones), `take`, `filter`, `sort`/`sortBy`, `unique`, `valueCounts`, `dictionaryEncode`, `fillNull`, `dropNull`, `index`, column editing, `concatTables`, `unifySchemas`, `flatten` |
| Compute | Every function of `pyarrow.compute`: arithmetic, rounding and math, comparisons and logic, string, regular expression and temporal functions, conditions, set lookup, sorting, ranking, cumulative, nested and statistical functions, with Arrow's type promotion, and `Table.groupBy(...).aggregate(...)` with 18 functions |
| Joins | `Table.join` with all eight join types over one or more keys, and `Table.joinAsof` for the nearest key |
| IPC | Arrow IPC streams and files over bytes, paths, sinks and sockets, one batch in memory at a time; LZ4 and ZSTD compression, delta dictionaries, custom metadata, messages; reads V4, V5 and big-endian data |
| Feather | Reads V1 and V2, writes V2 |
| C Data Interface | `package:dartarrow/arrow_c.dart`: import without copying and export of types, arrays, batches and streams, to exchange data with DuckDB, Polars or PyArrow in the same process |
| Parquet | Reading and writing every type, nesting and encoding PyArrow supports, with Snappy, GZIP, ZSTD and LZ4; column selection, row filters that skip row groups by their statistics, page indexes, checksums, Bloom filters, metadata |
| Datasets | `package:dartarrow/dataset.dart`: directories of Parquet, IPC, Feather, CSV, JSON or ORC files with directory, Hive or file name partitioning; filters as expressions; partitioned writing. `package:dartarrow/fs.dart`: local files, sub-directories, and any storage by extending `FileSystem` |
| ORC | `package:dartarrow/orc.dart`: reading and writing every type, with ZLIB, Snappy, LZ4 and ZSTD, statistics and Bloom filters |
| CSV, JSON | Reading with type inference, whole or in batches, and writing CSV; every option of `pyarrow.csv` and `pyarrow.json` |
| Compression | `compress`/`decompress` with lz4, lz4_raw, zstd, snappy and gzip |
| Platforms | Dart VM and native (AOT) on Linux, macOS, Windows, Android and iOS; the web is not supported |

Verified against PyArrow 26.0.0 fixtures (about 30,000 cases), including
IPC interop in both directions, and Parquet files from Apache's
[parquet-testing](https://github.com/apache/parquet-testing) collection.

## Scope

[PyArrow parity](doc/pyarrow-api-parity.md) lists what is missing in the modules
above, the error mapping and every deliberate difference.

Out of scope: numpy, pandas, Tensor/SparseTensor, CUDA, Gandiva,
memory pools, Substrait/Acero, Flight, encrypted Parquet, and S3, GCS, Azure
and HDFS file systems.

## Dart-specific behaviour

- Wide integers use `BigInt`; decimals keep an unscaled `BigInt` and scale, never a `double`.
- `Array` does not implement `Iterable` (its `cast<R>()` clashes with Arrow's `cast(type)`). Use `values.scalars` or `values.toDartList()`.
- `Array.fromBuffers` borrows memory. Keep buffers alive and unmutated while arrays or slices exist.
- IPC readers enforce `IpcLimits`. The defaults (2 GiB per message, and 2^29
  values and 2 GiB of decompressed buffers per read) reject larger inputs with
  a `FormatException` that names the limit; pass `limits:` for bigger data, or
  lower ones for untrusted input. The limits bound decoding work, not what
  `toDartList()` later materializes, so isolate untrusted input.

See [CONTRIBUTING.md](CONTRIBUTING.md) for the PyArrow conformance workflow.

## License

[Apache-2.0](LICENSE)
