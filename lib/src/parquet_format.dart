part of 'core.dart';

// The Parquet file format's metadata: Thrift compact protocol structs from
// https://github.com/apache/parquet-format (parquet.thrift), and the source
// they are read from. Struct fields are addressed by their Thrift ids.

const _pqPhysicalTypes = [
  'BOOLEAN',
  'INT32',
  'INT64',
  'INT96',
  'FLOAT',
  'DOUBLE',
  'BYTE_ARRAY',
  'FIXED_LEN_BYTE_ARRAY',
];
const _pqBoolean = 0;
const _pqInt32 = 1;
const _pqInt64 = 2;
const _pqInt96 = 3;
const _pqFloat = 4;
const _pqDouble = 5;
const _pqByteArray = 6;
const _pqFixed = 7;

const _pqEncodings = {
  0: 'PLAIN',
  2: 'PLAIN_DICTIONARY',
  3: 'RLE',
  4: 'BIT_PACKED',
  5: 'DELTA_BINARY_PACKED',
  6: 'DELTA_LENGTH_BYTE_ARRAY',
  7: 'DELTA_BYTE_ARRAY',
  8: 'RLE_DICTIONARY',
  9: 'BYTE_STREAM_SPLIT',
};

const _pqCodecs = [
  'UNCOMPRESSED',
  'SNAPPY',
  'GZIP',
  'LZO',
  'BROTLI',
  'LZ4',
  'ZSTD',
  'LZ4_RAW',
];

/// Runs [body], reporting out-of-range reads caused by corrupt input as
/// [FormatException].
T _pqGuard<T>(T Function() body) {
  try {
    return body();
  } on ArrowInvalid {
    rethrow;
  } on ArrowTypeError {
    rethrow;
  } on ArgumentError catch (error) {
    throw FormatException('Corrupt Parquet data: $error');
  }
}

// -------------------------------------------------------------- thrift --

typedef _ThriftStruct = Map<int, Object>;

final class _ThriftReader {
  _ThriftReader(this.bytes, [this.position = 0]);

  final Uint8List bytes;
  int position;

  int _byte() {
    if (position >= bytes.length) {
      throw const FormatException('Truncated Parquet metadata');
    }
    return bytes[position++];
  }

  int _varint() {
    var result = 0;
    for (var shift = 0; shift < 64; shift += 7) {
      final byte = _byte();
      result |= (byte & 0x7f) << shift;
      if (byte < 0x80) return result;
    }
    throw const FormatException('Invalid varint in Parquet metadata');
  }

  int _zigzag() {
    final value = _varint();
    return (value >>> 1) ^ -(value & 1);
  }

  /// A count of items that each take at least one byte.
  int _size(int size) {
    if (size < 0 || size > bytes.length - position) {
      throw FormatException('Invalid size $size in Parquet metadata');
    }
    return size;
  }

  _ThriftStruct struct([int depth = 0]) {
    if (depth > 64) {
      throw const FormatException('Parquet metadata is nested too deeply');
    }
    final fields = <int, Object>{};
    var id = 0;
    while (true) {
      final head = _byte();
      if (head == 0) return fields;
      id = head >> 4 == 0 ? _zigzag() : id + (head >> 4);
      final type = head & 15;
      fields[id] = switch (type) {
        1 => true,
        2 => false,
        _ => _value(type, depth),
      };
    }
  }

  Object _value(int type, int depth) {
    switch (type) {
      case 1 || 2:
        return _byte() == 1;
      case 3:
        return _byte().toSigned(8);
      case 4 || 5 || 6:
        return _zigzag();
      case 7:
        final start = position;
        position += _size(8);
        return ByteData.sublistView(bytes, start).getFloat64(0, Endian.little);
      case 8:
        final size = _size(_varint());
        return Uint8List.sublistView(bytes, position, position += size);
      case 9 || 10:
        final head = _byte();
        final size = _size(head >> 4 == 15 ? _varint() : head >> 4);
        return [for (var i = 0; i < size; i++) _value(head & 15, depth + 1)];
      case 11:
        final size = _size(_varint());
        if (size == 0) return const <Object>[];
        final types = _byte();
        return [
          for (var i = 0; i < size; i++) ...[
            _value(types >> 4, depth + 1),
            _value(types & 15, depth + 1),
          ],
        ];
      case 12:
        return struct(depth + 1);
      default:
        throw FormatException('Unknown type $type in Parquet metadata');
    }
  }
}

