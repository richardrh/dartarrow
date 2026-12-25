part of 'core.dart';

// Encapsulated messages (Message.fbs), the stream framing and the file
// footer (File.fbs), over in-memory bytes or a file read on demand.

const int _ipcMetadataV4 = 3; // MetadataVersion.V4
const int _ipcMetadataV5 = 4; // MetadataVersion.V5
const int _ipcHeaderSchema = 1;
const int _ipcHeaderDictionaryBatch = 2;
const int _ipcHeaderRecordBatch = 3;
final Uint8List _ipcFileMagic = Uint8List.fromList(ascii.encode('ARROW1'));

Uint8List _ipcInt32Bytes(int value) =>
    Uint8List(4)..buffer.asByteData().setInt32(0, value, Endian.little);

int _ipcInt32At(Uint8List bytes) =>
    ByteData.sublistView(bytes).getInt32(0, Endian.little);

/// An [ArrowInvalid] raised while decoding, which [_ipcGuard] passes on
/// instead of turning it into a [FormatException].
final class _IpcArrowInvalid extends ArrowInvalid {
  _IpcArrowInvalid(super.message);
}

final class _IpcMessage {
  const _IpcMessage(
    this.version,
    this.headerType,
    this.header,
    this.body,
    this.root,
    this.metadata,
  );
  final int version;
  final int headerType;
  final _FbTableView header;
  final Uint8List body;
  final _FbTableView root;

  /// The metadata bytes as framed, including padding.
  final Uint8List metadata;

  ByteMetadata? get customMetadata => _ipcByteMetadata(root, 4);
}

ByteMetadata? _ipcByteMetadata(_FbTableView table, int slot) {
  final map = _ipcMetadataMap(_ipcReadMetadata(table, slot));
  return map == null ? null : ByteMetadata(map);
}

/// A file Block (File.fbs struct): offset, metaDataLength, bodyLength.
final class _IpcBlock {
  const _IpcBlock(this.offset, this.metadataLength, this.bodyLength);
  final int offset;
  final int metadataLength;
  final int bodyLength;
}

// ------------------------------------------------------------- sources ----

/// Random-access input: bytes in memory, or a file read on demand.
abstract interface class _IpcSource {
  int get length;

  /// [count] bytes at [position]; the caller has checked the range.
  Uint8List read(int position, int count);
  void close();
}

final class _IpcBytes implements _IpcSource {
  _IpcBytes(this.bytes);
  final Uint8List bytes;
  @override
  int get length => bytes.length;
  @override
  Uint8List read(int position, int count) =>
      Uint8List.sublistView(bytes, position, position + count);
  @override
  void close() {}
}

final class _IpcFile implements _IpcSource {
  _IpcFile(this.file) : length = file.lengthSync();
  final RandomAccessFile file;
  @override
  final int length;
  bool _closed = false;

  @override
  Uint8List read(int position, int count) {
    if (_closed) throw StateError('IPC reader is closed');
    file.setPositionSync(position);
    final bytes = file.readSync(count);
    if (bytes.length != count) {
      throw const FormatException('Truncated Arrow IPC file');
    }
    return bytes;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    file.closeSync();
  }
}

final class _IpcInput implements _IpcSource {
  _IpcInput(this.file);
  final InputFile file;
  @override
  int get length => file.length;
  @override
  Uint8List read(int position, int count) => file.readAt(position, count);
  @override
  void close() => file.close();
}

/// Bytes, a [Buffer], a path, a [File] or an [InputFile] as an [_IpcSource].
_IpcSource _ipcSource(Object source) => switch (source) {
  _IpcSource() => source,
  Uint8List() => _IpcBytes(source),
  Buffer() => _IpcBytes(source.bytes),
  String() => _IpcFile(File(source).openSync()),
  File() => _IpcFile(source.openSync()),
  InputFile() => _IpcInput(source),
  _ => throw ArrowTypeError(
    'Expected bytes, a Buffer, a path or a File, got ${source.runtimeType}',
  ),
};

// ------------------------------------------------------------ decoding ----

/// Parses message metadata, returning its root table and body length.
(_FbTableView, int) _ipcParseRoot(
  Uint8List metadata,
  IpcLimits limits, {
  bool anyVersion = false,
}) {
  final root = _FbReader(
    ByteData.sublistView(metadata),
    limits.maxMessageBytes,
  ).root();
  _ipcCheckVersion(root.i16(0, 0), 'metadata', anyVersion: anyVersion);
  final bodyLength = root.i64(3, 0);
  if (bodyLength < 0) throw FormatException('Invalid IPC body length');
  return (root, bodyLength);
}

