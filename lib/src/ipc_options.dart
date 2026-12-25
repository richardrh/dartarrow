part of 'core.dart';

// Public options and statistics of pyarrow.ipc.

/// The Arrow IPC metadata version, as PyArrow's `MetadataVersion`.
///
/// V5 is current; V4 is the pre-1.0 version whose unions carry a validity
/// buffer. Readers reject V1 to V3 with [ArrowInvalid], as PyArrow does.
enum MetadataVersion { v1, v2, v3, v4, v5 }

/// Buffer alignment a reader ensures, as PyArrow's `Alignment`. Dart typed
/// views need no particular alignment, so every value reads the same.
enum Alignment { any, dataTypeSpecific, at64Byte }

/// IPC write options, as PyArrow's `IpcWriteOptions`.
final class IpcWriteOptions {
  /// [compression] is null, `'lz4'` (LZ4 frame) or `'zstd'`, or a [Codec]
  /// of one of them whose level is used. Other codecs are an
  /// [ArgumentError]. [useThreads] is accepted and ignored.
  IpcWriteOptions({
    this.metadataVersion = MetadataVersion.v5,
    this.allow64bit = false,
    this.useLegacyFormat = false,
    Object? compression,
    this.useThreads = true,
    this.emitDictionaryDeltas = false,
    this.unifyDictionaries = false,
  }) : codec = _ipcWriteCodec(compression);

  /// Metadata version written in every message and the file footer.
  final MetadataVersion metadataVersion;

  /// Whether arrays longer than 2^31 - 1 may be written.
  final bool allow64bit;

  /// Whether to write the pre-0.15 framing without continuation markers.
  final bool useLegacyFormat;

  /// The codec compressing record batch buffers, or null.
  final Codec? codec;

  /// Ignored: writing is single-threaded.
  final bool useThreads;

  /// Whether a dictionary that only grew is written as a delta instead of a
  /// replacement.
  final bool emitDictionaryDeltas;

  /// Whether a file writer unifies the dictionaries of a table's chunks in
  /// `writeTable`, so that no replacement is needed. Stream writers ignore it.
  final bool unifyDictionaries;

  /// The compression name (`'lz4'` or `'zstd'`), or null.
  String? get compression => codec?.name;

  @override
  String toString() =>
      '<pyarrow.ipc.IpcWriteOptions allow_64bit=${_ipcPyBool(allow64bit)} '
      'use_legacy_format=${_ipcPyBool(useLegacyFormat)} '
      'metadata_version=${metadataVersion.name.toUpperCase()} '
      '${codec == null ? '' : 'compression="${codec!.name}" '}'
      'use_threads=${_ipcPyBool(useThreads)} '
      'emit_dictionary_deltas=${_ipcPyBool(emitDictionaryDeltas)} '
      'unify_dictionaries=${_ipcPyBool(unifyDictionaries)}>';
}

Codec? _ipcWriteCodec(Object? compression) {
  final codec = switch (compression) {
    null => null,
    Codec() => compression,
    String() => Codec._(_codecName(compression), null),
    _ => throw ArrowTypeError(
      'Property `compression` must be None, str, or pyarrow.Codec',
    ),
  };
  if (codec != null && codec.name != 'lz4' && codec.name != 'zstd') {
    throw ArgumentError('Compression type must be lz4, zstd or None');
  }
  return codec;
}

/// IPC read options, as PyArrow's `IpcReadOptions`.
final class IpcReadOptions {
  /// [includedFields] are indices of top-level fields to read; null or empty
  /// reads all. [ensureAlignment] and [useThreads] are accepted and ignored.
  IpcReadOptions({
    this.ensureNativeEndian = true,
    this.ensureAlignment = Alignment.any,
    this.useThreads = true,
    List<int>? includedFields,
  }) : includedFields = List.unmodifiable(includedFields ?? const <int>[]);

  /// Whether big-endian data is byte-swapped to little-endian. When false,
  /// big-endian buffers are kept as they are, as in PyArrow.
  final bool ensureNativeEndian;

  /// Ignored: see [Alignment].
  final Alignment ensureAlignment;

  /// Ignored: reading is single-threaded.
  final bool useThreads;

  /// Indices of the top-level fields to read; empty reads every field.
  final List<int> includedFields;

  @override
  String toString() =>
      '<pyarrow.ipc.IpcReadOptions '
      'ensure_native_endian=${_ipcPyBool(ensureNativeEndian)} '
      'ensure_alignment=${switch (ensureAlignment) {
        Alignment.any => 'Any',
        Alignment.dataTypeSpecific => 'DataTypeSpecific',
        Alignment.at64Byte => 'At64Byte',
      }} '
      'use_threads=${_ipcPyBool(useThreads)} '
      'included_fields=$includedFields>';
}

/// Message counts shared by [ReadStats] and [WriteStats].
sealed class IpcStats {
  const IpcStats(
    this.numMessages,
    this.numRecordBatches,
    this.numDictionaryBatches,
    this.numDictionaryDeltas,
    this.numReplacedDictionaries,
  );

  /// Messages, including the schema.
  final int numMessages;
  final int numRecordBatches;
  final int numDictionaryBatches;
  final int numDictionaryDeltas;
  final int numReplacedDictionaries;

  List<int> get _counts => [
    numMessages,
    numRecordBatches,
    numDictionaryBatches,
    numDictionaryDeltas,
    numReplacedDictionaries,
  ];

  @override
  bool operator ==(Object other) =>
      other.runtimeType == runtimeType &&
      other is IpcStats &&
      _listEquals(other._counts, _counts);

  @override
  int get hashCode => Object.hash(runtimeType, Object.hashAll(_counts));

  @override
  String toString() =>
      '${this is ReadStats ? 'ReadStats' : 'WriteStats'}('
      'num_messages=$numMessages, num_record_batches=$numRecordBatches, '
      'num_dictionary_batches=$numDictionaryBatches, '
      'num_dictionary_deltas=$numDictionaryDeltas, '
      'num_replaced_dictionaries=$numReplacedDictionaries)';
}

/// Message counts of an IPC reader, as PyArrow's `ReadStats`.
final class ReadStats extends IpcStats {
  const ReadStats(
    super.numMessages,
    super.numRecordBatches,
    super.numDictionaryBatches,
    super.numDictionaryDeltas,
    super.numReplacedDictionaries,
  );
}

/// Message counts of an IPC writer, as PyArrow's `WriteStats`.
final class WriteStats extends IpcStats {
  const WriteStats(
    super.numMessages,
    super.numRecordBatches,
    super.numDictionaryBatches,
    super.numDictionaryDeltas,
    super.numReplacedDictionaries,
  );
}

/// Running message counts shared by readers and writers.
final class _IpcCounts {
  int messages = 0;
  int batches = 0;
  int dictionaries = 0;
  int deltas = 0;
  int replaced = 0;

  ReadStats read() =>
      ReadStats(messages, batches, dictionaries, deltas, replaced);
  WriteStats write() =>
      WriteStats(messages, batches, dictionaries, deltas, replaced);
}

/// A record batch and the custom metadata of its IPC message, as PyArrow's
/// `RecordBatchWithMetadata`.
typedef RecordBatchWithMetadata = ({
  RecordBatch batch,
  ByteMetadata? customMetadata,
});

String _ipcPyBool(bool value) => value ? 'True' : 'False';
