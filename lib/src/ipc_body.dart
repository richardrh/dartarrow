part of 'core.dart';

// RecordBatch/DictionaryBatch bodies (https://arrow.apache.org/docs/format/
// Columnar.html). Each array contributes one FieldNode plus the buffers its
// layout prescribes, in depth-first pre-order. Reading builds zero-copy
// [Array.fromBuffers] views over uncompressed bodies; writing emits the
// arrays' physical buffers, rebasing sliced arrays so every written array
// starts at offset zero.

final class _IpcNode {
  const _IpcNode(this.length, this.nullCount);
  final int length;
  final int nullCount;
}

final class _IpcBufferRef {
  const _IpcBufferRef(this.offset, this.length);
  final int offset;
  final int length;
}

/// Fixed byte width of [type]'s values buffer, or null when [type] has a
/// different layout. [type] must not carry extension wrappers.
int? _ipcFixedWidth(DataType type) => switch (type) {
  IntegerType(:final bitWidth) ||
  FloatingType(:final bitWidth) ||
  DecimalType(:final bitWidth) => bitWidth ~/ 8,
  FixedSizeBinaryType(:final byteWidth) => byteWidth,
  DateType(:final unit) => unit == DateUnit.day ? 4 : 8,
  TimeType(:final unit) => _ipcTimeIndex(unit) < 2 ? 4 : 8,
  TimestampType() || DurationType() => 8,
  IntervalType(:final unit) => switch (unit) {
    IntervalUnit.yearMonth => 4,
    IntervalUnit.dayTime => 8,
    IntervalUnit.monthDayNano => 16,
  },
  DictionaryType(:final indexType) => (indexType as IntegerType).bitWidth ~/ 8,
  _ => null,
};

/// [type] without extension wrappers (dictionary encodings are kept).
DataType _ipcUnwrapExtensions(DataType type) {
  var depth = 0;
  while (type is ExtensionType) {
    if (++depth > 64) throw UnsupportedError('IPC wrapper nesting exceeds 64');
    type = type.storageType;
  }
  return type;
}

/// Offset entry size of a variable-length binary/string/list layout.
int _ipcOffsetWidth(DataType type) => switch (type) {
  Utf8Type(offsetWidth: OffsetWidth.large) ||
  BinaryType(offsetWidth: OffsetWidth.large) ||
  ListType(offsetWidth: OffsetWidth.large) => 8,
  _ => 4,
};

bool _ipcIsView(DataType type) => switch (type) {
  Utf8Type(offsetWidth: OffsetWidth.view) ||
  BinaryType(offsetWidth: OffsetWidth.view) => true,
  ListType(:final view) => view,
  _ => false,
};

int _ipcReadOffset(ByteData data, int index, int width) => width == 4
    ? data.getInt32(index * 4, Endian.little)
    : _ipcGetInt64(data, index * 8);

// ----------------------------------------------------------------- reader --

/// Running totals shared across one read: decoded field node lengths
/// (`maxValues`) and decompressed buffer bytes (`maxDecompressedBytes`).
final class _IpcValueBudget {
  _IpcValueBudget(this.limits);
  _IpcValueBudget._copy(this.limits, this.used, this.decompressed);
  final IpcLimits limits;
  int used = 0;
  int decompressed = 0;

  /// A budget starting from this one's current totals.
  _IpcValueBudget copy() => _IpcValueBudget._copy(limits, used, decompressed);

  void charge(int count) {
    used += count;
    if (used > limits.maxValues) {
      throw _ipcLimitError(
        'Decoded value count',
        used,
        'maxValues',
        limits.maxValues,
      );
    }
  }

  /// Charges [size] decompressed bytes before they are allocated.
  void chargeDecompressed(int size) {
    decompressed += size;
    if (decompressed > limits.maxDecompressedBytes) {
      throw _ipcLimitError(
        'Total decompressed buffer size',
        decompressed,
        'maxDecompressedBytes',
        limits.maxDecompressedBytes,
      );
    }
  }
}

final class _IpcBodyReader {
  _IpcBodyReader(
    this.body,
    this.nodes,
    this.buffers,
    this.variadicCounts,
    this.codec,
    this.limits,
    this.budget,
    this.dictionary, {
    this.v4 = false,
    this.swap = false,
  });

  final Uint8List body;
  final List<_IpcNode> nodes;
  final List<_IpcBufferRef> buffers;
  final List<int> variadicCounts;