extension on _ThriftStruct {
  T? get<T extends Object>(int id) {
    final value = this[id];
    if (value is T?) return value;
    throw FormatException('Parquet metadata field $id has the wrong type');
  }

  T need<T extends Object>(int id) =>
      get<T>(id) ??
      (throw FormatException('Parquet metadata field $id is missing'));

  /// An optional field that old writers may have used for something else.
  T? soft<T extends Object>(int id) => switch (this[id]) {
    final T value => value,
    _ => null,
  };

  String? text(int id) => switch (get<Uint8List>(id)) {
    final bytes? => utf8.decode(bytes, allowMalformed: true),
    null => null,
  };

  List<T> list<T extends Object>(int id) {
    final values = get<List<Object>>(id) ?? const [];
    if (values.every((v) => v is T)) return values.cast<T>();
    throw FormatException('Parquet metadata field $id has the wrong type');
  }
}

// -------------------------------------------------------------- source --

/// The bytes of a Parquet file, in memory or read from disk on demand.
sealed class _PqSource {
  factory _PqSource(Object source) => switch (source) {
    final String path => _PqFileSource(File(path).openSync()),
    final File file => _PqFileSource(file.openSync()),
    final Uint8List bytes => _PqMemorySource(bytes),
    final Buffer buffer => _PqMemorySource(buffer.bytes),
    final InputFile file => _PqInputSource(file),
    _ => throw ArrowTypeError(
      'Expected a path, File, InputFile, Uint8List or Buffer, not ${source.runtimeType}',
    ),
  };

  _PqSource._();

  int get length;
  Uint8List read(int offset, int length);
  void close() {}
}

final class _PqMemorySource extends _PqSource {
  _PqMemorySource(this._bytes) : super._();
  final Uint8List _bytes;

  @override
  int get length => _bytes.length;

  @override
  Uint8List read(int offset, int length) =>
      Uint8List.sublistView(_bytes, offset, offset + length);
}

final class _PqInputSource extends _PqSource {
  _PqInputSource(this._file) : super._();
  final InputFile _file;

  @override
  int get length => _file.length;

  @override
  Uint8List read(int offset, int length) => _file.readAt(offset, length);

  @override
  void close() => _file.close();
}

final class _PqFileSource extends _PqSource {
  _PqFileSource(this._file) : length = _file.lengthSync(), super._();
  final RandomAccessFile _file;

  @override
  final int length;

  @override
  Uint8List read(int offset, int length) {
    _file.setPositionSync(offset);
    final bytes = _file.readSync(length);
    if (bytes.length != length) {
      throw const FormatException('Truncated file');
    }
    return bytes;
  }

  @override
  void close() => _file.closeSync();
}

// ------------------------------------------------------------ metadata --

/// The footer of a Parquet file, as PyArrow's `parquet.FileMetaData`.
final class FileMetaData {
  FileMetaData._(_ThriftStruct footer, this.serializedSize)
    : createdBy = footer.text(6),
      formatVersion = footer.need<int>(1) == 1 ? '1.0' : '2.6',
      numRows = footer.need<int>(3),
      _elements = footer.list<_ThriftStruct>(2),
      _rowGroups = [
        for (final group in footer.list<_ThriftStruct>(4))
          RowGroupMetaData._(group),
      ],
      metadata = _keyValues(footer.list<_ThriftStruct>(5)) {
    if (numRows < 0) {
      throw FormatException('Invalid Parquet row count $numRows');
    }
    try {
      final leaves = <_PqElement>[];
      void collect(_PqElement element) {
        if (!element.isGroup) leaves.add(element);
        element.children.forEach(collect);
      }

      _PqSchema._elementTree(_elements).children.forEach(collect);
      final orders = footer.soft<List<Object>>(7);
      for (final group in _rowGroups) {
        for (final (i, column) in group._columns.indexed) {
          column._createdBy = createdBy;
          if (i < leaves.length) column._element = leaves[i];
          if (orders != null &&
              i < orders.length &&
              orders[i] is _ThriftStruct) {
            column._order = (orders[i] as _ThriftStruct).keys.firstOrNull;
          }
        }
      }
    } on FormatException {
      // Statistics are then read without their logical type.
    }
  }