_IpcMessage _ipcMessage(_FbTableView root, Uint8List metadata, Uint8List body) {
  final header = root.table(2);
  if (header == null) throw const FormatException('IPC message has no header');
  return _IpcMessage(
    root.i16(0, 0),
    root.u8(1, 0),
    header,
    body,
    root,
    metadata,
  );
}

/// Accepts MetadataVersion V4 and V5. V1 to V3 are rejected with
/// [ArrowInvalid] as in PyArrow, unless [anyVersion]; others are malformed.
void _ipcCheckVersion(int version, String what, {bool anyVersion = false}) {
  if (version == _ipcMetadataV5 || version == _ipcMetadataV4) return;
  if (version >= 0 && version < _ipcMetadataV4) {
    if (anyVersion) return;
    throw _IpcArrowInvalid('Old metadata version not supported');
  }
  throw FormatException('Invalid IPC $what version $version');
}

void _ipcCheckBodyLength(int length, IpcLimits limits) {
  if (length > limits.maxMessageBytes) {
    throw _ipcLimitError(
      'IPC body length',
      length,
      'maxMessageBytes',
      limits.maxMessageBytes,
    );
  }
}

int _ipcCheckMetadataLength(int length, IpcLimits limits) {
  if (length > limits.maxMessageBytes) {
    throw _ipcLimitError(
      'IPC metadata length',
      length,
      'maxMessageBytes',
      limits.maxMessageBytes,
    );
  }
  if (length < 0) throw FormatException('Invalid IPC metadata length $length');
  return length;
}

/// Walks encapsulated messages: `0xFFFFFFFF`, int32 length, metadata, body.
/// Pre-0.15 framing without the `0xFFFFFFFF` marker is accepted too.
final class _IpcMessageCursor {
  _IpcMessageCursor(
    this.source,
    this.position,
    this.limits, {
    int? end,
    this.anyVersion = false,
  }) : end = end ?? source.length;
  final _IpcSource source;
  int position;
  final int end;
  final IpcLimits limits;

  /// Admits messages before V4, whose schemas are the same.
  final bool anyVersion;

  int _int32() {
    if (position > end - 4) {
      throw const FormatException('Truncated IPC message prefix');
    }
    final value = _ipcInt32At(source.read(position, 4));
    position += 4;
    return value;
  }

  /// Returns the next message, or null at end-of-stream / end of input.
  _IpcMessage? next() {
    if (position == end) return null;
    var length = _int32();
    if (length == -1) length = _int32();
    if (length == 0) return null;
    _ipcCheckMetadataLength(length, limits);
    if (length > end - position) {
      throw FormatException('Invalid IPC metadata length $length');
    }
    final metadata = source.read(position, length);
    position += length;
    final (root, bodyLength) = _ipcParseRoot(
      metadata,
      limits,
      anyVersion: anyVersion,
    );
    if (bodyLength > end - position) {
      throw FormatException(
        'IPC body length $bodyLength exceeds available bytes',
      );
    }
    _ipcCheckBodyLength(bodyLength, limits);
    final body = source.read(position, bodyLength);
    position += bodyLength;
    return _ipcMessage(root, metadata, body);
  }
}

bool _ipcHasMagic(Uint8List bytes) {
  for (var i = 0; i < _ipcFileMagic.length; i++) {
    if (bytes[i] != _ipcFileMagic[i]) return false;
  }
  return true;
}

/// The footer table and the length of the data preceding the footer.
(_FbTableView, int) _ipcReadFooter(_IpcSource source, IpcLimits limits) {
  const trailer = 10; // int32 footer length + 'ARROW1'
  final size = source.length;
  if (size < 8 + trailer ||
      !_ipcHasMagic(source.read(0, 6)) ||
      !_ipcHasMagic(source.read(size - 6, 6))) {
    throw const FormatException('Not an Arrow IPC file (missing ARROW1 magic)');
  }
  final length = _ipcInt32At(source.read(size - trailer, 4));
  final start = size - trailer - length;
  if (length <= 0 || start < 8) {
    throw FormatException('Invalid IPC file footer length $length');
  }
  if (length > limits.maxMessageBytes) {
    throw _ipcLimitError(
      'IPC footer length',
      length,
      'maxMessageBytes',
      limits.maxMessageBytes,
    );
  }
  final footer = _FbReader(
    ByteData.sublistView(source.read(start, length)),
    limits.maxMessageBytes,
  ).root();
  _ipcCheckVersion(footer.i16(0, 0), 'file');
  return (footer, start);
}

