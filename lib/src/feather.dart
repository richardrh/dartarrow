part of 'core.dart';

// pyarrow.feather: Feather V2 is the Arrow IPC file format; Feather V1
// (`FEA1` magic, feather.fbs metadata) is read only.

const _featherCodecs = ['lz4', 'uncompressed', 'zstd'];

/// Writes [table] as a Feather file, as PyArrow's `feather.write_feather`.
///
/// [dest] is a path, a [File] or an [IOSink]; when null the file bytes are
/// returned instead. [compression] is `'lz4'` (the default), `'zstd'` or
/// `'uncompressed'`; [chunksize] caps the rows per record batch (default
/// 65536; zero or less keeps the table's chunks). Only [version] 2 can be
/// written: version 1 raises [ArrowNotImplementedError] after PyArrow's
/// argument checks.
Uint8List writeFeather(
  Table table,
  Object? dest, {
  String? compression,
  int? compressionLevel,
  int? chunksize,
  int version = 2,
}) {
  if (version != 2) {
    if (table.schema.names.toSet().length != table.schema.names.length) {
      throw ArgumentError('cannot serialize duplicate column names');
    }
    if (compression != null) {
      throw ArgumentError('Feather V1 files do not support compression option');
    }
    if (chunksize != null) {
      throw ArgumentError('Feather V1 files do not support chunksize option');
    }
    throw ArrowNotImplementedError('Writing Feather V1 files is not supported');
  }
  compression ??= 'lz4';
  if (!_featherCodecs.contains(compression)) {
    throw ArgumentError(
      'compression="$compression" not supported, must be one of '
      '{${_featherCodecs.map((c) => "'$c'").join(', ')}}',
    );
  }
  final Codec? codec = compression == 'uncompressed'
      ? null
      : Codec(compression, compressionLevel: compressionLevel);
  final writer = newFile(
    table.schema,
    sink: dest,
    options: IpcWriteOptions(compression: codec),
  );
  final size = chunksize ?? 1 << 16;
  writer.writeTable(table, maxChunkSize: size > 0 ? size : null);
  return writer.close();
}

/// Reads a Feather V2 or V1 file as a [Table], as PyArrow's
/// `feather.read_table`.
///
/// [source] is bytes, a [Buffer], a path or a [File]. [columns] selects
/// columns by name (all `String`) or index (all `int`), in the given order;
/// mixing them is an [ArrowTypeError], unknown ones an [ArrowInvalid].
Table readFeather(Object source, {List<Object>? columns}) {
  if (columns != null &&
      !columns.every((c) => c is int) &&
      !columns.every((c) => c is String)) {
    throw ArrowTypeError(
      'Columns must be indices or names. Got columns $columns',
    );
  }
  final input = _ipcSource(source);
  try {
    if (input.length < 12) {
      throw ArrowInvalid('File is too small to be a well-formed file');
    }
    final head = input.read(0, 6);
    if (ascii.decode(head.sublist(0, 4), allowInvalid: true) == 'FEA1') {
      final table = _ipcGuard(() => _featherV1(input.read(0, input.length)));
      return columns == null
          ? table
          : table.select([
              for (final c in columns) _featherIndex(table.schema.names, c),
            ]);
    }
    if (!_ipcHasMagic(head)) {
      throw ArrowInvalid('Not a Feather V1 or Arrow IPC file');
    }
    if (!_ipcHasMagic(input.read(input.length - 6, 6))) {
      throw ArrowInvalid('Not an Arrow file');
    }
    if (columns == null) return openFile(input).readAll();
    final schema = openFile(input).schema;
    final indices = [for (final c in columns) _featherIndex(schema.names, c)];
    final included = indices.toSet().toList()..sort();
    final table = openFile(
      input,
      options: IpcReadOptions(includedFields: included),
    ).readAll();
    // As PyArrow, a selection already sorted and unique (by name or
    // index) keeps the file's column order.
    final unique = columns.toSet().toList()
      ..sort((a, b) => (a as Comparable<Object>).compareTo(b));
    if (_listEquals(unique, columns)) return table;
    return table.select([for (final i in indices) included.indexOf(i)]);
  } finally {
    input.close();
  }
}

int _featherIndex(List<String> names, Object column) {
  if (column is int) {
    if (column < 0 || column >= names.length) {
      throw ArrowInvalid('Out of bounds field index: $column');
    }
    return column;
  }
  final index = names.indexOf(column as String);
  if (index < 0) throw ArrowInvalid('Field named $column is not found');
  return index;
}