  static ByteMetadata? _keyValues(List<_ThriftStruct> entries) =>
      entries.isEmpty
      ? null
      : ByteMetadata({
          for (final entry in entries)
            entry.need<Uint8List>(1): entry.get<Uint8List>(2) ?? Uint8List(0),
        });

  static FileMetaData _read(_PqSource source) {
    final length = source.length;
    if (length < 8) {
      throw ArrowInvalid(
        length == 0
            ? 'Parquet file size is 0 bytes'
            : 'Parquet file size is $length bytes, smaller than the minimum '
                  'file footer (8 bytes)',
      );
    }
    final tail = source.read(length - 8, 8);
    final magic = String.fromCharCodes(tail, 4);
    if (magic == 'PARE') {
      throw ArrowNotImplementedError('Encrypted Parquet files');
    }
    if (magic != 'PAR1') {
      throw ArrowInvalid(
        'Parquet magic bytes not found in footer. Either the file is '
        'corrupted or this is not a parquet file.',
      );
    }
    final size = ByteData.sublistView(tail).getUint32(0, Endian.little);
    if (size > length - 8) {
      throw ArrowInvalid(
        'Parquet file size is $length bytes, smaller than the size reported '
        'by the footer ($size bytes)',
      );
    }
    final footer = _ThriftReader(source.read(length - 8 - size, size)).struct();
    if (footer.containsKey(8)) {
      throw ArrowNotImplementedError('Encrypted Parquet files');
    }
    return FileMetaData._(footer, size);
  }

  /// The application that wrote the file.
  final String? createdBy;

  /// `1.0` or `2.6`.
  final String formatVersion;

  /// Rows in the file.
  final int numRows;

  /// Bytes of the footer.
  final int serializedSize;

  /// The key-value metadata, including the `ARROW:schema` that Arrow writers
  /// store, or null.
  final ByteMetadata? metadata;

  final List<_ThriftStruct> _elements;
  final List<RowGroupMetaData> _rowGroups;

  /// Row groups in the file.
  int get numRowGroups => _rowGroups.length;

  /// Leaf columns in the file; a nested field has one per primitive.
  late final int numColumns = _elements
      .where((e) => (e.get<int>(5) ?? 0) == 0)
      .length;

  /// The metadata of row group [i].
  RowGroupMetaData rowGroup(int i) {
    RangeError.checkValidIndex(i, _rowGroups);
    return _rowGroups[i];
  }
}

/// A row group, as PyArrow's `parquet.RowGroupMetaData`.
final class RowGroupMetaData {
  RowGroupMetaData._(_ThriftStruct group)
    : numRows = group.need<int>(3),
      totalByteSize = group.get<int>(2) ?? 0,
      sortingColumns = List.unmodifiable([
        for (final s in group.list<_ThriftStruct>(4))
          SortingColumn(
            s.need<int>(1),
            descending: s.get<bool>(2) ?? false,
            nullsFirst: s.get<bool>(3) ?? false,
          ),
      ]),
      _columns = [
        for (final column in group.list<_ThriftStruct>(1))
          ColumnChunkMetaData._(column),
      ] {
    if (numRows < 0) {
      throw FormatException('Invalid Parquet row count $numRows');
    }
  }

  /// Rows in this group.
  final int numRows;

  /// Uncompressed bytes of all columns.
  final int totalByteSize;

  /// The sort order the writer declared.
  final List<SortingColumn> sortingColumns;

  final List<ColumnChunkMetaData> _columns;

  /// Leaf columns.
  int get numColumns => _columns.length;

  /// The metadata of leaf column [i].
  ColumnChunkMetaData column(int i) {
    RangeError.checkValidIndex(i, _columns);
    return _columns[i];
  }
}

/// One leaf column of a row group, as PyArrow's
/// `parquet.ColumnChunkMetaData`.
final class ColumnChunkMetaData {
  factory ColumnChunkMetaData._(_ThriftStruct chunk) {
    if (chunk.containsKey(8) || chunk.containsKey(9)) {
      throw ArrowNotImplementedError('Encrypted Parquet columns');
    }
    return ColumnChunkMetaData._parsed(
      chunk.need<_ThriftStruct>(3),
      chunk.text(1) ?? '',
      chunk,
    );
  }

