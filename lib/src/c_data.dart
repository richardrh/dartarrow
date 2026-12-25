/// Arrow C Data and C Stream Interface import and export.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'arrow_c_ffi.dart';
import 'core.dart';

// Native memory comes from the C runtime already loaded in the process, so
// a consumer in any language may free what the release callbacks free.
@Native<Pointer<Void> Function(Size)>(symbol: 'malloc')
external Pointer<Void> _malloc(int size);

@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _free(Pointer<Void> pointer);

const _flagOrdered = 1;
const _flagNullable = 2;
const _flagKeysSorted = 4;
const _extensionName = 'ARROW:extension:name';
const _extensionMetadata = 'ARROW:extension:metadata';

typedef _ReleaseArray = Void Function(Pointer<CArrowArray>);
typedef _ReleaseSchema = Void Function(Pointer<CArrowSchema>);
typedef _ReleaseStream = Void Function(Pointer<CArrowArrayStream>);
typedef _GetSchema = Int32 Function(
  Pointer<CArrowArrayStream>,
  Pointer<CArrowSchema>,
);
typedef _GetNext = Int32 Function(
  Pointer<CArrowArrayStream>,
  Pointer<CArrowArray>,
);
typedef _GetError = Pointer<Char> Function(Pointer<CArrowArrayStream>);

// Export callbacks are bound to the isolate group, not to an isolate: a
// consumer may call them from any thread, also while no isolate is entered.
// They touch only native memory, so they never close.
final _releaseArrayCallback = NativeCallable<_ReleaseArray>.isolateGroupBound(
  _releaseArray,
);
final _releaseSchemaCallback = NativeCallable<_ReleaseSchema>.isolateGroupBound(
  _releaseSchema,
);
final _releaseStreamCallback = NativeCallable<_ReleaseStream>.isolateGroupBound(
  _releaseStream,
);
final _getSchemaCallback = NativeCallable<_GetSchema>.isolateGroupBound(
  _streamGetSchema,
  exceptionalReturn: 12,
);
final _getNextCallback = NativeCallable<_GetNext>.isolateGroupBound(
  _streamGetNext,
  exceptionalReturn: 12,
);
final _getErrorCallback = NativeCallable<_GetError>.isolateGroupBound(
  // The analyzer applies the listener's void-only rule; the VM accepts it.
  // ignore: must_return_void
  _streamGetLastError,
);

Pointer<T> _null<T extends NativeType>() => Pointer<T>.fromAddress(0);

Pointer<T> _allocate<T extends NativeType>(int size) {
  final pointer = _malloc(size);
  if (pointer.address == 0) throw OutOfMemoryError();
  return pointer.cast();
}

Uint8List _bytesAt(Pointer<NativeType> pointer, int length) =>
    pointer.cast<Uint8>().asTypedList(length);

void _moveStruct(Pointer<NativeType> from, Pointer<NativeType> to, int size) =>
    _bytesAt(to, size).setAll(0, _bytesAt(from, size));

int _align(int value, int alignment) => (value + alignment - 1) & -alignment;

// ----------------------------------------------------------------- schema --

/// A schema node in C form; built from Dart types or read from C memory.
final class _SchemaNode {
  _SchemaNode(
    this.format,
    this.name,
    this.metadata,
    this.flags,
    this.children,
    this.dictionary,
  );
  final List<int> format;
  final List<int>? name;
  final List<int>? metadata;
  final int flags;
  final List<_SchemaNode> children;
  final _SchemaNode? dictionary;
}

List<int>? _encodeMetadata(Iterable<MapEntry<List<int>, List<int>>> entries) {
  if (entries.isEmpty) return null;
  final out = BytesBuilder(copy: false);
  final word = ByteData(4);
  void add(List<int> bytes) {
    word.setInt32(0, bytes.length, Endian.host);
    out
      ..add(Uint8List.fromList(word.buffer.asUint8List()))
      ..add(bytes);
  }

  word.setInt32(0, entries.length, Endian.host);
  out.add(Uint8List.fromList(word.buffer.asUint8List()));
  for (final entry in entries) {
    add(entry.key);
    add(entry.value);
  }
  return out.takeBytes();
}

String _integerFormat(IntegerType t) {
  if (t.bitWidth > 64) {
    throw ArrowNotImplementedError(
      'int128/uint128 are binding extensions with no C Data format',
    );
  }
  const signed = {8: 'c', 16: 's', 32: 'i', 64: 'l'};
  final code = signed[t.bitWidth]!;
  return t.signed ? code : code.toUpperCase();
}

String _unitCode(TimeUnit unit) => switch (unit) {
  TimeUnit.second => 's',
  TimeUnit.millisecond => 'm',
  TimeUnit.microsecond => 'u',
  TimeUnit.nanosecond => 'n',
};

String _format(DataType t) => switch (t) {
  NullType() => 'n',
  BooleanType() => 'b',
  IntegerType() => _integerFormat(t),
  FloatingType(:final bitWidth) => switch (bitWidth) {
    16 => 'e',
    32 => 'f',
    _ => 'g',
  },
  DecimalType(:final precision, :final scale, :final bitWidth) =>
    'd:$precision,$scale${bitWidth == 128 ? '' : ',$bitWidth'}',
  Utf8Type(:final offsetWidth) => switch (offsetWidth) {
    OffsetWidth.normal => 'u',
    OffsetWidth.large => 'U',
    OffsetWidth.view => 'vu',
  },
  BinaryType(:final offsetWidth) => switch (offsetWidth) {
    OffsetWidth.normal => 'z',
    OffsetWidth.large => 'Z',
    OffsetWidth.view => 'vz',
  },
  FixedSizeBinaryType(:final byteWidth) => 'w:$byteWidth',
  DateType(:final unit) => unit == DateUnit.day ? 'tdD' : 'tdm',
  TimeType(:final unit) => 'tt${_unitCode(unit)}',
  TimestampType(:final unit, :final timeZone) =>
    'ts${_unitCode(unit)}:${timeZone ?? ''}',
  DurationType(:final unit) => 'tD${_unitCode(unit)}',
  IntervalType(:final unit) => switch (unit) {
    IntervalUnit.yearMonth => 'tiM',
    IntervalUnit.dayTime => 'tiD',
    IntervalUnit.monthDayNano => 'tin',
  },
  ListType(:final offsetWidth, :final view) =>
    '+${view ? 'v' : ''}${offsetWidth == OffsetWidth.large ? 'L' : 'l'}',
  FixedSizeListType(:final size) => '+w:$size',
  StructType() => '+s',
  MapType() => '+m',
  UnionType(:final mode, :final typeIds) =>
    '+u${mode == UnionMode.dense ? 'd' : 's'}:${typeIds.join(',')}',
  RunEndEncodedType() => '+r',
  DictionaryType() || ExtensionType() => throw StateError('wrapped type'),
};