List<_IpcBlock> _ipcBlocks(
  _FbTableView footer,
  int slot,
  String name,
  int max,
) {
  final structs = footer.structs(slot, 24);
  if (structs.count > max) {
    throw _ipcLimitError('IPC file block count', structs.count, name, max);
  }
  return [
    for (var i = 0; i < structs.count; i++)
      _IpcBlock(structs.i64(i, 0), structs.i32(i, 8), structs.i64(i, 16)),
  ];
}

/// Rejects file footers whose Blocks repeat or overlap; every legitimate
/// writer lays out each message once.
void _ipcCheckDisjointBlocks(List<_IpcBlock> blocks) {
  final sorted = [...blocks]..sort((a, b) => a.offset.compareTo(b.offset));
  for (var i = 1; i < sorted.length; i++) {
    final previous = sorted[i - 1];
    final end = previous.offset + previous.metadataLength + previous.bodyLength;
    if (sorted[i].offset == previous.offset || sorted[i].offset < end) {
      throw const FormatException('IPC file blocks repeat or overlap');
    }
  }
}

/// Reads the message of [block] from the first [dataLength] bytes.
_IpcMessage _ipcReadBlock(
  _IpcSource source,
  int dataLength,
  _IpcBlock block,
  IpcLimits limits,
) {
  if (block.bodyLength > limits.maxMessageBytes) {
    throw _ipcLimitError(
      'IPC file block body length',
      block.bodyLength,
      'maxMessageBytes',
      limits.maxMessageBytes,
    );
  }
  final end = block.offset + block.metadataLength + block.bodyLength;
  if (block.offset < 8 ||
      block.metadataLength < 8 ||
      block.bodyLength < 0 ||
      end > dataLength) {
    throw const FormatException('IPC file block lies outside the file');
  }
  final cursor = _IpcMessageCursor(source, block.offset, limits, end: end);
  final message = cursor.next();
  if (message == null) throw const FormatException('Empty IPC file block');
  if (cursor.position != end || message.body.length != block.bodyLength) {
    throw const FormatException('IPC file block lengths disagree with message');
  }
  return message;
}

/// Dictionary and record batch decoding state shared by all readers.
final class _IpcReadState {
  _IpcReadState(this.ipc, this.limits, IpcReadOptions? options) {
    if (ipc.bigEndian && !(options?.ensureNativeEndian ?? true)) {
      // PyArrow raises ArrowInvalid too, on its first batch.
      throw _IpcArrowInvalid(
        'Big-endian IPC data needs ensure_native_endian: Dart arrays are '
        'little-endian',
      );
    }
    final included = options?.includedFields ?? const <int>[];
    if (included.isNotEmpty) {
      for (final index in included) {
        if (index < 0 || index >= ipc.fields.length) {
          throw _IpcArrowInvalid('Out of bounds field index: $index');
        }
      }
      _included = (included.toSet().toList()..sort());
    }
    void visit(_IpcField field) {
      final id = field.dictionaryId;
      if (id != null) {
        final previous = _slots[id];
        if (previous != null &&
            _ipcDictionary(previous.field.type)!.valueType !=
                _ipcDictionary(field.field.type)!.valueType) {
          throw FormatException('Incompatible value types for dictionary $id');
        }
        _slots.putIfAbsent(id, () => field);
      }
      field.children.forEach(visit);
    }

    ipc.fields.forEach(visit);
    schema = switch (_included) {
      null => ipc.schema,
      final included => Schema([
        for (final i in included) ipc.schema.fields[i],
      ], metadata: ipc.schema.metadata),
    };
  }

  final _IpcSchema ipc;
  final IpcLimits limits;
  List<int>? _included;
  late final Schema schema;
  final Map<int, _IpcField> _slots = {};
  final Map<int, Array> _dictionaries = {};
  int _dictionaryCount = 0;
  int _batchCount = 0;
  final _IpcCounts counts = _IpcCounts()..messages = 1;