  ColumnChunkMetaData._parsed(
    _ThriftStruct meta,
    this.filePath,
    _ThriftStruct chunk,
  ) : physicalType = _ipcEnum(_pqPhysicalTypes, meta.need<int>(1), 'type'),
      encodings = List.unmodifiable([
        for (final e in meta.list<int>(2)) _pqEncodings[e] ?? 'UNKNOWN',
      ]),
      pathInSchema = [
        for (final part in meta.list<Uint8List>(3))
          utf8.decode(part, allowMalformed: true),
      ].join('.'),
      compression = _ipcEnum(_pqCodecs, meta.need<int>(4), 'codec'),
      numValues = meta.need<int>(5),
      totalUncompressedSize = meta.need<int>(6),
      totalCompressedSize = meta.need<int>(7),
      dataPageOffset = meta.need<int>(9),
      dictionaryPageOffset = meta.get<int>(11),
      indexPageOffset = meta.soft<int>(10),
      bloomFilterOffset = meta.soft<int>(14),
      bloomFilterLength = meta.soft<int>(15),
      fileOffset = chunk.soft<int>(2) ?? 0,
      hasOffsetIndex = chunk.containsKey(4),
      hasColumnIndex = chunk.containsKey(6),
      _statistics = meta.soft<_ThriftStruct>(12) {
    if (numValues < 0 || totalCompressedSize < 0) {
      throw FormatException('Invalid sizes of Parquet column $pathInSchema');
    }
  }

  /// The file holding the data, or empty for this one.
  final String filePath;

  /// The stored type, such as `INT64` or `BYTE_ARRAY`.
  final String physicalType;

  /// The encodings used by its pages.
  final List<String> encodings;

  /// Dotted path of the leaf, such as `points.list.element.x`.
  final String pathInSchema;

  /// The compression codec, such as `SNAPPY` or `UNCOMPRESSED`.
  final String compression;

  /// Values including nulls and the entries of empty lists.
  final int numValues;
  final int totalUncompressedSize;
  final int totalCompressedSize;
  final int dataPageOffset;
  final int? dictionaryPageOffset;
  final int? indexPageOffset;
  final int? bloomFilterOffset;
  final int? bloomFilterLength;
  final int fileOffset;
  final bool hasOffsetIndex;
  final bool hasColumnIndex;
  final _ThriftStruct? _statistics;
  _PqElement? _element;
  String? _createdBy;

  /// The id of the column order of the file, if it declares one.
  int? _order;

  bool get hasDictionaryPage => dictionaryPageOffset != null;
  bool get hasIndexPage => indexPageOffset != null;

  /// Whether the file holds statistics that Arrow C++ trusts: not those of
  /// an unknown sort order, nor those that old writers compared wrongly.
  late final bool isStatsSet = () {
    final stats = _statistics;
    if (stats == null) return false;
    final order = _pqSortOrder(_element);
    if (order == _pqOrderNone && _element?.physical != null) return false;
    final parsed = Statistics._(
      stats,
      physicalType,
      _element,
      numValues,
      _order,
    );
    return _pqCorrectStatistics(
      _createdBy,
      _pqPhysicalTypes.indexOf(physicalType),
      order,
      parsed.minRaw,
      parsed.maxRaw,
    );
  }();

  /// The statistics, or null if not [isStatsSet].
  late final Statistics? statistics = isStatsSet
      ? Statistics._(_statistics!, physicalType, _element, numValues, _order)
      : null;

  /// The bytes of the pages. Some old writers understate the size by the
  /// length of a page header, so a little more is read; decoding stops after
  /// [numValues].
  Uint8List _bytes(_PqSource source) {
    if (filePath.isNotEmpty) {
      throw ArrowNotImplementedError('Parquet columns in separate files');
    }
    final dictionary = dictionaryPageOffset ?? 0;
    final start = dictionary > 0 && dictionary < dataPageOffset
        ? dictionary
        : dataPageOffset;
    if (start < 0 || totalCompressedSize > source.length - start) {
      throw FormatException('Parquet column $pathInSchema exceeds the file');
    }
    return source.read(
      start,
      math.min(totalCompressedSize + 100, source.length - start),
    );
  }
}