_SchemaNode _fieldNode(
  String name,
  DataType type,
  bool nullable,
  Map<Uint8List, Uint8List>? fieldMetadata,
) {
  final metadata = <MapEntry<List<int>, List<int>>>[
    for (final entry in fieldMetadata?.entries ?? const <Never>[])
      if (type is! ExtensionType ||
          !_isKey(entry.key, _extensionName) &&
              !_isKey(entry.key, _extensionMetadata))
        entry,
  ];
  if (type is ExtensionType) {
    metadata
      ..add(
        MapEntry(utf8.encode(_extensionName), utf8.encode(type.extensionName)),
      )
      ..add(MapEntry(utf8.encode(_extensionMetadata), type.serialize()));
    type = type.storageType;
    if (type is ExtensionType) {
      throw ArrowNotImplementedError(
        'The C Data Interface cannot carry stacked extension types',
      );
    }
  }
  var flags = nullable ? _flagNullable : 0;
  _SchemaNode? dictionary;
  if (type is DictionaryType) {
    if (type.ordered) flags |= _flagOrdered;
    dictionary = _fieldNode('', type.valueType, true, null);
    type = type.indexType;
  }
  if (type is MapType && type.keysSorted) flags |= _flagKeysSorted;
  return _SchemaNode(
    utf8.encode(_format(type)),
    utf8.encode(name),
    _encodeMetadata(metadata),
    flags,
    [
      for (final child in cDataChildFields(type))
        _fieldNode(child.name, child.type, child.nullable, child.metadata),
    ],
    dictionary,
  );
}

bool _isKey(List<int> key, String name) {
  final bytes = utf8.encode(name);
  if (key.length != bytes.length) return false;
  for (var i = 0; i < key.length; i++) {
    if (key[i] != bytes[i]) return false;
  }
  return true;
}

const _schemaSize = 72;
const _arraySize = 80;
const _streamSize = 40;

/// Writes [node] to [out] in one malloc block per node. [release] is the
/// address of the release callback: the export callback is a static that
/// isolate-group-bound callers cannot read, so they pass it.
void _writeSchema(_SchemaNode node, Pointer<CArrowSchema> out, int release) {
  final n = node.children.length;
  final childrenAt = 0;
  final structsAt = 8 * n;
  final dictionaryAt = structsAt + _schemaSize * n;
  final formatAt = dictionaryAt + (node.dictionary == null ? 0 : _schemaSize);
  final nameAt = formatAt + node.format.length + 1;
  final metadataAt = _align(nameAt + (node.name?.length ?? 0) + 1, 8);
  final size = metadataAt + (node.metadata?.length ?? 0);
  final block = _allocate<Uint8>(size);
  final bytes = _bytesAt(block, size)
    ..setAll(formatAt, node.format)
    ..[formatAt + node.format.length] = 0;
  if (node.name != null) {
    bytes
      ..setAll(nameAt, node.name!)
      ..[nameAt + node.name!.length] = 0;
  }
  if (node.metadata != null) bytes.setAll(metadataAt, node.metadata!);
  final children = (block + childrenAt).cast<Pointer<CArrowSchema>>();
  for (var i = 0; i < n; i++) {
    final child = (block + structsAt + _schemaSize * i).cast<CArrowSchema>();
    children[i] = child;
    _writeSchema(node.children[i], child, release);
  }
  Pointer<CArrowSchema> dictionary = _null();
  if (node.dictionary != null) {
    dictionary = (block + dictionaryAt).cast();
    _writeSchema(node.dictionary!, dictionary, release);
  }
  out.ref
    ..format = (block + formatAt).cast()
    ..name = node.name == null ? _null() : (block + nameAt).cast()
    ..metadata = node.metadata == null ? _null() : (block + metadataAt).cast()
    ..flags = node.flags
    ..nChildren = n
    ..children = n == 0 ? _null() : children
    ..dictionary = dictionary
    ..privateData = block.cast()
    ..release = Pointer.fromAddress(release);
}

String _cString(Pointer<Char> pointer) {
  final bytes = pointer.cast<Uint8>();
  var length = 0;
  while (bytes[length] != 0) {
    length++;
  }
  return utf8.decode(_bytesAt(bytes, length), allowMalformed: true);
}

List<int> _cBytes(Pointer<Char> pointer) {
  final bytes = pointer.cast<Uint8>();
  var length = 0;
  while (bytes[length] != 0) {
    length++;
  }
  return Uint8List.fromList(_bytesAt(bytes, length));
}

List<MapEntry<Uint8List, Uint8List>> _readMetadata(Pointer<Char> pointer) {
  if (pointer.address == 0) return const [];
  var at = pointer.cast<Uint8>();
  int word() {
    final value = at.cast<Int32>().value;
    at += 4;
    return value;
  }

  Uint8List bytes() {
    final length = word();
    final value = Uint8List.fromList(_bytesAt(at, length));
    at += length;
    return value;
  }

  final count = word();
  return [for (var i = 0; i < count; i++) MapEntry(bytes(), bytes())];
}

