part of 'core.dart';

// Apache Arrow IPC (columnar format version V5) streams and files.
//
// Implements the encapsulated message format, the streaming format and the
// random-access file format with metadata from `Schema.fbs`, `Message.fbs`
// and `File.fbs`, produced and parsed by a small in-tree FlatBuffers codec.
// Uncompressed bodies are read as zero-copy views; LZ4_FRAME/ZSTD bodies are
// decoded and written with `libcompress`.

/// Resource limits applied while decoding untrusted IPC input.
///
/// Defaults admit ordinary data up to about 2 GiB per message and per read
/// of compressed buffers. A tiny compressed input can expand that far, so
/// services decoding untrusted input should pass lower limits; larger trusted
/// data needs higher ones. Every breach raises a [FormatException] naming the
/// `IpcLimits` field, its configured value and the offending value.
///
/// The limits bound decoding work and allocations inside the reader. They
/// do not bound later materialization (`toDartList`, `asDart`,
/// `combineChunks`) of run-end encoded, dictionary or view columns that
/// share values, and they are not a substitute for process isolation.
final class IpcLimits {
  /// Creates limits; every bound is inclusive.
  const IpcLimits({
    this.maxDepth = 64,
    this.maxFields = 10000,
    this.maxRows = 1 << 29,
    this.maxValues = 1 << 29,
    this.maxBuffers = 1 << 16,
    this.maxMessageBytes = 2 << 30,
    this.maxDictionaries = 1024,
    this.maxBatches = 1 << 20,
    this.maxDecompressedBytes = 2 << 30,
  });

  /// Maximum type nesting depth.
  final int maxDepth;

  /// Maximum number of fields (including nested children) in a schema.
  final int maxFields;

  /// Maximum length of any single array node (and of a delta-merged
  /// dictionary).
  final int maxRows;

  /// Maximum total of all field node lengths decoded by one read (a stream
  /// reader, or one file `getBatch`/`readAll` call plus the file's
  /// dictionaries). Bounds decoding work and allocations inside the reader,
  /// including for layouts (such as Null or run-end encoded) whose wire size
  /// is independent of their logical length.
  final int maxValues;

  /// Maximum number of field nodes or buffers in one message.
  final int maxBuffers;

  /// Maximum size of a message's metadata, body, decompressed body or file
  /// footer; also bounds the bytes of metadata strings decoded from one
  /// message and the bytes referenced by one message's view columns.
  final int maxMessageBytes;

  /// Maximum number of dictionary batches.
  final int maxDictionaries;

  /// Maximum number of record batches.
  final int maxBatches;

  /// Maximum total size of decompressed buffers produced by one read (a
  /// stream reader, or one file `getBatch`/`readAll` call plus the file's
  /// dictionaries). Uncompressed bodies are zero-copy views and are not
  /// counted.
  final int maxDecompressedBytes;
}

/// A [FormatException] for [value] (described by [what]) breaching the
/// `IpcLimits` field [name] configured as [limit].
FormatException _ipcLimitError(
  String what,
  int value,
  String name,
  int limit,
) => FormatException(
  '$what $value exceeds IpcLimits.$name ($limit); pass larger IpcLimits '
  'to openStream/openFile for trusted input',
);

/// Opens an Arrow IPC stream, like PyArrow's `ipc.open_stream`.
///
/// [source] is bytes (`Uint8List` or [Buffer]), a path or a [File]; a file
/// is read message by message as batches are requested, never whole. The
/// schema message is decoded immediately. Malformed input raises
/// [FormatException] or [ArrowInvalid]; valid but unsupported input raises
/// [UnsupportedError].
RecordBatchStreamReader openStream(
  Object source, {
  IpcReadOptions? options,
  IpcLimits limits = const IpcLimits(),
}) {
  final input = _ipcSource(source);
  try {
    return _ipcGuard(() {
      final messages = _IpcMessageCursor(input, 0, limits);
      final first = messages.next();
      if (first == null || first.headerType != _ipcHeaderSchema) {
        throw const FormatException(
          'IPC stream must begin with a Schema message',
        );
      }
      return RecordBatchStreamReader._(
        _IpcReadState(_ipcReadSchema(first.header, limits), limits, options),
        messages,
      );
    });
  } catch (_) {
    input.close();
    rethrow;
  }
}

