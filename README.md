# dartarrow

A PyArrow-style API for [Apache Arrow](https://arrow.apache.org/) in pure Dart.

If you know `pyarrow`, the core will feel familiar: `pa.array`, `pa.schema`,
`pa.table`, `ipc.openStream`. Same object model, Dart spelling, same results:
behaviour is checked against PyArrow 26 itself. No native library; the only
runtime dependencies are pure Dart compression and time zone packages.

It covers PyArrow's core module, `pyarrow.types` and Arrow IPC. Compute,
file formats and datasets are on the way: see [Scope](#scope).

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

More in [`example/`](example/).

## Features

| Area | Support |
| --- | --- |
| Types | All standard Arrow logical types: primitives, decimals 32–256, UTF-8/binary (incl. views), temporal, intervals, lists, structs, maps, unions, run-end, dictionaries, extensions (user-defined, registered, plus `uuid`, `json`, `bool8`, `opaque`) |
| Objects | `Array`, `Scalar`, `Schema`, `Field`, `RecordBatch`, `ChunkedArray`, `Table`, `Buffer`, `Codec`, printed exactly as PyArrow prints them |
| Operations | `cast` (PyArrow's full cast table, IANA time zones), `take`, `filter`, `sort`/`sortBy`, `unique`, `valueCounts`, `dictionaryEncode`, `fillNull`, `dropNull`, `index`, column editing, `concatTables`, `unifySchemas`, `flatten` |
| IPC | Arrow IPC V5 streams and files over in-memory bytes, zero-copy reads, LZ4_FRAME and ZSTD decompression; writes are uncompressed |
| Compression | `compress`/`decompress` with lz4, lz4_raw, zstd, snappy and gzip |
| C ABI | `CArrowSchema`, `CArrowArray`, `CArrowArrayStream` struct layouts via `dart:ffi` (`arrow_c.dart`) |
| Platforms | Dart VM, dart2js and dart2wasm (ZSTD IPC decompression and `arrow_c.dart` are VM-only) |

Verified against PyArrow 26.0.0 fixtures (about 12,000 cases), including
IPC interop in both directions.

## Scope

Not here yet, in planned order:

1. IPC completeness: write compression and options, footer and message
   metadata, `read_schema`/`serialize`, message readers, streaming from files
   and sockets, Feather.
2. `pyarrow.compute`: the function registry, expressions, aggregation,
   `group_by` and joins.
3. CSV, line-delimited JSON and Parquet.
4. Filesystems, datasets and ORC.
5. C Data Interface import/export (`arrow_c.dart` only declares the structs).

Out of scope: numpy, pandas, Tensor/SparseTensor, CUDA, Gandiva, HDFS,
memory pools, Substrait/Acero and Flight.

[PyArrow parity](doc/pyarrow-api-parity.md) lists the status per PyArrow
module, the error mapping and every deliberate difference.

## Dart-specific behaviour

- Wide integers use `BigInt`; decimals keep an unscaled `BigInt` and scale, never a `double`.
- `Array` does not implement `Iterable` (its `cast<R>()` clashes with Arrow's `cast(type)`). Use `values.scalars` or `values.toDartList()`.
- `Array.fromBuffers` borrows memory. Keep buffers alive and unmutated while arrays or slices exist.
- IPC readers enforce `IpcLimits`. The defaults (about one million rows per
  array, four million values and 256 MiB of decompressed buffers per read)
  reject larger inputs with a `FormatException` that names the limit; pass
  `limits:` for bigger trusted data. The limits bound decoding work, not what
  `toDartList()` later materializes, so isolate untrusted input.
- Under dart2js, integers beyond 2^53 are returned as `BigInt`, and
  whole-number doubles such as `1.0` are indistinguishable from integers, so
  `pa.array([1.0])` infers `int64` there. Pass an explicit type when it matters.

See [CONTRIBUTING.md](CONTRIBUTING.md) for the PyArrow conformance workflow.

## License

[Apache-2.0](LICENSE)