_SchemaNode _readSchemaNode(Pointer<CArrowSchema> pointer) {
  final s = pointer.ref;
  final metadata = s.metadata;
  var metadataLength = 0;
  if (metadata.address != 0) {
    var at = metadata.cast<Uint8>();
    final count = at.cast<Int32>().value;
    at += 4;
    for (var i = 0; i < 2 * count; i++) {
      at += 4 + at.cast<Int32>().value;
    }
    metadataLength = at.address - metadata.address;
  }
  return _SchemaNode(
    _cBytes(s.format),
    s.name.address == 0 ? null : _cBytes(s.name),
    metadata.address == 0
        ? null
        : Uint8List.fromList(_bytesAt(metadata, metadataLength)),
    s.flags,
    [for (var i = 0; i < s.nChildren; i++) _readSchemaNode(s.children[i])],
    s.dictionary.address == 0 ? null : _readSchemaNode(s.dictionary),
  );
}

void _releaseSchema(Pointer<CArrowSchema> pointer) {
  final s = pointer.ref;
  for (var i = 0; i < s.nChildren; i++) {
    final child = s.children[i];
    final release = child.ref.release;
    if (release.address != 0) {
      release.asFunction<void Function(Pointer<CArrowSchema>)>()(child);
    }
  }
  final dictionary = s.dictionary;
  if (dictionary.address != 0 && dictionary.ref.release.address != 0) {
    dictionary.ref.release.asFunction<void Function(Pointer<CArrowSchema>)>()(
      dictionary,
    );
  }
  _free(s.privateData);
  s.release = Pointer.fromAddress(0);
}

ArrowInvalid _badFormat(String format) =>
    ArrowInvalid("Invalid or unsupported format string: '$format'");

int? _parseNonNegative(String text) {
  if (text.isEmpty || !RegExp(r'^\d+$').hasMatch(text)) return null;
  return int.tryParse(text);
}

TimeUnit? _unit(String code) => switch (code) {
  's' => TimeUnit.second,
  'm' => TimeUnit.millisecond,
  'u' => TimeUnit.microsecond,
  'n' => TimeUnit.nanosecond,
  _ => null,
};

DataType _parseType(String format, List<Field> children) {
  void expectChildren(int count) {
    if (children.length != count) {
      throw ArrowInvalid(
        "Expected $count children for imported format '$format', "
        'ArrowArray struct has ${children.length}',
      );
    }
  }

  final fixed = switch (format) {
    'n' => const NullType(),
    'b' => const BooleanType(),
    'c' => IntegerType(8),
    'C' => IntegerType(8, signed: false),
    's' => IntegerType(16),
    'S' => IntegerType(16, signed: false),
    'i' => IntegerType(32),
    'I' => IntegerType(32, signed: false),
    'l' => IntegerType(64),
    'L' => IntegerType(64, signed: false),
    'e' => FloatingType(16),
    'f' => FloatingType(32),
    'g' => FloatingType(64),
    'z' => const BinaryType(),
    'Z' => const BinaryType(OffsetWidth.large),
    'vz' => const BinaryType(OffsetWidth.view),
    'u' => const Utf8Type(),
    'U' => const Utf8Type(OffsetWidth.large),
    'vu' => const Utf8Type(OffsetWidth.view),
    'tdD' => const DateType(),
    'tdm' => const DateType(DateUnit.millisecond),
    'tts' => const TimeType(TimeUnit.second),
    'ttm' => const TimeType(TimeUnit.millisecond),
    'ttu' => const TimeType(TimeUnit.microsecond),
    'ttn' => const TimeType(TimeUnit.nanosecond),
    'tDs' => const DurationType(TimeUnit.second),
    'tDm' => const DurationType(TimeUnit.millisecond),
    'tDu' => const DurationType(TimeUnit.microsecond),
    'tDn' => const DurationType(TimeUnit.nanosecond),
    'tiM' => const IntervalType(IntervalUnit.yearMonth),
    'tiD' => const IntervalType(IntervalUnit.dayTime),
    'tin' => const IntervalType(IntervalUnit.monthDayNano),
    _ => null,
  };
  if (fixed != null) {
    expectChildren(0);
    return fixed;
  }
  switch (format) {
    case '+l' || '+L' || '+vl' || '+vL':
      expectChildren(1);
      return ListType(
        children.single,
        offsetWidth: format.endsWith('L')
            ? OffsetWidth.large
            : OffsetWidth.normal,
        view: format.length == 3,
      );
    case '+s':
      return StructType(children);
    case '+m':
      expectChildren(1);
      final entries = children.single;
      final entryType = entries.type;
      if (entryType is! StructType || entryType.fields.length != 2) {
        throw ArrowInvalid(
          'Imported map array has unexpected child field type: $entries',
        );
      }
      try {
        return MapType(
          entryType.fields[0],
          entryType.fields[1],
          entriesName: entries.name,
          entriesMetadata: entries.metadata,
        );
      } on ArgumentError catch (error) {
        throw ArrowInvalid('${error.message}');
      }
    case '+r':
      expectChildren(2);
      try {
        return RunEndEncodedType(children[0], children[1]);
      } on ArgumentError catch (error) {
        throw ArrowInvalid('${error.message}');
      }
  }
  final colon = format.indexOf(':');
  if (colon < 0) throw _badFormat(format);
  final head = format.substring(0, colon);
  final tail = format.substring(colon + 1);
  switch (head) {
    case 'd':
      final parts = tail.split(',');
      final precision = parts.isEmpty ? null : _parseNonNegative(parts[0]);
      final scale = parts.length < 2 ? null : int.tryParse(parts[1]);
      final bitWidth = parts.length == 3
          ? _parseNonNegative(parts[2])
          : parts.length == 2
          ? 128
          : null;
      if (precision == null ||
          scale == null ||
          bitWidth == null ||
          !const {32, 64, 128, 256}.contains(bitWidth)) {
        throw _badFormat(format);
      }
      expectChildren(0);
      try {
        return DecimalType(precision, scale, bitWidth: bitWidth);
      } on ArgumentError catch (error) {
        throw ArrowInvalid('${error.message}');
      }
    case 'w':
      final width = _parseNonNegative(tail);
      if (width == null) throw _badFormat(format);
      expectChildren(0);
      return FixedSizeBinaryType(width);
    case '+w':
      final size = _parseNonNegative(tail);
      if (size == null) throw _badFormat(format);
      expectChildren(1);
      return FixedSizeListType(children.single, size);
    case '+ud' || '+us':
      final ids = tail.isEmpty
          ? <int>[]
          : [for (final part in tail.split(',')) _parseNonNegative(part)];
      if (ids.any((id) => id == null || id > 127)) throw _badFormat(format);
      if (ids.length != children.length) {
        throw ArrowInvalid(
          'ArrowArray struct number of children incompatible with format '
          "string (mismatching number of union type codes) '$format'",
        );
      }
      try {
        return UnionType(
          children,
          mode: head == '+ud' ? UnionMode.dense : UnionMode.sparse,
          typeIds: ids.cast<int>(),
        );
      } on ArgumentError catch (error) {
        throw ArrowInvalid('${error.message}');
      }
    case 'tss' || 'tsm' || 'tsu' || 'tsn':
      expectChildren(0);
      return TimestampType(_unit(head[2])!, timeZone: tail);
  }
  throw _badFormat(format);
}