  Array _dictionary(int id) {
    final dictionary = _dictionaries[id];
    if (dictionary == null) {
      throw FormatException('Batch references missing dictionary $id');
    }
    return dictionary;
  }

  /// Applies one stream message, returning a decoded record batch or null
  /// for a dictionary batch.
  RecordBatchWithMetadata? acceptStreamMessage(
    _IpcMessage message,
    _IpcValueBudget budget,
  ) {
    switch (message.headerType) {
      case _ipcHeaderDictionaryBatch:
        acceptDictionary(message, budget, allowReplacement: true);
        return null;
      case _ipcHeaderRecordBatch:
        return (
          batch: decodeBatch(message, budget),
          customMetadata: message.customMetadata,
        );
      case _ipcHeaderSchema:
        throw const FormatException('Unexpected second Schema message');
      default:
        throw UnsupportedError(
          'Unsupported IPC message type ${message.headerType}',
        );
    }
  }

  void acceptDictionary(
    _IpcMessage message,
    _IpcValueBudget budget, {
    required bool allowReplacement,
  }) {
    if (++_dictionaryCount > limits.maxDictionaries) {
      throw _ipcLimitError(
        'Dictionary batch count',
        _dictionaryCount,
        'maxDictionaries',
        limits.maxDictionaries,
      );
    }
    final id = message.header.i64(0, 0);
    final slot = _slots[id];
    if (slot == null) throw FormatException('Unknown dictionary id $id');
    final data = message.header.table(1);
    if (data == null) {
      throw const FormatException('DictionaryBatch has no data');
    }
    final valueType = _ipcDictionary(slot.field.type)!.valueType;
    final values = _decodeColumns(data, message, [
      (valueType, slot),
    ], budget).single;
    final isDelta = message.header.boolean(2, false);
    final existing = _dictionaries[id];
    if (isDelta && existing == null) {
      throw FormatException('Dictionary delta $id has no base dictionary');
    }
    if (existing != null && !isDelta && !allowReplacement) {
      throw const FormatException('IPC files may not replace dictionaries');
    }
    if (isDelta && existing!.length + values.length > limits.maxRows) {
      throw _ipcLimitError(
        'Dictionary $id length after delta',
        existing.length + values.length,
        'maxRows',
        limits.maxRows,
      );
    }
    _dictionaries[id] = isDelta ? concatArrays([existing!, values]) : values;
    counts
      ..messages += 1
      ..dictionaries += 1;
    if (isDelta) {
      counts.deltas++;
    } else if (existing != null) {
      counts.replaced++;
    }
  }

  RecordBatch decodeBatch(_IpcMessage message, _IpcValueBudget budget) {
    if (message.headerType != _ipcHeaderRecordBatch) {
      throw const FormatException('Expected a RecordBatch message');
    }
    if (++_batchCount > limits.maxBatches) {
      throw _ipcLimitError(
        'Record batch count',
        _batchCount,
        'maxBatches',
        limits.maxBatches,
      );
    }
    final fields = ipc.fields;
    final columns = _decodeColumns(message.header, message, [
      for (final field in fields) (field.field.type, field),
    ], budget);
    counts
      ..messages += 1
      ..batches += 1;
    final length = message.header.i64(0, 0);
    final included = _included;
    if (included == null) return RecordBatch._(schema, columns, length);
    return RecordBatch._(schema, [
      for (final i in included) columns[i],
    ], length);
  }

  /// Decodes a RecordBatch table body into one array per column.
  List<Array> _decodeColumns(
    _FbTableView batch,
    _IpcMessage message,
    List<(DataType, _IpcField)> columns,
    _IpcValueBudget budget,
  ) {
    final length = batch.i64(0, 0);
    if (length < 0) throw FormatException('Invalid batch length $length');
    if (length > limits.maxRows) {
      throw _ipcLimitError('Batch length', length, 'maxRows', limits.maxRows);
    }
    final codec = _ipcCompressionCodec(batch);
    if (codec != null && message.version < _ipcMetadataV5) {
      throw _IpcArrowInvalid('Compressed IPC bodies need metadata V5');
    }
    final reader = _IpcBodyReader(
      message.body,
      [
        for (final (a, b) in _ipcPairs(batch.structs(1, 16), 'field nodes'))
          _IpcNode(a, b),
      ],
      [
        for (final (a, b) in _ipcPairs(batch.structs(2, 16), 'buffers'))
          _IpcBufferRef(a, b),
      ],
      _ipcVariadicCounts(batch),
      codec,
      limits,
      budget,
      _dictionary,
      v4: message.version < _ipcMetadataV5,
      swap: ipc.bigEndian,
    );
    final arrays = [
      for (final (type, field) in columns) _ipcReadArray(reader, type, field),
    ];
    reader.finish();
    for (final array in arrays) {
      if (array.length != length) {
        throw FormatException(
          'Column length ${array.length} != batch length $length',
        );
      }
    }
    return arrays;
  }