  /// BodyCompression codec (0 = LZ4_FRAME, 1 = ZSTD) or null if uncompressed.
  final int? codec;
  final IpcLimits limits;
  final _IpcValueBudget budget;

  /// Resolves an IPC dictionary id to the current dictionary snapshot.
  final Array Function(int id) dictionary;

  /// Whether the message uses metadata V4, whose unions have a validity
  /// buffer.
  final bool v4;

  /// Whether buffers are big-endian and must be byte-swapped.
  final bool swap;

  /// [bytes] with each [width]-byte value reversed when [swap] is set.
  Uint8List swapped(Uint8List bytes, int width) =>
      swap ? _ipcSwap(bytes, width) : bytes;

  int _node = 0;
  int _buffer = 0;
  int _variadic = 0;
  int _decompressed = 0;
  int _viewBytes = 0;

  /// Charges the lengths of the valid views in [views] against
  /// `maxMessageBytes` for this message, so view validation work stays
  /// proportional to the message bound however often views alias data.
  void chargeViews(Uint8List views, Buffer? validity, int length) {
    final data = ByteData.sublistView(views);
    final bits = validity?._bytes;
    final count = length < views.length ~/ 16 ? length : views.length ~/ 16;
    for (var i = 0; i < count; i++) {
      if (bits != null &&
          (i >> 3 >= bits.length || (bits[i >> 3] >> (i & 7)) & 1 == 0)) {
        continue;
      }
      final size = data.getInt32(i * 16, Endian.little);
      if (size <= 0) continue;
      _viewBytes += size;
      if (_viewBytes > limits.maxMessageBytes) {
        throw _ipcLimitError(
          'View data bytes referenced by one message',
          _viewBytes,
          'maxMessageBytes',
          limits.maxMessageBytes,
        );
      }
    }
  }

  int depth = 0;

  _IpcNode node() {
    if (_node >= nodes.length) {
      throw const FormatException('RecordBatch has too few field nodes');
    }
    final n = nodes[_node++];
    if (n.length < 0) {
      throw FormatException('Invalid field node length ${n.length}');
    }
    if (n.length > limits.maxRows) {
      throw _ipcLimitError(
        'Field node length',
        n.length,
        'maxRows',
        limits.maxRows,
      );
    }
    if (n.nullCount < 0 || n.nullCount > n.length) {
      throw FormatException('Invalid null count ${n.nullCount}');
    }
    budget.charge(n.length);
    return n;
  }

  Uint8List buffer() {
    if (_buffer >= buffers.length) {
      throw const FormatException('RecordBatch has too few buffers');
    }
    final ref = buffers[_buffer++];
    if (ref.offset < 0 ||
        ref.length < 0 ||
        ref.offset > body.length - ref.length) {
      throw FormatException(
        'Buffer [${ref.offset}, +${ref.length}) exceeds body of '
        '${body.length} bytes',
      );
    }
    final raw = Uint8List.sublistView(
      body,
      ref.offset,
      ref.offset + ref.length,
    );
    final codec = this.codec;
    if (codec == null || raw.isEmpty) return raw;
    return _ipcDecompress(raw, codec, (size, copied) {
      final total = _decompressed + size;
      if (total > limits.maxMessageBytes) {
        throw _ipcLimitError(
          'Decompressed body size',
          total,
          'maxMessageBytes',
          limits.maxMessageBytes,
        );
      }
      if (copied) budget.chargeDecompressed(size);
      _decompressed = total;
    });
  }

  /// The validity bitmap of [n], or null when every slot is valid.
  Buffer? validity(_IpcNode n) {
    final bitmap = buffer();
    if (bitmap.isEmpty) {
      if (n.nullCount != 0) {
        throw const FormatException(
          'Missing validity bitmap for node with nulls',
        );
      }
      return null;
    }
    return Buffer(bitmap);
  }

  /// An offsets buffer of [n]; empty arrays may omit it entirely.
  Buffer offsets(_IpcNode n, int width) {
    final bytes = buffer();
    if (n.length == 0 && bytes.isEmpty) return Buffer(Uint8List(width));
    return Buffer(swapped(bytes, width));
  }

  int variadicCount() {
    if (_variadic >= variadicCounts.length) {
      throw const FormatException('Missing variadic buffer count');
    }
    return variadicCounts[_variadic++];
  }