Field _readField(Pointer<CArrowSchema> pointer, int depth) {
  if (depth > 64) throw ArrowInvalid('C schema nesting exceeds 64');
  final s = pointer.ref;
  final format = _cString(s.format);
  final children = [
    for (var i = 0; i < s.nChildren; i++) _readField(s.children[i], depth + 1),
  ];
  var type = _parseType(format, children);
  if (s.dictionary.address != 0) {
    if (type is! IntegerType) {
      throw ArrowInvalid('Invalid dictionary index type: $format');
    }
    final values = _readField(s.dictionary, depth + 1);
    type = DictionaryType(
      type,
      values.type,
      ordered: s.flags & _flagOrdered != 0,
    );
  }
  if (type is MapType && s.flags & _flagKeysSorted != 0) {
    type = MapType(
      type.keyField,
      type.valueField,
      keysSorted: true,
      entriesName: type.entriesName,
      entriesMetadata: type.entriesMetadata,
    );
  }
  final metadata = _readMetadata(s.metadata);
  Uint8List? find(String key) {
    for (final entry in metadata) {
      if (_isKey(entry.key, key)) return entry.value;
    }
    return null;
  }

  // A registered name rebuilds its type; otherwise, as in PyArrow, the
  // field keeps its storage type and the annotation stays in metadata.
  final extension = find(_extensionName);
  final registered = extension == null
      ? null
      : cDataExtension(
          utf8.decode(extension, allowMalformed: true),
          type,
          find(_extensionMetadata) ?? Uint8List(0),
        );
  if (registered != null) {
    type = registered;
    metadata.removeWhere(
      (e) => _isKey(e.key, _extensionName) || _isKey(e.key, _extensionMetadata),
    );
  }
  return Field(
    s.name.address == 0 ? '' : _cString(s.name),
    type,
    nullable: s.flags & _flagNullable != 0,
    metadata: metadata.isEmpty ? null : Map.fromEntries(metadata),
  );
}

/// Reads and then releases [pointer], also when reading fails.
T _consumeSchema<T>(
  Pointer<CArrowSchema> pointer,
  T Function(Pointer<CArrowSchema>) read,
) {
  final release = pointer.ref.release;
  if (release.address == 0) {
    throw ArrowInvalid('Cannot import released ArrowSchema');
  }
  try {
    return read(pointer);
  } finally {
    release.asFunction<void Function(Pointer<CArrowSchema>)>()(pointer);
  }
}

/// Writes [type] to [out] as a nullable field with an empty name, as
/// PyArrow's `DataType._export_to_c`.
void exportType(DataType type, Pointer<CArrowSchema> out) =>
    _writeSchema(_fieldNode('', type, true, null), out, _schemaRelease);

/// Writes [field] to [out], as PyArrow's `Field._export_to_c`.
void exportField(Field field, Pointer<CArrowSchema> out) => _writeSchema(
  _fieldNode(field.name, field.type, field.nullable, field.metadata),
  out,
  _schemaRelease,
);

/// Writes [schema] to [out] as a struct, as PyArrow's `Schema._export_to_c`.
void exportSchema(Schema schema, Pointer<CArrowSchema> out) =>
    _writeSchema(_schemaNode(schema), out, _schemaRelease);

_SchemaNode _schemaNode(Schema schema) => _SchemaNode(
  utf8.encode('+s'),
  const [],
  _encodeMetadata(schema.metadata?.entries ?? const []),
  0,
  [
    for (final f in schema.fields)
      _fieldNode(f.name, f.type, f.nullable, f.metadata),
  ],
  null,
);

int get _schemaRelease => _releaseSchemaCallback.nativeFunction.address;

/// Imports and releases the schema at [pointer] as a type, as PyArrow's
/// `DataType._import_from_c`.
DataType importType(Pointer<CArrowSchema> pointer) =>
    _consumeSchema(pointer, (p) => _readField(p, 0).type);

/// Imports and releases the schema at [pointer] as a field, as PyArrow's
/// `Field._import_from_c`.
Field importField(Pointer<CArrowSchema> pointer) =>
    _consumeSchema(pointer, (p) => _readField(p, 0));

/// Imports and releases the struct schema at [pointer], as PyArrow's
/// `Schema._import_from_c`.
Schema importSchema(Pointer<CArrowSchema> pointer) =>
    _consumeSchema(pointer, _readSchema);

Schema _readSchema(Pointer<CArrowSchema> pointer) {
  final field = _readField(pointer, 0);
  final type = field.type;
  if (type is! StructType) {
    throw ArrowInvalid(
      'Cannot import schema: ArrowSchema describes non-struct type $type',
    );
  }
  return Schema(type.fields, metadata: field.metadata);
}

// ------------------------------------------------------------------ export --