  List<(int, int)> _ipcPairs(_FbStructs structs, String name) {
    if (structs.count > limits.maxBuffers) {
      throw _ipcLimitError(
        'RecordBatch $name count',
        structs.count,
        'maxBuffers',
        limits.maxBuffers,
      );
    }
    return [
      for (var i = 0; i < structs.count; i++)
        (structs.i64(i, 0), structs.i64(i, 8)),
    ];
  }

  List<int> _ipcVariadicCounts(_FbTableView batch) {
    final structs = batch.structs(4, 8);
    if (structs.count > limits.maxBuffers) {
      throw _ipcLimitError(
        'Variadic buffer count entries',
        structs.count,
        'maxBuffers',
        limits.maxBuffers,
      );
    }
    return [for (var i = 0; i < structs.count; i++) structs.i64(i, 0)];
  }
}

/// Reads RecordBatch.compression (BodyCompression), returning the codec id
/// or null when the body is uncompressed.
int? _ipcCompressionCodec(_FbTableView batch) {
  final compression = batch.table(3);
  if (compression == null) return null;
  final codec = compression.u8(0, 0);
  if (codec > 1) throw FormatException('Unknown compression codec $codec');
  if (compression.u8(1, 0) != 0) {
    throw const FormatException('Only BUFFER body compression is defined');
  }
  return codec;
}

// ------------------------------------------------------------ encoding ----

/// Where a writer's bytes go: memory, a file it opened, or a caller's sink.
final class _IpcOutput {
  _IpcOutput(Object? sink) {
    switch (sink) {
      case null:
        _memory = BytesBuilder(copy: false);
      case String():
        _file = File(sink).openSync(mode: FileMode.write);
      case File():
        _file = sink.openSync(mode: FileMode.write);
      case Sink<List<int>>():
        _sink = sink;
      default:
        throw ArrowTypeError(
          'Expected a path, a File or a Sink<List<int>>, got ${sink.runtimeType}',
        );
    }
  }

  BytesBuilder? _memory;
  RandomAccessFile? _file;
  Sink<List<int>>? _sink;
  int length = 0;

  void add(Uint8List bytes) {
    if (bytes.isEmpty) return;
    length += bytes.length;
    if (_memory case final memory?) {
      memory.add(bytes);
    } else if (_file case final file?) {
      file.writeFromSync(bytes);
    } else {
      _sink!.add(bytes);
    }
  }

  /// The bytes written to memory; empty for a file or sink. A file opened
  /// here is closed; a caller's sink is left open.
  Uint8List finish() {
    _file?.closeSync();
    return _memory?.takeBytes() ?? Uint8List(0);
  }
}

/// One framed message: marker (unless [legacy]), length, padded metadata,
/// body.
List<Uint8List> _ipcFrame(
  int headerType,
  _FbTableObject header,
  Uint8List body, {
  int version = _ipcMetadataV5,
  bool legacy = false,
  ByteMetadata? customMetadata,
}) {
  final metadata = _FbWriter.encode(
    _FbTableObject({
      0: _fbI16(version),
      1: _fbU8(headerType),
      2: _FbRef(header),
      3: _fbI64(body.length),
      if (customMetadata != null && customMetadata.isNotEmpty)
        4: _ipcMetadataVector(customMetadata.entries),
    }),
  );
  final prefix = legacy ? 4 : 8;
  final padded = _ipcAlignUp(metadata.length + prefix, 8) - prefix;
  return [
    if (!legacy) _ipcInt32Bytes(-1),
    _ipcInt32Bytes(padded),
    metadata,
    Uint8List(padded - metadata.length),
    body,
  ];
}

