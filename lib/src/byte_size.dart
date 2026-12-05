part of 'core.dart';

// Ports of Arrow C++ arrow/util/byte_size.cc, which back PyArrow's `nbytes`
// and `get_total_buffer_size`.

/// Bytes of every buffer range [array] references, honouring offsets; the
/// dictionary of a dictionary array is always counted whole
/// (`util::ReferencedBufferSize`).
int _referencedBufferSize(Array array) =>
    _referencedRange(array, array.type, array.offset, array.length);

int _referencedRange(Array array, DataType type, int offset, int length) {
  final t = _physicalType(type);
  final buffers = array._physicalBuffers;
  int bitmap() {
    if (buffers.isEmpty || buffers[0] == null) return 0;
    return _coveringBytes(offset, length);
  }

  int fixed(int bitWidth) {
    final start = offset * bitWidth;
    return ((start + length * bitWidth + 7) >> 3) - (start >> 3);
  }

  int offsetAt(int width, int index) {
    final data = ByteData.sublistView(buffers[1]!);
    return width == 4
        ? data.getInt32(index * 4, Endian.little)
        : _int64At(data, index * 8);
  }

  switch (t) {
    case NullType():
      return 0;
    case Utf8Type(offsetWidth: OffsetWidth.view) ||
        BinaryType(offsetWidth: OffsetWidth.view):
      var sum = bitmap() + 16 * length;
      for (var i = 2; i < buffers.length; i++) {
        sum += buffers[i]?.length ?? 0;
      }
      return sum;
    case Utf8Type() || BinaryType():
      final width = _offsetSize(t);
      if (length == 0 && buffers[1]!.isEmpty) return bitmap();
      final start = offsetAt(width, offset);
      final end = offsetAt(width, offset + length);
      return bitmap() + width * length + (end - start);
    case ListType(view: true):
      final width = _offsetSize(t);
      final child = array.children[0];
      return bitmap() +
          2 * width * length +
          _referencedRange(child, child.type, child.offset, child.length);
    case ListType() || MapType():
      final width = _offsetSize(t);
      final child = array.children[0];
      if (length == 0 && buffers[1]!.isEmpty) return bitmap();
      final start = offsetAt(width, offset);
      final end = offsetAt(width, offset + length);
      return bitmap() +
          width * length +
          _referencedRange(
            child,
            child.type,
            child.offset + start,
            end - start,
          );
    case FixedSizeListType(:final size):
      final child = array.children[0];
      return bitmap() +
          _referencedRange(
            child,
            child.type,
            child.offset + offset * size,
            length * size,
          );
    case StructType():
      // Arrow C++ does not count the struct's own validity bitmap.
      var sum = 0;
      for (final child in array.children) {
        sum += _referencedRange(
          child,
          child.type,
          child.offset + offset,
          length,
        );
      }
      return sum;
    case UnionType(:final mode):
      var sum = fixed(8);
      if (mode == UnionMode.sparse) {
        for (final child in array.children) {
          sum += _referencedRange(
            child,
            child.type,
            child.offset + offset,
            length,
          );
        }
        return sum;
      }
      sum += fixed(32);
      final ids = buffers[1]!;
      final offsets = List<int>.filled(array.children.length, 0);
      final lengths = List<int>.filled(array.children.length, 0);
      for (var i = 0; i < offset + length; i++) {
        final child = t.childIndexForTypeId(ids[i].toSigned(8));
        if (i < offset) {
          offsets[child]++;
        } else {
          lengths[child]++;
        }
      }
      for (var i = 0; i < array.children.length; i++) {
        final child = array.children[i];
        sum += _referencedRange(
          child,
          child.type,
          child.offset + offsets[i],
          lengths[i],
        );
      }
      return sum;
    case RunEndEncodedType():
      var physicalOffset = 0;
      var physicalLength = 0;
      if (length > 0) {
        physicalOffset = _runIndex(array, t, offset);
        physicalLength =
            _runIndex(array, t, offset + length - 1) - physicalOffset + 1;
      }
      var sum = 0;
      for (final child in array.children) {
        sum += _referencedRange(
          child,
          child.type,
          child.offset + physicalOffset,
          physicalLength,
        );
      }
      return sum;
    case DictionaryType():
      final dictionary = array.dictionary!;
      return bitmap() +
          fixed(_byteWidth(t) * 8) +
          _referencedRange(
            dictionary,
            dictionary.type,
            dictionary.offset,
            dictionary.length,
          );
    case BooleanType():
      return bitmap() + fixed(1);
    default:
      return bitmap() + fixed(_byteWidth(t) * 8);
  }
}

int _coveringBytes(int offset, int length) =>
    ((offset + length + 7) >> 3) - (offset >> 3);

/// Sum of the sizes of every distinct buffer of [arrays], their children
/// and dictionaries, ignoring offsets (`util::TotalBufferSize`). Buffers are
/// distinct by start address, as in Arrow C++.
int _totalBufferSize(Iterable<Array> arrays) {
  final seen = HashMap<ByteBuffer, Set<int>>.identity();
  int visit(Array array) {
    var sum = 0;
    for (final bytes in array._physicalBuffers) {
      if (bytes == null) continue;
      if ((seen[bytes.buffer] ??= <int>{}).add(bytes.offsetInBytes)) {
        sum += bytes.length;
      }
    }
    for (final child in array.children) {
      sum += visit(child);
    }
    final dictionary = array.dictionary;
    if (dictionary != null) sum += visit(dictionary);
    return sum;
  }

  var total = 0;
  for (final array in arrays) {
    total += visit(array);
  }
  return total;
}