/// The buffers of [array] in C Data order.
List<Uint8List?> _cBuffers(Array array) {
  final buffers = cDataBuffers(array);
  return switch (cDataStorage(array.type)) {
    NullType() => const [],
    UnionType() || RunEndEncodedType() => buffers.sublist(1),
    Utf8Type(offsetWidth: OffsetWidth.view) ||
    BinaryType(offsetWidth: OffsetWidth.view) => [
      ...buffers,
      Int64List.fromList([
        for (var i = 2; i < buffers.length; i++) buffers[i]!.length,
      ]).buffer.asUint8List(),
    ],
    _ => buffers,
  };
}

/// Writes one array node and its descendants; each node owns one malloc
/// block holding its pointer arrays, child structs and buffer copies, so a
/// child moved out by the consumer stays valid after its parent's release.
void _writeArray(
  Pointer<CArrowArray> out,
  int length,
  int nullCount,
  int offset,
  List<Uint8List?> buffers,
  List<Array> children,
  Array? dictionary,
) {
  final nb = buffers.length;
  final nc = children.length;
  final structsAt = 8 * (nb + nc);
  final dictionaryAt = structsAt + _arraySize * nc;
  final dataAt = dictionaryAt + (dictionary == null ? 0 : _arraySize);
  var size = dataAt;
  for (final buffer in buffers) {
    if (buffer != null) size += _align(buffer.length, 64) + 64;
  }
  final block = _allocate<Uint8>(size);
  final pointers = block.cast<Pointer<Void>>();
  var at = _align(block.address + dataAt, 64);
  for (var i = 0; i < nb; i++) {
    final buffer = buffers[i];
    if (buffer == null) {
      pointers[i] = _null();
      continue;
    }
    final data = Pointer<Uint8>.fromAddress(at);
    _bytesAt(data, buffer.length).setAll(0, buffer);
    pointers[i] = data.cast();
    at = _align(at + buffer.length, 64);
  }
  final childPointers = (block + 8 * nb).cast<Pointer<CArrowArray>>();
  for (var i = 0; i < nc; i++) {
    final child = (block + structsAt + _arraySize * i).cast<CArrowArray>();
    childPointers[i] = child;
    _exportArrayNode(children[i], child);
  }
  Pointer<CArrowArray> dictionaryPointer = _null();
  if (dictionary != null) {
    dictionaryPointer = (block + dictionaryAt).cast();
    _exportArrayNode(dictionary, dictionaryPointer);
  }
  out.ref
    ..length = length
    ..nullCount = nullCount
    ..offset = offset
    ..nBuffers = nb
    ..nChildren = nc
    ..buffers = nb == 0 ? _null() : pointers
    ..children = nc == 0 ? _null() : childPointers
    ..dictionary = dictionaryPointer
    ..privateData = block.cast()
    ..release = _releaseArrayCallback.nativeFunction;
}

void _exportArrayNode(Array array, Pointer<CArrowArray> out) => _writeArray(
  out,
  array.length,
  array.nullCount,
  array.offset,
  _cBuffers(array),
  array.children,
  array.dictionary,
);

void _releaseArray(Pointer<CArrowArray> pointer) {
  final a = pointer.ref;
  for (var i = 0; i < a.nChildren; i++) {
    final child = a.children[i];
    final release = child.ref.release;
    if (release.address != 0) {
      release.asFunction<void Function(Pointer<CArrowArray>)>()(child);
    }
  }
  final dictionary = a.dictionary;
  if (dictionary.address != 0 && dictionary.ref.release.address != 0) {
    dictionary.ref.release.asFunction<void Function(Pointer<CArrowArray>)>()(
      dictionary,
    );
  }
  _free(a.privateData);
  a.release = Pointer.fromAddress(0);
}

/// Copies [array] into native memory at [out], and its type into
/// [outSchema] when given, as PyArrow's `Array._export_to_c`. The consumer
/// must call the release callbacks; they free the copies and may run on any
/// thread while the exporting isolate group lives.
void exportArray(
  Array array,
  Pointer<CArrowArray> out, [
  Pointer<CArrowSchema>? outSchema,
]) {
  final schema = outSchema == null
      ? null
      : _fieldNode('', array.type, true, null);
  _exportArrayNode(array, out);
  if (schema != null) _writeSchema(schema, outSchema!, _schemaRelease);
}

/// Copies [batch] into native memory as a struct array at [out], and its
/// schema into [outSchema] when given, as PyArrow's
/// `RecordBatch._export_to_c`.
void exportRecordBatch(
  RecordBatch batch,
  Pointer<CArrowArray> out, [
  Pointer<CArrowSchema>? outSchema,
]) {
  final schema = outSchema == null ? null : _schemaNode(batch.schema);
  _exportBatch(batch, out);
  if (schema != null) _writeSchema(schema, outSchema!, _schemaRelease);
}

void _exportBatch(RecordBatch batch, Pointer<CArrowArray> out) =>
    _writeArray(out, batch.numRows, 0, 0, const [null], batch.columns, null);

// ------------------------------------------------------------------ import --

/// A moved C array whose release runs once no Dart view of its buffers is
/// reachable any more.
final class _ImportedArray {
  _ImportedArray(this.pointer);
  final Pointer<CArrowArray> pointer;
  // One count for the import in progress and one per foreign buffer view.
  int live = 1;

  void drop() {
    if (--live == 0) {
      pointer.ref.release.asFunction<void Function(Pointer<CArrowArray>)>()(
        pointer,
      );
      _free(pointer.cast());
    }
  }
}

// A Dart finalizer, not a NativeFinalizer: a release needs the moved struct
// and a reference count, which no single native function takes. It runs on
// the isolate's event loop after the views are collected; allocations still
// imported when the isolate exits are not released.
final _importFinalizer = Finalizer<_ImportedArray>((owner) => owner.drop());

Pointer<CArrowArray> _takeArray(Pointer<CArrowArray> source) {
  if (source.ref.release.address == 0) {
    throw ArrowInvalid('Cannot import released ArrowArray');
  }
  final moved = _allocate<CArrowArray>(_arraySize);
  _moveStruct(source, moved, _arraySize);
  source.ref.release = _null();
  return moved;
}