/// Reads an Arrow IPC stream arriving in chunks (a socket, an HTTP body),
/// decoding each record batch as soon as its bytes are in.
///
/// Errors are those of [openStream], delivered through the stream.
Stream<RecordBatch> readStreamAsync(
  Stream<List<int>> input, {
  IpcReadOptions? options,
  IpcLimits limits = const IpcLimits(),
}) async* {
  final bytes = _IpcAsyncInput(input);
  try {
    Future<_IpcMessage?> next() async {
      final prefix = await bytes.read(4);
      if (prefix == null) return null;
      var length = _ipcInt32At(prefix);
      if (length == -1) length = _ipcInt32At(await bytes.need(4));
      if (length == 0) return null;
      _ipcCheckMetadataLength(length, limits);
      final metadata = await bytes.need(length);
      final (root, bodyLength) = _ipcGuard(
        () => _ipcParseRoot(metadata, limits),
      );
      _ipcCheckBodyLength(bodyLength, limits);
      final body = await bytes.need(bodyLength);
      return _ipcGuard(() => _ipcMessage(root, metadata, body));
    }

    final first = await next();
    if (first == null || first.headerType != _ipcHeaderSchema) {
      throw const FormatException(
        'IPC stream must begin with a Schema message',
      );
    }
    final state = _ipcGuard(
      () =>
          _IpcReadState(_ipcReadSchema(first.header, limits), limits, options),
    );
    final budget = _IpcValueBudget(limits);
    while (true) {
      final message = await next();
      if (message == null) break;
      final batch = _ipcGuard(() => state.acceptStreamMessage(message, budget));
      if (batch != null) yield batch.batch;
    }
  } finally {
    await bytes.cancel();
  }
}

/// Bytes taken from a chunked stream in exact amounts.
final class _IpcAsyncInput {
  _IpcAsyncInput(Stream<List<int>> stream) : _chunks = StreamIterator(stream);
  final StreamIterator<List<int>> _chunks;
  List<int> _pending = const [];
  int _offset = 0;

  /// [count] bytes, or null when the input ends before the first of them.
  Future<Uint8List?> read(int count) async {
    if (count == 0) return Uint8List(0);
    final out = BytesBuilder();
    while (out.length < count) {
      if (_offset == _pending.length) {
        if (!await _chunks.moveNext()) {
          if (out.isEmpty) return null;
          throw const FormatException('Truncated Arrow IPC stream');
        }
        _pending = _chunks.current;
        _offset = 0;
        continue;
      }
      final take = math.min(count - out.length, _pending.length - _offset);
      out.add(_pending.sublist(_offset, _offset + take));
      _offset += take;
    }
    return out.takeBytes();
  }

  /// [count] bytes; the input ending first is a [FormatException].
  Future<Uint8List> need(int count) async =>
      await read(count) ??
      (throw const FormatException('Truncated Arrow IPC stream'));

  Future<void> cancel() => _chunks.cancel();
}

