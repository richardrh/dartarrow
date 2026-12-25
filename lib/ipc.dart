/// Apache Arrow IPC streams and files, shaped like PyArrow's `pyarrow.ipc`
/// module. Import with a prefix:
///
/// ```dart
/// import 'package:dartarrow/ipc.dart' as ipc;
///
/// final writer = ipc.newStream(table.schema)..writeTable(table);
/// final bytes = writer.close();
/// final roundTrip = ipc.openStream(bytes).readAll();
/// ```
///
/// Readers take bytes, a path or a `File`, and read a file message by
/// message; [readStreamAsync] decodes a chunked byte stream. They return
/// zero-copy views over uncompressed bodies, decode LZ4_FRAME and ZSTD
/// bodies, metadata V4 and V5, legacy framing and big-endian data, and are
/// bounded by [IpcLimits]. Writers collect bytes in memory or write each
/// message to a path, `File` or `IOSink`, with the [IpcWriteOptions]
/// compression, metadata version, framing and dictionary delta choices.
///
/// [IpcLimits] bound decoding work and allocations inside the reader. They
/// do not bound later materialization (`toDartList`, `asDart`,
/// `combineChunks`) of run-end encoded, dictionary or view columns that
/// share values, and they are not a substitute for process isolation.
///
/// Errors: malformed input raises [FormatException] (or [ArrowInvalid] where
/// PyArrow raises it); valid input using an unsupported feature (unknown
/// types or codecs) raises [UnsupportedError]. Writers raise
/// [UnsupportedError] for types without a standard IPC encoding (binding
/// `int128`/`uint128`), [ArrowInvalid] for a dictionary replaced in a file
/// and [ArgumentError] for invalid input such as a mismatched batch schema.
library dartarrow_ipc;

import 'src/core.dart';

export 'src/core.dart'
    show
        Alignment,
        IpcLimits,
        IpcReadOptions,
        IpcStats,
        IpcWriteOptions,
        Message,
        MessageReader,
        MetadataVersion,
        ReadStats,
        RecordBatchFileReader,
        RecordBatchFileWriter,
        RecordBatchIpcSerialize,
        RecordBatchStreamReader,
        RecordBatchStreamWriter,
        RecordBatchWithMetadata,
        SchemaIpcSerialize,
        WriteStats,
        getRecordBatchSize,
        newFile,
        newStream,
        openFile,
        openStream,
        readMessage,
        readRecordBatch,
        readStreamAsync;

/// Reads a schema from a serialized Schema message (bytes or a `Buffer`) or
/// a [Message], as PyArrow's `ipc.read_schema`.
Schema readSchema(Object source, {IpcLimits limits = const IpcLimits()}) =>
    readIpcSchema(source, limits: limits);