T _importMoved<T>(
  Pointer<CArrowArray> source,
  T Function(Pointer<CArrowArray>, _ImportedArray) build,
) {
  final owner = _ImportedArray(_takeArray(source));
  try {
    return build(owner.pointer, owner);
  } catch (_) {
    // Nothing built survives a failure, so the producer gets its memory
    // back now rather than after the next collection.
    _importFinalizer.detach(owner);
    owner.live = 1;
    rethrow;
  } finally {
    owner.drop();
  }
}

Array _buildArray(
  Pointer<CArrowArray> pointer,
  DataType type,
  _ImportedArray owner,
  int depth,
) {
  if (depth > 64) throw ArrowInvalid('C array nesting exceeds 64');
  final a = pointer.ref;
  final storage = cDataStorage(type);
  final length = a.length;
  final offset = a.offset;
  if (length < 0 || offset < 0) {
    throw ArrowInvalid('Negative ArrowArray length or offset');
  }
  final end = offset + length;
  final nb = a.nBuffers;

  final isView =
      storage is Utf8Type && storage.offsetWidth == OffsetWidth.view ||
      storage is BinaryType && storage.offsetWidth == OffsetWidth.view;
  final expected = switch (storage) {
    NullType() || RunEndEncodedType() => 0,
    StructType() || FixedSizeListType() => 1,
    UnionType(:final mode) => mode == UnionMode.dense ? 2 : 1,
    Utf8Type() || BinaryType() when isView => 3,
    Utf8Type() || BinaryType() => 3,
    ListType(:final view) => view ? 3 : 2,
    _ => 2,
  };
  if (isView ? nb < expected : nb != expected) {
    throw ArrowInvalid(
      'Expected $expected buffers for imported type $type, '
      'ArrowArray struct has $nb',
    );
  }
  Uint8List? buffer(int index, int size, int alignment, {bool bitmap = false}) {
    final data = a.buffers[index];
    if (data.address == 0) {
      if (bitmap) return null;
      if (length != 0) {
        throw ArrowInvalid('ArrowArray struct has null data buffer $index');
      }
      return Uint8List(size);
    }
    if (size == 0) return Uint8List(0);
    final bytes = data.cast<Uint8>();
    if (data.address % alignment != 0) {
      return Uint8List.fromList(_bytesAt(bytes, size));
    }
    final view = bytes.asTypedList(size);
    owner.live++;
    _importFinalizer.attach(view, owner, detach: owner);
    return view;
  }

  Uint8List? validity() => buffer(0, (end + 7) >> 3, 1, bitmap: true);

  final fields = cDataChildFields(storage);
  if (a.nChildren != fields.length) {
    throw ArrowInvalid(
      'Expected ${fields.length} children for imported type $type, '
      'ArrowArray struct has ${a.nChildren}',
    );
  }
  final children = [
    for (var i = 0; i < fields.length; i++)
      _buildArray(a.children[i], fields[i].type, owner, depth + 1),
  ];
  Array? dictionary;
  if (storage is DictionaryType) {
    if (a.dictionary.address == 0) {
      throw ArrowInvalid('Import dictionary array: no dictionary');
    }
    dictionary = _buildArray(a.dictionary, storage.valueType, owner, depth + 1);
  } else if (a.dictionary.address != 0) {
    throw ArrowInvalid('Unexpected dictionary in imported $type array');
  }

  final List<Uint8List?> buffers;
  switch (storage) {
    case NullType():
      buffers = const [];
    case BooleanType():
      buffers = [validity(), buffer(1, (end + 7) >> 3, 1)];
    case Utf8Type() || BinaryType() when isView:
      final count = nb - 3;
      final sizesAt = a.buffers[nb - 1].cast<Uint8>();
      if (count > 0 && sizesAt.address == 0) {
        throw ArrowInvalid('ArrowArray struct has null variadic sizes');
      }
      final sizes = count == 0
          ? ByteData(0)
          : ByteData.sublistView(_bytesAt(sizesAt, 8 * count));
      buffers = [
        validity(),
        buffer(1, end * 16, 8),
        for (var i = 0; i < count; i++)
          buffer(2 + i, sizes.getInt64(8 * i, Endian.host), 1),
      ];
    case Utf8Type(:final offsetWidth) || BinaryType(:final offsetWidth):
      final width = offsetWidth == OffsetWidth.large ? 8 : 4;
      final offsets = buffer(1, (end + 1) * width, width)!;
      final data = ByteData.sublistView(offsets);
      final last = offsets.isEmpty
          ? 0
          : width == 8
          ? data.getInt64(end * 8, Endian.host)
          : data.getInt32(end * 4, Endian.host);
      buffers = [validity(), offsets, buffer(2, last, 1)];
    case ListType(:final offsetWidth, :final view):
      final width = offsetWidth == OffsetWidth.large ? 8 : 4;
      buffers = [
        validity(),
        if (view) ...[
          buffer(1, end * width, width),
          buffer(2, end * width, width),
        ] else
          buffer(1, (end + 1) * width, width),
      ];
    case MapType():
      buffers = [validity(), buffer(1, (end + 1) * 4, 4)];
    case StructType() || FixedSizeListType():
      buffers = [validity()];
    case UnionType(:final mode):
      buffers = [
        null,
        buffer(0, end, 1),
        if (mode == UnionMode.dense) buffer(1, end * 4, 4),
      ];
    case RunEndEncodedType():
      buffers = const [null];
    case FixedSizeBinaryType(:final byteWidth):
      buffers = [validity(), buffer(1, end * byteWidth, 1)];
    default:
      final width = cDataByteWidth(storage);
      buffers = [validity(), buffer(1, end * width, width > 8 ? 8 : width)];
  }
  return cDataArray(type, length, offset, buffers, children, dictionary);
}

