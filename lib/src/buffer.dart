part of 'core.dart';

/// A view of contiguous bytes, as PyArrow's `Buffer`.
///
/// [Buffer.new] borrows read-only bytes: the owner must not mutate its
/// storage while consumers require a stable snapshot; [toBytes] creates an
/// owned copy. [allocateBuffer] creates a mutable buffer whose [bytes] can be
/// written.
final class Buffer {
  Buffer(Uint8List bytes, {Object? owner})
    : _bytes = bytes.asUnmodifiableView(),
      _owner = owner ?? bytes,
      parent = null,
      isMutable = false;

  Buffer._borrowed(this._bytes, this._owner) : parent = null, isMutable = false;

  Buffer._mutable(Uint8List bytes)
    : _bytes = bytes,
      _owner = bytes,
      parent = null,
      isMutable = true;

  Buffer._slice(this._bytes, this._owner, Buffer this.parent)
    : isMutable = false;

  Uint8List _bytes;
  // Retains foreign/native allocation owners for the lifetime of every view.
  final Object _owner;

  /// The buffer this one was sliced from, or null.
  final Buffer? parent;

  /// Whether [bytes] may be written (buffers from [allocateBuffer]).
  final bool isMutable;

  int get size => _bytes.length;

  /// The storage, not to be written unless [isMutable]; this does not copy,
  /// so a slice of a mutable buffer sees writes to its [parent].
  Uint8List get bytes => _bytes;

  /// The byte at [index]; negative indices count from the end.
  int operator [](int index) {
    final i = index < 0 ? index + size : index;
    RangeError.checkValidIndex(i, _bytes, 'index', size);
    return _bytes[i];
  }

  /// A read-only view starting at [offset]; explicit lengths must fit. The
  /// slice's [parent] is this buffer.
  Buffer slice([int offset = 0, int? length]) {
    if (offset < 0) throw RangeError.value(offset, 'offset');
    if (length != null && length < 0) {
      throw RangeError.value(length, 'length', 'Negative buffer slice length');
    }
    if (offset > size) {
      throw RangeError.value(offset, 'offset', 'Negative buffer slice length');
    }
    final available = size - offset;
    if (length != null && length > available) {
      throw RangeError.value(length, 'length', 'slice exceeds buffer length');
    }
    final count = length ?? available;
    return Buffer._slice(
      Uint8List.sublistView(_bytes, offset, offset + count),
      _owner,
      this,
    );
  }

  /// Whether both buffers hold the same bytes.
  bool equals(Buffer other) {
    if (size != other.size) return false;
    final a = _bytes;
    final b = other._bytes;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) => other is Buffer && equals(other);

  @override
  int get hashCode => Object.hashAll(_bytes);

  /// The bytes as upper-case hexadecimal, as PyArrow's `hex()` (which
  /// returns them as bytes).
  String hex() {
    const digits = '0123456789ABCDEF';
    final out = StringBuffer();
    for (final byte in _bytes) {
      out
        ..write(digits[byte >> 4])
        ..write(digits[byte & 15]);
    }
    return out.toString();
  }

  /// Returns a mutable, independent copy of this view.
  Uint8List toBytes() => Uint8List.fromList(_bytes);
}

/// A mutable buffer that can change size ([allocateBuffer] with
/// `resizable: true`).
final class ResizableBuffer extends Buffer {
  ResizableBuffer._(super.bytes) : super._mutable();

  /// Grows or shrinks to [newSize] bytes, keeping the common prefix; new
  /// bytes are zero. Views taken earlier keep the old storage.
  void resize(int newSize) {
    if (newSize < 0) throw ArrowInvalid('Negative buffer resize: $newSize');
    final next = Uint8List(newSize);
    next.setRange(0, math.min(newSize, size), _bytes);
    _bytes = next;
  }
}

/// A zero-filled mutable buffer of [size] bytes, as `pyarrow.allocate_buffer`.
Buffer allocateBuffer(int size, {bool resizable = false}) {
  if (size < 0) throw ArrowInvalid('Negative buffer resize: $size');
  final bytes = Uint8List(size);
  return resizable ? ResizableBuffer._(bytes) : Buffer._mutable(bytes);
}