/// Opens an Arrow IPC file (`ARROW1` magic plus footer), like PyArrow's
/// `ipc.open_file`.
///
/// [source] is bytes, a [Buffer], a path or a [File]; a file is read by
/// block as batches are requested. The footer, schema and dictionaries are
/// decoded immediately; record batches on demand by
/// [RecordBatchFileReader.getBatch].
RecordBatchFileReader openFile(
  Object source, {
  IpcReadOptions? options,
  IpcLimits limits = const IpcLimits(),
}) {
  final input = _ipcSource(source);
  try {
    return _ipcGuard(() {
      final (footer, dataLength) = _ipcReadFooter(input, limits);
      final schemaTable = footer.table(1);
      if (schemaTable == null) {
        throw const FormatException('IPC file footer has no schema');
      }
      final state = _IpcReadState(
        _ipcReadSchema(schemaTable, limits),
        limits,
        options,
      );
      final budget = _IpcValueBudget(limits);
      final dictionaryBlocks = _ipcBlocks(
        footer,
        2,
        'maxDictionaries',
        limits.maxDictionaries,
      );
      final batchBlocks = _ipcBlocks(
        footer,
        3,
        'maxBatches',
        limits.maxBatches,
      );
      _ipcCheckDisjointBlocks([...dictionaryBlocks, ...batchBlocks]);
      for (final block in dictionaryBlocks) {
        final message = _ipcReadBlock(input, dataLength, block, limits);
        if (message.headerType != _ipcHeaderDictionaryBatch) {
          throw const FormatException(
            'Dictionary block has wrong message type',
          );
        }
        state.acceptDictionary(message, budget, allowReplacement: false);
      }
      return RecordBatchFileReader._(
        state,
        input,
        dataLength,
        batchBlocks,
        budget,
        _ipcByteMetadata(footer, 4),
      );
    });
  } catch (_) {
    input.close();
    rethrow;
  }
}

/// Creates an Arrow IPC stream writer for [schema], like PyArrow's
/// `ipc.new_stream`.
///
/// Without [sink] the bytes are collected in memory and returned by
/// [RecordBatchStreamWriter.close]. A [sink] (a path, a [File] or a
/// `Sink<List<int>>` such as an `IOSink`) receives each message as it is written, so batches are not
/// held in memory; a path or [File] is created or truncated and closed by
/// `close`, another sink is left open for the caller to close.
///
/// Throws [UnsupportedError] for types without a standard IPC encoding
/// (binding `int128`/`uint128`, stacked extensions, dictionary of extension
/// or dictionary values). As in PyArrow, field metadata using the reserved
/// `ARROW:extension:*` keys is written as is and turns the field into that
/// extension type when read back.
RecordBatchStreamWriter newStream(
  Schema schema, {
  Object? sink,
  IpcWriteOptions? options,
}) => RecordBatchStreamWriter._(
  _IpcWriterCore(schema, file: false, options: options, sink: sink),
);

/// Creates an Arrow IPC file writer for [schema], like PyArrow's
/// `ipc.new_file`; [metadata] is stored in the footer. See [newStream] for
/// [sink] and rejected schemas.
RecordBatchFileWriter newFile(
  Schema schema, {
  Object? sink,
  IpcWriteOptions? options,
  Map<Object, Object>? metadata,
}) => RecordBatchFileWriter._(
  _IpcWriterCore(
    schema,
    file: true,
    options: options,
    sink: sink,
    metadata: metadata,
  ),
);

/// Sequential reader of an Arrow IPC stream.
///
/// Iterating yields the remaining record batches once (the reader is a
/// single-pass cursor). Dictionary replacements and deltas apply to the
/// batches that follow them.
final class RecordBatchStreamReader extends Iterable<RecordBatch> {
  RecordBatchStreamReader._(this._state, this._messages)
    : _budget = _IpcValueBudget(_state.limits);

  final _IpcReadState _state;
  final _IpcMessageCursor _messages;
  final _IpcValueBudget _budget;
  bool _done = false;
  (Object, StackTrace)? _failure;

  /// The stream schema (only the included fields, if any were chosen).
  Schema get schema => _state.schema;

  /// The limits applied while decoding.
  IpcLimits get limits => _state.limits;

  /// Messages read so far.
  ReadStats get stats => _state.counts.read();

  /// Decodes the next record batch, or returns null at end of stream.
  ///
  /// A failure is final: later calls throw it again, since the batches after
  /// a lost message could refer to dictionaries it should have replaced.
  RecordBatch? readNextBatch() => readNextBatchWithCustomMetadata()?.batch;