/// Encodes [arrays] as one RecordBatch table and its body.
(_FbTableObject, Uint8List) _ipcEncodeBody(
  int length,
  List<Array> arrays, [
  IpcWriteOptions? options,
]) {
  final codec = options?.codec;
  final w = _IpcBodyWriter(
    codec,
    (options?.metadataVersion.index ?? _ipcMetadataV5) < _ipcMetadataV5,
  );
  for (final array in arrays) {
    _ipcWriteArray(w, array);
  }
  final body = w.takeBytes();
  final nodes = ByteData(16 * w.nodes.length);
  for (var i = 0; i < w.nodes.length; i++) {
    if (w.nodes[i].length > 0x7fffffff && !(options?.allow64bit ?? false)) {
      throw ArrowInvalid('Cannot write arrays larger than 2^31 - 1 in length');
    }
    nodes.setInt64(i * 16, w.nodes[i].length, Endian.little);
    nodes.setInt64(i * 16 + 8, w.nodes[i].nullCount, Endian.little);
  }
  final buffers = ByteData(16 * w.buffers.length);
  for (var i = 0; i < w.buffers.length; i++) {
    buffers.setInt64(i * 16, w.buffers[i].offset, Endian.little);
    buffers.setInt64(i * 16 + 8, w.buffers[i].length, Endian.little);
  }
  final variadic = ByteData(8 * w.variadicCounts.length);
  for (var i = 0; i < w.variadicCounts.length; i++) {
    variadic.setInt64(i * 8, w.variadicCounts[i], Endian.little);
  }
  return (
    _FbTableObject({
      0: _fbI64(length),
      1: _fbStructs(nodes.buffer.asUint8List(), w.nodes.length),
      2: _fbStructs(buffers.buffer.asUint8List(), w.buffers.length),
      if (codec != null)
        3: _fbTable({0: _fbU8(codec.name == 'lz4' ? 0 : 1), 1: _fbU8(0)}),
      if (w.variadicCounts.isNotEmpty)
        4: _fbStructs(variadic.buffer.asUint8List(), w.variadicCounts.length),
    }),
    body,
  );
}

/// A staged message: header type, header, body and custom metadata.
typedef _IpcStaged = (int, _FbTableObject, Uint8List, ByteMetadata?);

/// Shared stream/file writer state: framing, dictionary tracking, blocks.
final class _IpcWriterCore {
  _IpcWriterCore(
    Schema schema, {
    required this.file,
    IpcWriteOptions? options,
    Object? sink,
    Map<Object, Object>? metadata,
  }) : options = options ?? IpcWriteOptions(),
       ipc = _ipcDescribe(schema),
       footerMetadata = metadata == null ? null : ByteMetadata(metadata),
       out = _IpcOutput(sink) {
    schemaTable = _ipcSchemaTable(ipc);
  }

  final bool file;
  final IpcWriteOptions options;
  final _IpcSchema ipc;
  final ByteMetadata? footerMetadata;
  late final _FbTableObject schemaTable;
  final _IpcOutput out;
  final _IpcCounts counts = _IpcCounts();
  final Map<int, Array> _written = {};
  final List<_IpcBlock> dictionaryBlocks = [];
  final List<_IpcBlock> batchBlocks = [];
  bool _started = false;
  Uint8List? _closed;

  _IpcBlock _message(_IpcStaged staged) {
    final (headerType, header, body, custom) = staged;
    final offset = out.length;
    final parts = _ipcFrame(
      headerType,
      header,
      body,
      version: options.metadataVersion.index,
      legacy: options.useLegacyFormat,
      customMetadata: custom,
    );
    parts.forEach(out.add);
    counts.messages++;
    final total = out.length - offset;
    return _IpcBlock(offset, total - body.length, body.length);
  }

  void _start() {
    if (_started) return;
    _started = true;
    if (file) out.add(Uint8List.fromList([..._ipcFileMagic, 0, 0]));
    _message((_ipcHeaderSchema, schemaTable, Uint8List(0), null));
  }