  void finish() {
    if (_node != nodes.length ||
        _buffer != buffers.length ||
        _variadic != variadicCounts.length) {
      throw const FormatException(
        'RecordBatch has unconsumed nodes, buffers or variadic counts',
      );
    }
  }
}

/// Reads one array of [type] whose IPC field descriptor is [field]. For a
/// dictionary batch [type] is the dictionary value type while [field] is the
/// dictionary-encoded field, whose children describe the value type.
Array _ipcReadArray(_IpcBodyReader r, DataType type, _IpcField field) {
  if (++r.depth > r.limits.maxDepth) {
    throw _ipcLimitError(
      'Arrow nesting depth',
      r.depth,
      'maxDepth',
      r.limits.maxDepth,
    );
  }
  try {
    return _ipcReadArrayAt(r, type, field);
  } finally {
    r.depth--;
  }
}

Array _ipcReadArrayAt(_IpcBodyReader r, DataType type, _IpcField field) {
  final storage = _ipcUnwrapExtensions(type);
  if (storage is IntegerType) _ipcRejectBindingInteger(storage);
  List<Array> readChildren(List<Field> fields) {
    if (fields.length != field.children.length) {
      throw const FormatException('IPC field children do not match type');
    }
    return [
      for (var i = 0; i < fields.length; i++)
        _ipcReadArray(r, fields[i].type, field.children[i]),
    ];
  }

  final n = r.node();
  switch (storage) {
    case NullType():
      return Array.fromBuffers(type, n.length, const []);
    case DictionaryType():
      final id = field.dictionaryId;
      if (id == null) {
        throw const FormatException('Dictionary field lacks a dictionary id');
      }
      final validity = r.validity(n);
      final indices = Buffer(r.swapped(r.buffer(), _ipcFixedWidth(storage)!));
      return Array.fromBuffers(
        type,
        n.length,
        [validity, indices],
        dictionary: r.dictionary(id),
        nullCount: n.nullCount,
      );
    case UnionType(:final mode, :final fields):
      if (n.nullCount != 0) {
        throw const FormatException('Union cannot have a top-level null count');
      }
      // Metadata V4 unions and run-end encoded arrays carry an (all-valid)
      // validity buffer.
      if (r.v4) r.buffer();
      final typeIds = Buffer(r.buffer());
      final offsets = mode == UnionMode.dense
          ? Buffer(r.swapped(r.buffer(), 4))
          : null;
      return Array.fromBuffers(type, n.length, [
        null,
        typeIds,
        ?offsets,
      ], children: readChildren(fields));
    case RunEndEncodedType(:final runEndsField, :final valuesField):
      if (n.nullCount != 0) {
        throw const FormatException(
          'Run-end encoded parent null count must be zero',
        );
      }
      if (r.v4) r.buffer();
      return Array.fromBuffers(type, n.length, const [
        null,
      ], children: readChildren([runEndsField, valuesField]));
    default:
  }
  final validity = r.validity(n);
  final List<Buffer?> buffers;
  var children = const <Array>[];
  switch (storage) {
    case BooleanType():
      buffers = [validity, Buffer(r.buffer())];
    case Utf8Type() || BinaryType() when _ipcIsView(storage):
      final viewBytes = r.swap ? _ipcSwapViews(r.buffer()) : r.buffer();
      r.chargeViews(viewBytes, validity, n.length);
      final views = Buffer(viewBytes);
      final count = r.variadicCount();
      if (count < 0) {
        throw FormatException('Invalid variadic buffer count $count');
      }
      if (count > r.limits.maxBuffers) {
        throw _ipcLimitError(
          'Variadic buffer count',
          count,
          'maxBuffers',
          r.limits.maxBuffers,
        );
      }
      buffers = [
        validity,
        views,
        for (var i = 0; i < count; i++) Buffer(r.buffer()),
      ];
    case Utf8Type() || BinaryType():
      final offsets = r.offsets(n, _ipcOffsetWidth(storage));
      buffers = [validity, offsets, Buffer(r.buffer())];
    case ListType(valueField: final field, :final view):
      final offsets = r.offsets(n, _ipcOffsetWidth(storage));
      buffers = [
        validity,
        offsets,
        if (view) Buffer(r.swapped(r.buffer(), _ipcOffsetWidth(storage))),
      ];
      children = readChildren([field]);
    case MapType():
      buffers = [validity, r.offsets(n, 4)];
      children = readChildren([storage.entriesField]);
    case FixedSizeListType(valueField: final field):
      buffers = [validity];
      children = readChildren([field]);
    case StructType(:final fields):
      buffers = [validity];
      children = readChildren(fields);
    default:
      if (_ipcFixedWidth(storage) == null) {
        throw UnsupportedError('No standard Arrow IPC layout for $type');
      }
      final values = r.buffer();
      buffers = [
        validity,
        Buffer(r.swap ? _ipcSwapFixed(values, storage) : values),
      ];
  }
  return Array.fromBuffers(
    type,
    n.length,
    buffers,
    children: children,
    nullCount: n.nullCount,
  );
}