  /// The next record batch with its message's custom metadata, or null at
  /// end of stream.
  RecordBatchWithMetadata? readNextBatchWithCustomMetadata() {
    if (_failure case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    try {
      return _readNext();
    } catch (error, stackTrace) {
      _failure = (error, stackTrace);
      close();
      rethrow;
    }
  }

  RecordBatchWithMetadata? _readNext() => _ipcGuard(() {
    while (!_done) {
      final message = _messages.next();
      if (message == null) {
        close();
        break;
      }
      final batch = _state.acceptStreamMessage(message, _budget);
      if (batch != null) return batch;
    }
    return null;
  });

  /// Reads every remaining batch into a [Table] with [schema].
  Table readAll() =>
      Table.fromBatches(List<RecordBatch>.of(this), schema: schema);

  /// Releases a file source; reading then ends.
  void close() {
    _done = true;
    _messages.source.close();
  }

  @override
  Iterator<RecordBatch> get iterator => _IpcStreamIterator(this);
}

final class _IpcStreamIterator implements Iterator<RecordBatch> {
  _IpcStreamIterator(this._reader);
  final RecordBatchStreamReader _reader;
  RecordBatch? _current;

  @override
  RecordBatch get current => _current ?? (throw StateError('No current batch'));

  @override
  bool moveNext() => (_current = _reader.readNextBatch()) != null;
}

/// Random-access reader of an Arrow IPC file.
final class RecordBatchFileReader {
  RecordBatchFileReader._(
    this._state,
    this._source,
    this._dataLength,
    this._blocks,
    this._dictionaryBudget,
    this.metadata,
  ) : _dictionaryCounts = _state.counts.read() {
    // As in PyArrow, dictionaries count as read with the first batch.
    _state.counts
      ..messages = 1
      ..dictionaries = 0;
  }

  final _IpcReadState _state;
  final _IpcSource _source;
  final int _dataLength;
  final List<_IpcBlock> _blocks;
  final _IpcValueBudget _dictionaryBudget;
  ReadStats? _dictionaryCounts;

  /// The custom metadata of the file footer, or null.
  final ByteMetadata? metadata;

  /// The file schema (only the included fields, if any were chosen).
  Schema get schema => _state.schema;

  /// The limits applied while decoding.
  IpcLimits get limits => _state.limits;

  /// Messages read so far.
  ReadStats get stats => _state.counts.read();

  /// Number of record batches listed in the footer.
  int get numRecordBatches => _blocks.length;

  /// Decodes record batch [index] (0-based); an index out of range is an
  /// [ArgumentError], as PyArrow's `ValueError`.
  RecordBatch getBatch(int index) => getBatchWithCustomMetadata(index).batch;

  /// Record batch [index] with its message's custom metadata.
  RecordBatchWithMetadata getBatchWithCustomMetadata(int index) {
    if (index < 0 || index >= _blocks.length) {
      throw ArgumentError('Batch number $index out of range');
    }
    return _ipcGuard(() => _read(index, _dictionaryBudget.copy()));
  }

  RecordBatchWithMetadata _read(int index, _IpcValueBudget budget) {
    final message = _ipcReadBlock(_source, _dataLength, _blocks[index], limits);
    if (message.headerType != _ipcHeaderRecordBatch) {
      throw const FormatException('Record batch block has wrong message type');
    }
    final batch = _state.decodeBatch(message, budget);
    if (_dictionaryCounts case final counts?) {
      _dictionaryCounts = null;
      _state.counts
        ..messages += counts.numDictionaryBatches
        ..dictionaries += counts.numDictionaryBatches
        ..deltas = counts.numDictionaryDeltas;
    }
    return (batch: batch, customMetadata: message.customMetadata);
  }

  /// Reads every record batch into a [Table] with [schema].
  Table readAll() => _ipcGuard(() {
    final budget = _dictionaryBudget.copy();
    return Table.fromBatches([
      for (var i = 0; i < _blocks.length; i++) _read(i, budget).batch,
    ], schema: schema);
  });

  /// Releases a file source.
  void close() => _source.close();
}

/// Arrow IPC stream writer created by [newStream].
final class RecordBatchStreamWriter {
  RecordBatchStreamWriter._(this._core);
  final _IpcWriterCore _core;

  /// The schema every written batch must match.
  Schema get schema => _core.ipc.schema;