  /// Writes [batches] atomically: every dictionary and record batch message
  /// is encoded first, and nothing (bytes, blocks, dictionary bookkeeping)
  /// is committed unless all of them succeed.
  void writeBatches(Iterable<(RecordBatch, ByteMetadata?)> batches) {
    if (_closed != null) throw StateError('IPC writer is closed');
    final written = Map.of(_written);
    final staged = <_IpcStaged>[];
    final pending = _IpcCounts();
    for (final (batch, custom) in batches) {
      _stageBatch(batch, custom, written, staged, pending);
    }
    _start();
    for (final message in staged) {
      final block = _message(message);
      (message.$1 == _ipcHeaderRecordBatch ? batchBlocks : dictionaryBlocks)
          .add(block);
    }
    counts
      ..batches += pending.batches
      ..dictionaries += pending.dictionaries
      ..deltas += pending.deltas
      ..replaced += pending.replaced;
    _written
      ..clear()
      ..addAll(written);
  }

  void _stageBatch(
    RecordBatch batch,
    ByteMetadata? custom,
    Map<int, Array> written,
    List<_IpcStaged> staged,
    _IpcCounts pending,
  ) {
    if (!batch.schema.equals(ipc.schema)) {
      throw ArgumentError('Record batch schema does not match writer schema');
    }
    final dictionaries = <(int, Array)>[];
    void visit(Array array, _IpcField field) {
      final id = field.dictionaryId;
      final source = id == null ? array : array.dictionary!;
      if (id != null) dictionaries.add((id, source));
      for (var i = 0; i < field.children.length; i++) {
        visit(source.children[i], field.children[i]);
      }
    }

    for (var c = 0; c < batch.columns.length; c++) {
      visit(batch.columns[c], ipc.fields[c]);
    }
    // Nested dictionaries must precede dictionaries whose values use them.
    for (final (id, dictionary) in dictionaries.reversed) {
      final previous = written[id];
      if (previous != null &&
          (identical(previous, dictionary) || previous.equals(dictionary))) {
        continue;
      }
      final Array values;
      final bool isDelta;
      if (previous != null &&
          options.emitDictionaryDeltas &&
          previous.length < dictionary.length &&
          previous.equals(dictionary.slice(0, previous.length))) {
        (values, isDelta) = (dictionary.slice(previous.length), true);
      } else if (previous != null && file) {
        throw ArrowInvalid(
          'Dictionary replacement detected when writing IPC file format. '
          'Arrow IPC files only support a single non-delta dictionary for '
          'a given field across all batches.',
        );
      } else {
        (values, isDelta) = (dictionary, false);
      }
      final (data, body) = _ipcEncodeBody(values.length, [values], options);
      staged.add((
        _ipcHeaderDictionaryBatch,
        _FbTableObject({0: _fbI64(id), 1: _FbRef(data), 2: _fbBool(isDelta)}),
        body,
        null,
      ));
      pending.dictionaries++;
      if (isDelta) {
        pending.deltas++;
      } else if (previous != null) {
        pending.replaced++;
      }
      written[id] = dictionary;
    }
    final (header, body) = _ipcEncodeBody(
      batch.numRows,
      batch.columns,
      options,
    );
    staged.add((_ipcHeaderRecordBatch, header, body, custom));
    pending.batches++;
  }

  Uint8List close() {
    final closed = _closed;
    if (closed != null) return closed;
    _start();
    if (!options.useLegacyFormat) out.add(_ipcInt32Bytes(-1));
    out.add(_ipcInt32Bytes(0));
    if (file) {
      final metadata = footerMetadata;
      final footer = _FbWriter.encode(
        _FbTableObject({
          0: _fbI16(options.metadataVersion.index),
          1: _FbRef(schemaTable),
          2: _fbStructs(
            _ipcBlockBytes(dictionaryBlocks),
            dictionaryBlocks.length,
          ),
          3: _fbStructs(_ipcBlockBytes(batchBlocks), batchBlocks.length),
          if (metadata != null && metadata.isNotEmpty)
            4: _ipcMetadataVector(metadata.entries),
        }),
      );
      out
        ..add(footer)
        ..add(_ipcInt32Bytes(footer.length))
        ..add(_ipcFileMagic);
    }
    return _closed = out.finish();
  }
}

Uint8List _ipcBlockBytes(List<_IpcBlock> blocks) {
  final data = ByteData(24 * blocks.length);
  for (var i = 0; i < blocks.length; i++) {
    data.setInt64(i * 24, blocks[i].offset, Endian.little);
    data.setInt32(i * 24 + 8, blocks[i].metadataLength, Endian.little);
    data.setInt64(i * 24 + 16, blocks[i].bodyLength, Endian.little);
  }
  return data.buffer.asUint8List();
}