// ----------------------------------------------------------------- writer --

final class _IpcBodyWriter {
  _IpcBodyWriter([this.codec, this.v4 = false]);

  /// Compresses every non-empty buffer when set.
  final Codec? codec;

  /// Whether to write the metadata V4 layout (unions with validity).
  final bool v4;
  final List<_IpcNode> nodes = [];
  final List<_IpcBufferRef> buffers = [];
  final List<int> variadicCounts = [];
  final BytesBuilder _bytes = BytesBuilder(copy: false);
  int _length = 0;

  Uint8List takeBytes() => _bytes.takeBytes();

  void node(int length, int nullCount) =>
      nodes.add(_IpcNode(length, nullCount));

  /// Appends [bytes] as the next buffer, padding the body to 8 bytes.
  void buffer(Uint8List bytes) {
    final codec = this.codec;
    if (codec != null && bytes.isNotEmpty) {
      // A buffer that does not shrink is stored raw under length -1.
      final compressed = codec.compress(bytes).bytes;
      final smaller = compressed.length < bytes.length;
      final payload = smaller ? compressed : bytes;
      final framed = Uint8List(8 + payload.length)
        ..setRange(8, 8 + payload.length, payload);
      ByteData.sublistView(framed)
          .setInt64(0, smaller ? bytes.length : -1, Endian.little);
      bytes = framed;
    }
    buffers.add(_IpcBufferRef(_length, bytes.length));
    _bytes.add(bytes);
    final padding = (-bytes.length) % 8;
    if (padding > 0) _bytes.add(Uint8List(padding));
    _length += bytes.length + padding;
  }
}

/// [length] bits of [bits] starting at bit [offset], re-based to bit zero.
/// A null bitmap means all bits are set.
Uint8List _ipcBitmap(Uint8List? bits, int offset, int length) {
  final count = (length + 7) >> 3;
  if (bits == null) {
    final out = Uint8List(count)..fillRange(0, count, 0xff);
    if (length % 8 != 0) out[count - 1] = (1 << (length % 8)) - 1;
    return out;
  }
  if (offset % 8 == 0) {
    return Uint8List.sublistView(bits, offset >> 3, (offset >> 3) + count);
  }
  final out = Uint8List(count);
  for (var i = 0; i < length; i++) {
    final j = offset + i;
    if (bits[j >> 3] & (1 << (j & 7)) != 0) out[i >> 3] |= 1 << (i & 7);
  }
  return out;
}

Uint8List _ipcSlice(Uint8List? bytes, int start, int end) =>
    bytes == null ? Uint8List(0) : Uint8List.sublistView(bytes, start, end);

/// Offsets `[offset, offset + length]` of [bytes] re-based to start at zero,
/// plus the original first and last offsets.
(Uint8List, int, int) _ipcRebasedOffsets(
  Uint8List bytes,
  int width,
  int offset,
  int length,
) {
  final data = ByteData.sublistView(bytes);
  final first = _ipcReadOffset(data, offset, width);
  final last = _ipcReadOffset(data, offset + length, width);
  if (first == 0) {
    return (
      Uint8List.sublistView(
        bytes,
        offset * width,
        (offset + length + 1) * width,
      ),
      first,
      last,
    );
  }
  final out = Uint8List((length + 1) * width);
  final target = ByteData.sublistView(out);
  for (var i = 0; i <= length; i++) {
    final value = _ipcReadOffset(data, offset + i, width) - first;
    if (width == 4) {
      target.setInt32(i * 4, value, Endian.little);
    } else {
      target.setInt64(i * 8, value, Endian.little);
    }
  }
  return (out, first, last);
}