/// Decodes a whole Feather V1 file.
Table _featherV1(Uint8List bytes) {
  final size = bytes.length;
  if (ascii.decode(bytes.sublist(size - 4), allowInvalid: true) != 'FEA1') {
    throw const FormatException('Feather V1 file lacks its trailing magic');
  }
  final length = ByteData.sublistView(bytes).getUint32(size - 8, Endian.little);
  if (length > size - 12) {
    throw FormatException('Invalid Feather V1 metadata length $length');
  }
  final table = _FbReader(
    ByteData.sublistView(bytes, size - 8 - length, size - 8),
    size,
  ).root();
  final rows = table.i64(1, 0);
  if (rows < 0) throw FormatException('Invalid Feather V1 row count $rows');
  final fields = <Field>[];
  final arrays = <Array>[];
  for (final column in table.tables(2)) {
    final values = column.table(1);
    if (values == null) {
      throw const FormatException('Feather V1 column has no values');
    }
    final meta = column.table(3);
    final kind = column.u8(2, 0);
    if (kind != 0 && meta == null) {
      throw const FormatException('Feather V1 column metadata missing');
    }
    DataType type;
    Array? dictionary;
    switch (kind) {
      case 1:
        final levels = meta!.table(0);
        if (levels == null) {
          throw const FormatException('Feather V1 category has no levels');
        }
        dictionary = _featherArray(bytes, levels, null);
        type = DictionaryType(
          _featherPrimitive(values.u8(0, 0)),
          dictionary.type,
          ordered: meta.boolean(1, false),
        );
      case 2:
        type = TimestampType(
          _ipcEnum(_ipcTimeUnits, meta!.u8(0, 0), 'time unit'),
          timeZone: meta.string(1),
        );
      case 3:
        type = const DateType(DateUnit.day);
      case 4:
        final unit = _ipcEnum(_ipcTimeUnits, meta!.u8(0, 0), 'time unit');
        type = TimeType(unit);
      default:
        type = _featherPrimitive(values.u8(0, 0));
    }
    final array = _featherArray(bytes, values, type, dictionary: dictionary);
    if (array.length != rows) {
      throw const FormatException('Feather V1 column length differs');
    }
    fields.add(Field(column.string(0) ?? '', type));
    arrays.add(array);
  }
  return Table.fromArrays(arrays, schema: Schema(fields));
}

DataType _featherPrimitive(int code) => switch (code) {
  0 => const BooleanType(),
  >= 1 && <= 4 => IntegerType(8 << (code - 1)),
  >= 5 && <= 8 => IntegerType(8 << (code - 5), signed: false),
  9 => FloatingType(32),
  10 => FloatingType(64),
  11 => const Utf8Type(),
  12 => const BinaryType(),
  17 => const Utf8Type(OffsetWidth.large),
  18 => const BinaryType(OffsetWidth.large),
  _ => throw FormatException('Invalid Feather V1 value type $code'),
};

/// One Feather V1 PrimitiveArray: validity (if nulls), offsets (for
/// binary types) and values, each padded to 8 bytes, at an absolute offset.
Array _featherArray(
  Uint8List bytes,
  _FbTableView values,
  DataType? type, {
  Array? dictionary,
}) {
  type ??= _featherPrimitive(values.u8(0, 0));
  if (values.u8(1, 0) != 0) {
    throw const FormatException('Unsupported Feather V1 encoding');
  }
  final offset = values.i64(2, 0);
  final length = values.i64(3, 0);
  final nulls = values.i64(4, 0);
  final total = values.i64(5, 0);
  if (offset < 0 ||
      length < 0 ||
      nulls < 0 ||
      nulls > length ||
      total < 0 ||
      offset > bytes.length - total) {
    throw const FormatException('Feather V1 array lies outside the file');
  }
  var position = offset;
  final end = offset + total;
  Buffer take(int size) {
    if (size < 0 || position > end - size) {
      throw const FormatException('Feather V1 array buffers exceed its size');
    }
    final buffer = Buffer(
      Uint8List.sublistView(bytes, position, position + size),
    );
    position += _ipcAlignUp(size, 8);
    if (position > end) position = end;
    return buffer;
  }

  final validity = nulls > 0 ? take((length + 7) >> 3) : null;
  final storage = type is DictionaryType ? type.indexType : type;
  final List<Buffer?> buffers;
  switch (storage) {
    case BooleanType():
      buffers = [validity, take((length + 7) >> 3)];
    case Utf8Type() || BinaryType():
      final width = _ipcOffsetWidth(storage);
      final offsets = take((length + 1) * width);
      final data = ByteData.sublistView(offsets.bytes);
      final last = _ipcReadOffset(data, length, width);
      buffers = [validity, offsets, take(last)];
    default:
      buffers = [validity, take(length * _ipcFixedWidth(storage)!)];
  }
  final array = Array.fromBuffers(
    type,
    length,
    buffers,
    dictionary: dictionary,
    nullCount: nulls,
  );
  array.validate(full: true);
  return array;
}