/// The type an import names: a [DataType], or a schema pointer that is
/// imported and released.
T _withSchema<T>(
  Pointer<CArrowArray> array,
  Object schema,
  bool batch,
  T Function(Field) build,
) {
  final Field field;
  try {
    field = switch (schema) {
      DataType() when !batch => Field('', schema),
      Schema() when batch => Field('', StructType(schema.fields)),
      Pointer<CArrowSchema>() => importField(schema),
      _ => throw ArgumentError.value(
        schema,
        'schema',
        'must be a ${batch ? 'Schema' : 'DataType'} or Pointer<CArrowSchema>',
      ),
    };
  } catch (_) {
    if (array.ref.release.address != 0) _importMoved(array, (_, _) => null);
    rethrow;
  }
  return build(field);
}

/// Imports the array at [pointer] without copying, as PyArrow's
/// `Array._import_from_c`. [type] is a [DataType] or a
/// `Pointer<CArrowSchema>`, which is imported and released.
///
/// The struct is moved out (its `release` becomes null); the producer's
/// release runs once after every Dart view of the buffers has been garbage
/// collected. Buffers that are not aligned to their value width are copied.
Array importArray(Pointer<CArrowArray> pointer, Object type) =>
    _withSchema(pointer, type, false, (field) {
      return _importMoved(
        pointer,
        (moved, owner) => _buildArray(moved, field.type, owner, 0),
      );
    });

/// Imports the struct array at [pointer] as a batch without copying, as
/// PyArrow's `RecordBatch._import_from_c`. [schema] is a [Schema] or a
/// `Pointer<CArrowSchema>`, which is imported and released.
RecordBatch importRecordBatch(Pointer<CArrowArray> pointer, Object schema) {
  late final Schema resolved;
  return _withSchema(pointer, schema, true, (field) {
    resolved = schema is Schema
        ? schema
        : switch (field.type) {
            StructType(:final fields) => Schema(
              fields,
              metadata: field.metadata,
            ),
            final other => throw ArrowInvalid(
              'Cannot import schema: ArrowSchema describes non-struct type '
              '$other',
            ),
          };
    return _importMoved(pointer, (moved, owner) {
      final array = _buildArray(moved, StructType(resolved.fields), owner, 0);
      if (array.nullCount != 0) {
        throw ArrowInvalid(
          'Cannot import record batch: struct array has nulls',
        );
      }
      return cDataBatch(resolved, [
        for (final child in array.children)
          child.slice(array.offset, array.length),
      ], array.length);
    });
  });
}

// ----------------------------------------------------------------- streams --

// An exported stream's block: the schema, the count of arrays, the index of
// the next one, then the arrays, all exported up front so that every
// callback works on native memory alone.
const _streamCountAt = _schemaSize;
const _streamNextAt = _schemaSize + 8;
const _streamArraysAt = _schemaSize + 16;

void _exportStream(
  _SchemaNode schema,
  int count,
  void Function(int index, Pointer<CArrowArray> out) write,
  Pointer<CArrowArrayStream> out,
) {
  final block = _allocate<Uint8>(_streamArraysAt + _arraySize * count);
  _writeSchema(schema, block.cast(), _schemaRelease);
  (block + _streamCountAt).cast<Int64>().value = count;
  (block + _streamNextAt).cast<Int64>().value = 0;
  for (var i = 0; i < count; i++) {
    write(i, (block + _streamArraysAt + _arraySize * i).cast());
  }
  out.ref
    ..getSchema = _getSchemaCallback.nativeFunction
    ..getNext = _getNextCallback.nativeFunction
    ..getLastError = _getErrorCallback.nativeFunction
    ..privateData = block.cast()
    ..release = _releaseStreamCallback.nativeFunction;
}

int _streamGetSchema(
  Pointer<CArrowArrayStream> stream,
  Pointer<CArrowSchema> out,
) {
  final schema = stream.ref.privateData.cast<CArrowSchema>();
  _writeSchema(_readSchemaNode(schema), out, schema.ref.release.address);
  return 0;
}

int _streamGetNext(
  Pointer<CArrowArrayStream> stream,
  Pointer<CArrowArray> out,
) {
  final block = stream.ref.privateData.cast<Uint8>();
  final next = (block + _streamNextAt).cast<Int64>();
  if (next.value == (block + _streamCountAt).cast<Int64>().value) {
    out.ref.release = Pointer.fromAddress(0);
    return 0;
  }
  final array = (block + _streamArraysAt + _arraySize * next.value)
      .cast<CArrowArray>();
  _moveStruct(array, out, _arraySize);
  array.ref.release = Pointer.fromAddress(0);
  next.value++;
  return 0;
}

Pointer<Char> _streamGetLastError(Pointer<CArrowArrayStream> stream) =>
    Pointer.fromAddress(0);

void _releaseStream(Pointer<CArrowArrayStream> stream) {
  final block = stream.ref.privateData.cast<Uint8>();
  final count = (block + _streamCountAt).cast<Int64>().value;
  for (var i = (block + _streamNextAt).cast<Int64>().value; i < count; i++) {
    final array = (block + _streamArraysAt + _arraySize * i)
        .cast<CArrowArray>();
    if (array.ref.release.address != 0) _releaseArray(array);
  }
  final schema = block.cast<CArrowSchema>();
  if (schema.ref.release.address != 0) _releaseSchema(schema);
  _free(block.cast());
  stream.ref.release = Pointer.fromAddress(0);
}

/// Writes [batches] (a [Table] or an iterable of [RecordBatch]) to [out] as
/// a C stream, as PyArrow's `RecordBatchReader._export_to_c`. [schema] is
/// required for an iterable that may be empty.
///
/// Every batch is copied into native memory now, so that the stream's
/// callbacks, like the release callbacks, may run on any thread.
void exportRecordBatchStream(
  Object batches,
  Pointer<CArrowArrayStream> out, {
  Schema? schema,
}) {
  final List<RecordBatch> list;
  switch (batches) {
    case Table():
      list = batches.toBatches();
      schema ??= batches.schema;
    case Iterable<RecordBatch>():
      list = batches.toList();
    default:
      throw ArgumentError.value(
        batches,
        'batches',
        'must be a Table or Iterable<RecordBatch>',
      );
  }
  schema ??= list.isEmpty
      ? throw ArgumentError('An empty stream needs a schema')
      : list.first.schema;
  for (final batch in list) {
    if (!batch.schema.equals(schema)) {
      throw ArrowInvalid('Batch schema does not match the stream schema');
    }
  }
  _exportStream(
    _schemaNode(schema),
    list.length,
    (i, out) => _exportBatch(list[i], out),
    out,
  );
}