/// The offsets of a dense union [array]'s window and its children, both
/// narrowed to the child ranges the window refers to.
(Uint8List, List<Array>) _ipcTrimDenseUnion(Array array, UnionType type) {
  final children = array.children;
  final first = [for (final child in children) child.length];
  final end = List.filled(children.length, 0);
  final slots = [
    for (var i = 0; i < array.length; i++)
      _unionSlot(array, type, array.offset + i),
  ];
  for (final (child, position) in slots) {
    if (position < first[child]) first[child] = position;
    if (position >= end[child]) end[child] = position + 1;
  }
  var rebase = false;
  for (var c = 0; c < children.length; c++) {
    if (end[c] == 0) first[c] = 0;
    rebase |= first[c] != 0;
  }
  return (
    rebase
        ? _offsetsBytes([
            for (final (child, position) in slots) position - first[child],
          ], 4)
        : _ipcSlice(
            array._physicalBuffers[2],
            array.offset * 4,
            (array.offset + array.length) * 4,
          ),
    [
      for (var c = 0; c < children.length; c++)
        children[c].slice(first[c], end[c] - first[c]),
    ],
  );
}

/// The offsets of a list view [array]'s window and its child, both narrowed
/// to the child range the window refers to.
(Uint8List, Array) _ipcTrimListView(Array array, int width) {
  final child = array.children.single;
  var first = child.length;
  var end = 0;
  for (var i = 0; i < array.length; i++) {
    final (start, size) = _listRange(array, array.offset + i);
    if (size == 0) continue;
    if (start < first) first = start;
    if (start + size > end) end = start + size;
  }
  if (first == 0 && end == child.length) {
    return (
      _ipcSlice(
        array._physicalBuffers[1],
        array.offset * width,
        (array.offset + array.length) * width,
      ),
      child,
    );
  }
  if (end == 0) first = 0;
  return (
    _offsetsBytes([
      for (var i = 0; i < array.length; i++)
        switch (_listRange(array, array.offset + i)) {
          (_, 0) => 0,
          (final start, _) => start - first,
        },
    ], width),
    child.slice(first, end - first),
  );
}

void _ipcWriteArray(_IpcBodyWriter w, Array array) {
  final type = _ipcUnwrapExtensions(array.type);
  final offset = array.offset;
  final length = array.length;
  final buffers = array._physicalBuffers;
  if (type is IntegerType) _ipcRejectBindingInteger(type);
  switch (type) {
    case NullType():
      w.node(length, length);
      return;
    case UnionType(:final mode):
      w.node(length, 0);
      if (w.v4) w.buffer(Uint8List(0));
      w.buffer(_ipcSlice(buffers[1], offset, offset + length));
      if (mode == UnionMode.dense) {
        final (offsets, children) = _ipcTrimDenseUnion(array, type);
        w.buffer(offsets);
        for (final child in children) {
          _ipcWriteArray(w, child);
        }
      } else {
        for (final child in array.children) {
          _ipcWriteArray(w, child.slice(offset, length));
        }
      }
      return;
    case RunEndEncodedType():
      w.node(length, 0);
      if (w.v4) w.buffer(Uint8List(0));
      _ipcWriteRunEnds(w, array);
      return;
    default:
  }
  final nulls = array.nullCount;
  w.node(length, nulls);
  w.buffer(nulls == 0 ? Uint8List(0) : _ipcBitmap(buffers[0], offset, length));
  switch (type) {
    case BooleanType():
      w.buffer(_ipcBitmap(buffers[1], offset, length));
    case Utf8Type() || BinaryType() when _ipcIsView(type):
      w.buffer(_ipcSlice(buffers[1], offset * 16, (offset + length) * 16));
      w.variadicCounts.add(buffers.length - 2);
      for (var i = 2; i < buffers.length; i++) {
        w.buffer(buffers[i] ?? Uint8List(0));
      }
    case Utf8Type() || BinaryType():
      final width = _ipcOffsetWidth(type);
      final (offsets, first, last) = _ipcRebasedOffsets(
        buffers[1]!,
        width,
        offset,
        length,
      );
      w.buffer(offsets);
      w.buffer(_ipcSlice(buffers[2], first, last));
    case ListType(:final view) when view:
      final width = _ipcOffsetWidth(type);
      final (offsets, child) = _ipcTrimListView(array, width);
      w.buffer(offsets);
      w.buffer(
        _ipcSlice(buffers[2], offset * width, (offset + length) * width),
      );
      _ipcWriteArray(w, child);
    case ListType() || MapType():
      final (offsets, first, last) = _ipcRebasedOffsets(
        buffers[1]!,
        _ipcOffsetWidth(type),
        offset,
        length,
      );
      w.buffer(offsets);
      _ipcWriteArray(w, array.children[0].slice(first, last - first));
    case FixedSizeListType(:final size):
      _ipcWriteArray(w, array.children[0].slice(offset * size, length * size));
    case StructType():
      for (final child in array.children) {
        _ipcWriteArray(w, child.slice(offset, length));
      }
    default:
      final width = _ipcFixedWidth(type);
      if (width == null) {
        throw UnsupportedError('No standard Arrow IPC layout for $type');
      }
      w.buffer(
        _ipcSlice(buffers[1], offset * width, (offset + length) * width),
      );
  }
}

