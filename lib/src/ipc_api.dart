part of 'core.dart';

// Single IPC messages: pyarrow.ipc.Message, MessageReader, read_message,
// read_schema, read_record_batch, Schema.serialize, RecordBatch.serialize
// and get_record_batch_size.

/// One encapsulated IPC message, as PyArrow's `ipc.Message`.
final class Message {
  Message._(this._message);
  final _IpcMessage _message;

  /// The message kind: `'schema'`, `'dictionary batch'`, `'record batch'`,
  /// `'tensor'` or `'sparse tensor'`.
  String get type => switch (_message.headerType) {
    1 => 'schema',
    2 => 'dictionary batch',
    3 => 'record batch',
    4 => 'tensor',
    5 => 'sparse tensor',
    _ => 'none',
  };

  /// The metadata version the message was written with.
  MetadataVersion get metadataVersion =>
      MetadataVersion.values[_message.version];

  /// The metadata FlatBuffer as framed, including padding.
  Buffer get metadata => Buffer(_message.metadata);

  /// The message body.
  Buffer get body => Buffer(_message.body);

  /// The framed message: continuation marker, length, metadata and body.
  Buffer serialize() {
    final metadata = _message.metadata;
    final padded = _ipcAlignUp(metadata.length, 8);
    final out = BytesBuilder(copy: false)
      ..add(_ipcInt32Bytes(-1))
      ..add(_ipcInt32Bytes(padded))
      ..add(metadata)
      ..add(Uint8List(padded - metadata.length))
      ..add(_message.body);
    return Buffer._mutable(out.takeBytes());
  }

  /// Whether [other] has the same type, metadata and body bytes.
  bool equals(Message other) =>
      other.type == type &&
      _listEquals(other._message.metadata, _message.metadata) &&
      _listEquals(other._message.body, _message.body);

  @override
  String toString() =>
      'pyarrow.Message\ntype: $type\n'
      'metadata length: ${_message.metadata.length}\n'
      'body length: ${_message.body.length}';
}

/// Reads one message from the start of [source] (bytes or a [Buffer]), as
/// PyArrow's `ipc.read_message`. An end-of-stream marker or empty input is
/// a [FormatException].
Message readMessage(Object source, {IpcLimits limits = const IpcLimits()}) =>
    _ipcGuard(() {
      final message = _IpcMessageCursor(_ipcBytesOf(source), 0, limits).next();
      if (message == null) throw const FormatException('End of Arrow stream');
      return Message._(message);
    });

_IpcBytes _ipcBytesOf(Object source) => switch (source) {
  Uint8List() => _IpcBytes(source),
  Buffer() => _IpcBytes(source.bytes),
  _ => throw ArrowTypeError('Expected bytes or a Buffer'),
};

/// Reads the messages of an IPC stream one by one, as PyArrow's
/// `ipc.MessageReader`.
final class MessageReader extends Iterable<Message> {
  MessageReader._(this._cursor);

  /// A reader over [source]: bytes, a [Buffer], a path or a [File].
  factory MessageReader.openStream(
    Object source, {
    IpcLimits limits = const IpcLimits(),
  }) => MessageReader._(_IpcMessageCursor(_ipcSource(source), 0, limits));

  final _IpcMessageCursor _cursor;
  bool _done = false;

  /// The next message, or null at end of stream.
  Message? readNextMessage() {
    if (_done) return null;
    final message = _ipcGuard(_cursor.next);
    if (message == null) {
      _done = true;
      _cursor.source.close();
      return null;
    }
    return Message._(message);
  }

  @override
  Iterator<Message> get iterator => _MessageIterator(this);
}

final class _MessageIterator implements Iterator<Message> {
  _MessageIterator(this._reader);
  final MessageReader _reader;
  Message? _current;
  @override
  Message get current => _current ?? (throw StateError('No current message'));
  @override
  bool moveNext() => (_current = _reader.readNextMessage()) != null;
}

_IpcMessage _ipcMessageOf(Object source, IpcLimits limits) => switch (source) {
  Message() => source._message,
  _ => readMessage(source, limits: limits)._message,
};

/// Reads a schema from a serialized Schema message or [Message], as
/// PyArrow's `ipc.read_schema`.
Schema readIpcSchema(Object source, {IpcLimits limits = const IpcLimits()}) =>
    _ipcGuard(() {
      final message = _ipcMessageOf(source, limits);
      if (message.headerType != _ipcHeaderSchema) {
        throw FormatException(
          'Expected IPC message of type schema but got '
          '${Message._(message).type}',
        );
      }
      return _ipcReadSchema(message.header, limits).schema;
    });

/// Reads a record batch of [schema] from a serialized RecordBatch message
/// or [Message], as PyArrow's `ipc.read_record_batch`. Dictionary-encoded
/// fields need their dictionaries and are a [FormatException].
RecordBatch readRecordBatch(
  Object source,
  Schema schema, {
  IpcReadOptions? options,
  IpcLimits limits = const IpcLimits(),
}) {
  final ipc = _ipcDescribe(schema);
  return _ipcGuard(() {
    final message = _ipcMessageOf(source, limits);
    if (message.headerType != _ipcHeaderRecordBatch) {
      throw FormatException(
        'Expected IPC message of type record batch but got '
        '${Message._(message).type}',
      );
    }
    return _IpcReadState(
      ipc,
      limits,
      options,
    ).decodeBatch(message, _IpcValueBudget(limits));
  });
}

/// IPC serialization of a [Schema], as PyArrow's `Schema.serialize`.
extension SchemaIpcSerialize on Schema {
  /// This schema as one framed IPC Schema message.
  Buffer serialize() {
    final out = BytesBuilder(copy: false);
    _ipcFrame(
      _ipcHeaderSchema,
      _ipcSchemaTable(_ipcDescribe(this)),
      Uint8List(0),
    ).forEach(out.add);
    return Buffer._mutable(out.takeBytes());
  }
}

/// IPC serialization of a [RecordBatch], as PyArrow's
/// `RecordBatch.serialize`.
extension RecordBatchIpcSerialize on RecordBatch {
  /// This batch as one framed IPC RecordBatch message, without its
  /// dictionaries.
  Buffer serialize({IpcWriteOptions? options}) {
    _ipcDescribe(this.schema);
    final (header, body) = _ipcEncodeBody(numRows, columns, options);
    final out = BytesBuilder(copy: false);
    _ipcFrame(
      _ipcHeaderRecordBatch,
      header,
      body,
      version: (options?.metadataVersion ?? MetadataVersion.v5).index,
    ).forEach(out.add);
    return Buffer._mutable(out.takeBytes());
  }
}

/// The size in bytes of [batch] serialized as one IPC message, as PyArrow's
/// `ipc.get_record_batch_size`.
int getRecordBatchSize(RecordBatch batch) => batch.serialize().size;