/// Writes [chunked]'s chunks to [out] as a C stream of arrays, as PyArrow's
/// `ChunkedArray._export_to_c`.
void exportChunkedArray(ChunkedArray chunked, Pointer<CArrowArrayStream> out) {
  final chunks = chunked.chunks;
  _exportStream(
    _fieldNode('', chunked.type, true, null),
    chunks.length,
    (i, out) => _exportArrayNode(chunks[i], out),
    out,
  );
}

final _streamFinalizer = Finalizer<Pointer<CArrowArrayStream>>(_closeStream);

void _closeStream(Pointer<CArrowArrayStream> stream) {
  if (stream.ref.release.address != 0) {
    stream.ref.release.asFunction<void Function(Pointer<CArrowArrayStream>)>()(
      stream,
    );
  }
  _free(stream.cast());
}

/// A C stream of record batches imported by [importRecordBatchStream], as
/// PyArrow's `RecordBatchReader`. Iterating reads the remaining batches.
final class RecordBatchReader extends Iterable<RecordBatch> {
  RecordBatchReader._(this._stream, this.schema) {
    _streamFinalizer.attach(this, _stream, detach: this);
  }

  final Pointer<CArrowArrayStream> _stream;
  bool _closed = false;

  /// The schema of every batch.
  final Schema schema;

  /// The next batch, or null at the end of the stream.
  RecordBatch? readNextBatch() {
    if (_closed) throw ArrowInvalid('Cannot read from a closed stream');
    final out = _allocate<CArrowArray>(_arraySize);
    try {
      _check(
        _stream,
        _stream.ref.getNext
            .asFunction<
              int Function(Pointer<CArrowArrayStream>, Pointer<CArrowArray>)
            >()(_stream, out),
      );
      if (out.ref.release.address == 0) return null;
      return importRecordBatch(out, schema);
    } finally {
      _free(out.cast());
    }
  }

  /// The remaining batches as a table, as PyArrow's `read_all`.
  Table readAll() => Table.fromBatches(toList(), schema: schema);

  /// Releases the stream; batches already read stay valid.
  void close() {
    if (_closed) return;
    _closed = true;
    _streamFinalizer.detach(this);
    _closeStream(_stream);
  }

  @override
  Iterator<RecordBatch> get iterator => _BatchIterator(this);
}

final class _BatchIterator implements Iterator<RecordBatch> {
  _BatchIterator(this._reader);
  final RecordBatchReader _reader;
  RecordBatch? _current;

  @override
  RecordBatch get current => _current!;

  @override
  bool moveNext() => (_current = _reader.readNextBatch()) != null;
}

void _check(Pointer<CArrowArrayStream> stream, int code) {
  if (code == 0) return;
  final error = stream.ref.getLastError
      .asFunction<Pointer<Char> Function(Pointer<CArrowArrayStream>)>()(stream);
  final message = error.address == 0 ? 'C stream error $code' : _cString(error);
  // ENOSYS is 38 on Linux, 78 on macOS and 40 on Windows.
  if (code == 38 || code == 78 || code == 40) {
    throw ArrowNotImplementedError(message);
  }
  throw ArrowInvalid(message);
}

Pointer<CArrowArrayStream> _takeStream(Pointer<CArrowArrayStream> source) {
  if (source.ref.release.address == 0) {
    throw ArrowInvalid('Cannot import released ArrowArrayStream');
  }
  final moved = _allocate<CArrowArrayStream>(_streamSize);
  _moveStruct(source, moved, _streamSize);
  source.ref.release = _null();
  return moved;
}

T _streamSchema<T>(
  Pointer<CArrowArrayStream> stream,
  T Function(Pointer<CArrowSchema>) read,
) {
  final out = _allocate<CArrowSchema>(_schemaSize);
  try {
    out.ref.release = _null();
    _check(
      stream,
      stream.ref.getSchema
          .asFunction<
            int Function(Pointer<CArrowArrayStream>, Pointer<CArrowSchema>)
          >()(stream, out),
    );
    return _consumeSchema(out, read);
  } finally {
    _free(out.cast());
  }
}

/// Imports the C stream at [pointer], as PyArrow's
/// `RecordBatchReader._import_from_c`. The struct is moved out; the stream
/// is released by [RecordBatchReader.close] or when the reader is
/// garbage collected.
RecordBatchReader importRecordBatchStream(Pointer<CArrowArrayStream> pointer) {
  final stream = _takeStream(pointer);
  try {
    return RecordBatchReader._(stream, _streamSchema(stream, _readSchema));
  } catch (_) {
    _closeStream(stream);
    rethrow;
  }
}

/// Imports and releases the C stream of arrays at [pointer], as PyArrow's
/// `ChunkedArray._import_from_c`; the chunks are zero-copy.
ChunkedArray importChunkedArray(Pointer<CArrowArrayStream> pointer) {
  final stream = _takeStream(pointer);
  final out = _allocate<CArrowArray>(_arraySize);
  try {
    final type = _streamSchema(stream, (p) => _readField(p, 0).type);
    final getNext = stream.ref.getNext
        .asFunction<
          int Function(Pointer<CArrowArrayStream>, Pointer<CArrowArray>)
        >();
    final chunks = <Array>[];
    while (true) {
      _check(stream, getNext(stream, out));
      if (out.ref.release.address == 0) break;
      chunks.add(importArray(out, type));
    }
    return ChunkedArray(chunks, type: type);
  } finally {
    _free(out.cast());
    _closeStream(stream);
  }
}