/// Writes the run ends and values children of a run-end encoded [array],
/// keeping only the runs that overlap its logical window.
void _ipcWriteRunEnds(_IpcBodyWriter w, Array array) {
  final ends = array.children[0];
  final values = array.children[1];
  final width = (ends.type as IntegerType).bitWidth ~/ 8;
  final data = ByteData.sublistView(ends._physicalBuffers[1]!);
  int end(int i) => switch (width) {
    2 => data.getInt16((ends.offset + i) * 2, Endian.little),
    4 => data.getInt32((ends.offset + i) * 4, Endian.little),
    _ => _ipcGetInt64(data, (ends.offset + i) * 8),
  };
  final start = array.offset;
  final stop = start + array.length;
  var first = 0;
  var last = -1;
  if (array.length > 0) {
    while (first < ends.length && end(first) <= start) {
      first++;
    }
    last = first;
    while (last < ends.length && end(last) < stop) {
      last++;
    }
    if (last >= ends.length) {
      throw StateError('Run ends do not cover the array length');
    }
  }
  final runs = last - first + 1;
  final out = Uint8List(runs * width);
  final target = ByteData.sublistView(out);
  for (var i = 0; i < runs; i++) {
    final value = math.min(end(first + i) - start, array.length);
    switch (width) {
      case 2:
        target.setInt16(i * 2, value, Endian.little);
      case 4:
        target.setInt32(i * 4, value, Endian.little);
      default:
        target.setInt64(i * 8, value, Endian.little);
    }
  }
  w.node(runs, 0);
  w.buffer(Uint8List(0));
  w.buffer(out);
  _ipcWriteArray(w, values.slice(first, runs));
}

/// A copy of [bytes] with each [width]-byte value reversed.
Uint8List _ipcSwap(Uint8List bytes, int width) {
  if (width <= 1) return bytes;
  final out = Uint8List(bytes.length);
  final whole = bytes.length - bytes.length % width;
  for (var i = 0; i < whole; i += width) {
    for (var j = 0; j < width; j++) {
      out[i + j] = bytes[i + width - 1 - j];
    }
  }
  return out;
}

/// Big-endian fixed-width values of [type] in little-endian order.
Uint8List _ipcSwapFixed(Uint8List bytes, DataType type) {
  switch (type) {
    case FixedSizeBinaryType():
      return bytes;
    case IntervalType(unit: IntervalUnit.monthDayNano):
      final out = _ipcSwap(bytes, 4);
      for (var i = 8; i + 8 <= bytes.length; i += 16) {
        for (var j = 0; j < 8; j++) {
          out[i + j] = bytes[i + 7 - j];
        }
      }
      return out;
    case IntervalType(unit: IntervalUnit.dayTime):
      return _ipcSwap(bytes, 4);
    default:
      return _ipcSwap(bytes, _ipcFixedWidth(type)!);
  }
}

/// Big-endian binary views in little-endian order: the length, and for
/// out-of-line views the buffer index and offset, are swapped.
Uint8List _ipcSwapViews(Uint8List bytes) {
  final out = Uint8List.fromList(bytes);
  void swap4(int at) {
    for (var j = 0; j < 4; j++) {
      out[at + j] = bytes[at + 3 - j];
    }
  }

  final data = ByteData.sublistView(out);
  for (var i = 0; i + 16 <= bytes.length; i += 16) {
    swap4(i);
    if (data.getInt32(i, Endian.little) > 12) {
      swap4(i + 8);
      swap4(i + 12);
    }
  }
  return out;
}