  /// Messages written so far.
  WriteStats get stats => _core.counts.write();

  /// Writes [batch] with [customMetadata] on its message, preceded by any
  /// new, replaced or delta dictionaries. If this throws, nothing is
  /// written and the writer state is unchanged.
  void writeBatch(RecordBatch batch, {Map<Object, Object>? customMetadata}) =>
      _core.writeBatches([(batch, _ipcCustom(customMetadata))]);

  /// Writes the batches of [table], optionally split to [maxChunkSize] rows.
  /// All-or-nothing: if any chunk fails, no chunk is written.
  void writeTable(Table table, {int? maxChunkSize}) =>
      _ipcWriteTable(_core, table, maxChunkSize);

  /// Writes a [RecordBatch] or a [Table], atomically like [writeBatch] and
  /// [writeTable].
  void write(Object data) => _ipcWrite(_core, data);

  /// Appends the end-of-stream marker and returns the stream bytes (empty
  /// when writing to a sink). Further writes throw [StateError]; repeated
  /// calls return the same bytes.
  Uint8List close() => _core.close();
}

/// Arrow IPC file writer created by [newFile].
final class RecordBatchFileWriter {
  RecordBatchFileWriter._(this._core);
  final _IpcWriterCore _core;

  /// The schema every written batch must match.
  Schema get schema => _core.ipc.schema;

  /// Messages written so far.
  WriteStats get stats => _core.counts.write();

  /// Writes [batch] with [customMetadata], preceded by any new or delta
  /// dictionaries. Files cannot replace a dictionary; doing so throws
  /// [ArrowInvalid]. If this throws, nothing is written and the writer state
  /// is unchanged.
  void writeBatch(RecordBatch batch, {Map<Object, Object>? customMetadata}) =>
      _core.writeBatches([(batch, _ipcCustom(customMetadata))]);

  /// Writes the batches of [table], optionally split to [maxChunkSize] rows,
  /// unifying their dictionaries first when the options ask for it.
  /// All-or-nothing: if any chunk fails, no chunk is written.
  void writeTable(Table table, {int? maxChunkSize}) =>
      _ipcWriteTable(_core, table, maxChunkSize);

  /// Writes a [RecordBatch] or a [Table], atomically like [writeBatch] and
  /// [writeTable].
  void write(Object data) => _ipcWrite(_core, data);

  /// Appends the footer and returns the file bytes (empty when writing to a
  /// sink). Further writes throw [StateError]; repeated calls return the
  /// same bytes.
  Uint8List close() => _core.close();
}

ByteMetadata? _ipcCustom(Map<Object, Object>? metadata) =>
    metadata == null ? null : ByteMetadata(metadata);

void _ipcWriteTable(_IpcWriterCore core, Table table, int? maxChunkSize) {
  if (!table.schema.equals(core.ipc.schema)) {
    throw ArgumentError('Table schema does not match writer schema');
  }
  if (core.file && core.options.unifyDictionaries) {
    table = table.unifyDictionaries();
  }
  core.writeBatches([
    for (final batch in table.toBatches(maxChunkSize: maxChunkSize))
      (batch, null),
  ]);
}

void _ipcWrite(_IpcWriterCore core, Object data) => switch (data) {
  RecordBatch() => core.writeBatches([(data, null)]),
  Table() => _ipcWriteTable(core, data, null),
  _ => throw ArgumentError.value(data, 'data', 'Expected RecordBatch or Table'),
};

/// Converts model validation errors raised while decoding into
/// [FormatException]s; [UnsupportedError]s and the reader's own
/// [ArrowInvalid]s propagate unchanged.
T _ipcGuard<T>(T Function() body) {
  try {
    return body();
  } on _IpcArrowInvalid {
    rethrow;
  } on ArgumentError catch (error) {
    throw FormatException('Invalid Arrow IPC data: ${error.message}');
  } on StateError catch (error) {
    throw FormatException('Invalid Arrow IPC data: ${error.message}');
  } on _IpcExtensionError catch (e) {
    Error.throwWithStackTrace(e.error, e.stackTrace);
  }
}
