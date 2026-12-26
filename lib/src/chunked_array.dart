part of 'core.dart';

final class ChunkedArray {
  factory ChunkedArray(Iterable<Object?> chunks, {DataType? type}) {
    final result = <Array>[];
    for (final chunk in chunks) {
      final Array value;
      if (chunk is Array) {
        value = chunk;
      } else if (chunk is Iterable) {
        value = array(chunk, type: type);
      } else {
        throw ArgumentError.value(
          chunk,
          'chunks',
          'Expected Array or Iterable',
        );
      }
      type ??= value.type;
      if (value.type != type) {
        throw ArrowTypeError('All chunks must have the same type');
      }
      result.add(value);
    }
    if (type == null) {
      throw ArrowInvalid('An empty chunk collection requires a type');
    }
    return ChunkedArray._(List.unmodifiable(result), type);
  }
  ChunkedArray._(this.chunks, this.type) {
    var total = 0;
    _chunkEnds = List<int>.generate(chunks.length, (index) {
      total = _checkedLengthAdd(total, chunks[index].length);
      return total;
    }, growable: false);
    _length = total;
  }
  final List<Array> chunks;
  final DataType type;
  int get numChunks => chunks.length;

  /// PyArrow's `to_string(...)` pretty print; [toString] uses the defaults.
  String toArrowString({
    int indent = 0,
    int window = 5,
    int containerWindow = 2,
    bool skipNewLines = false,
    int elementSizeLimit = 100,
  }) => _formatChunkedArray(
    this,
    _PrettyOptions(
      indent: indent,
      window: window,
      containerWindow: containerWindow,
      skipNewLines: skipNewLines,
      elementSizeLimit: elementSizeLimit,
    ),
  );

  @override
  String toString() => toArrowString();
  late final List<int> _chunkEnds;
  late final int _length;
  int get length => _length;
  late final int _nullCount = chunks.fold(0, (n, c) => n + c.nullCount);
  int get nullCount => _nullCount;

  ChunkedArray isValid() => ChunkedArray([
    for (final chunk in chunks)
      if (chunk.length != 0) chunk.isValid(),
  ], type: const BooleanType());

  ChunkedArray isNull({bool nanIsNull = false}) {
    if (length == 0) return ChunkedArray(const [], type: const BooleanType());
    final data = Uint8List((length + 7) ~/ 8);
    var offset = 0;
    for (final chunk in chunks) {
      chunk._writeNullBits(data, offset, nanIsNull: nanIsNull);
      offset += chunk.length;
    }
    final mask = Array._(
      const BooleanType(),
      length,
      0,
      [null, data.asUnmodifiableView()],
      const [],
      null,
    );
    return ChunkedArray([mask], type: const BooleanType());
  }

  Array chunk(int index) {
    RangeError.checkValidIndex(index, chunks);
    return chunks[index];
  }

  Scalar operator [](int index) {
    final count = length;
    final position = index < 0 ? count + index : index;
    RangeError.checkValueInInterval(position, 0, count - 1, 'index');
    var low = 0;
    var high = _chunkEnds.length;
    while (low < high) {
      final middle = low + ((high - low) >> 1);
      if (_chunkEnds[middle] <= position) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    final start = low == 0 ? 0 : _chunkEnds[low - 1];
    return chunks[low][position - start];
  }

  ChunkedArray slice([int offset = 0, int? length]) {
    if (offset < 0) throw RangeError.value(offset, 'offset');
    if (length != null && length < 0) {
      throw ArgumentError.value(length, 'length');
    }
    var skip = offset;
    var remaining = length ?? this.length;
    final result = <Array>[];
    for (final chunk in chunks) {
      if (skip >= chunk.length &&
          (chunk.length != 0 || skip != 0 || result.isEmpty)) {
        skip -= chunk.length;
        continue;
      }
      final take = remaining < chunk.length - skip
          ? remaining
          : chunk.length - skip;
      result.add(chunk.slice(skip, take));
      remaining -= take;
      skip = 0;
      if (remaining == 0) break;
    }
    if (result.isEmpty && chunks.isNotEmpty) {
      result.add(chunks.last.slice(chunks.last.length, 0));
    }
    return ChunkedArray._(List.unmodifiable(result), type);
  }

  Iterable<Scalar> get scalars sync* {
    for (final chunk in chunks) {
      yield* chunk.scalars;
    }
  }

  List<Object?> toDartList() => [
    for (final chunk in chunks) ...chunk.toDartList(),
  ];

  /// The values of all chunks as one typed list; see [Array.toTypedList].
  /// Several chunks need a copy, so [zeroCopyOnly] is false by default, as in
  /// PyArrow.
  TypedDataList<num> toTypedList({bool zeroCopyOnly = false}) {
    if (zeroCopyOnly && numChunks != 1) {
      throw ArrowInvalid(
        'Needed to copy $numChunks chunks, but zeroCopyOnly was true',
      );
    }
    return combineChunks().toTypedList(zeroCopyOnly: zeroCopyOnly);
  }

  Array combineChunks() =>
      chunks.isEmpty ? array(const [], type: type) : concatArrays(chunks);

  /// Casts every chunk; like PyArrow, a converting cast drops empty chunks.
  ChunkedArray cast(DataType type, {bool safe = true}) {
    if (type.equals(this.type, checkMetadata: true)) return this;
    _checkCast(this.type, type);
    return ChunkedArray([
      for (final chunk in chunks)
        if (chunk.length > 0) chunk.cast(type, safe: safe),
    ], type: type);
  }

  bool equals(ChunkedArray other) {
    if (type != other.type || length != other.length) return false;
    var a = 0;
    var b = 0;
    var ai = 0;
    var bi = 0;
    while (a < chunks.length && b < other.chunks.length) {
      final left = chunks[a];
      final right = other.chunks[b];
      final size = left.length - ai < right.length - bi
          ? left.length - ai
          : right.length - bi;
      if (size > 0 && !left.slice(ai, size).equals(right.slice(bi, size))) {
        return false;
      }
      ai += size;
      bi += size;
      if (ai == left.length) {
        a++;
        ai = 0;
      }
      if (bi == right.length) {
        b++;
        bi = 0;
      }
    }
    return true;
  }

  /// Values at [indices] (integer Array, `Iterable<int?>` or ChunkedArray).
  /// Array/iterable indices yield one chunk; chunked indices keep their
  /// chunk layout.
  ChunkedArray take(Object indices) => _takeChunked(this, indices);

  /// Values where [mask] (boolean Array, ChunkedArray or `Iterable<bool?>`)
  /// is true, per chunk; chunks left empty are dropped.
  ChunkedArray filter(Object mask, {String nullSelectionBehavior = 'drop'}) =>
      _filterChunked(this, mask, nullSelectionBehavior: nullSelectionBehavior);

  /// Stable sort into a single chunk; see [Array.sort].
  ChunkedArray sort({
    String order = 'ascending',
    String nullPlacement = 'at_end',
  }) {
    final combined = _combine(this);
    return ChunkedArray._(
      List.unmodifiable([
        _takeArray(
          combined,
          _sortArrayOrder(combined, order, nullPlacement, null),
        ),
      ]),
      type,
    );
  }

  /// Distinct values in first-occurrence order.
  Array unique() => _uniqueArray(_combine(this));

  /// `struct<values, counts: int64>` in first-occurrence order.
  Array valueCounts() => _valueCounts(_combine(this));

  /// Per-chunk dictionary encoding over one shared dictionary.
  ChunkedArray dictionaryEncode({String nullEncoding = 'mask'}) =>
      _dictionaryEncodeChunked(this, nullEncoding);

  /// Chunks re-indexed against one unified dictionary.
  ChunkedArray unifyDictionaries() => _unifyDictionaries(this);

  /// Nulls replaced by [value] (Scalar, host value, Array or ChunkedArray),
  /// combined into one chunk.
  ChunkedArray fillNull(Object? value) => _fillNullChunked(this, value);

  /// Values without nulls, per chunk.
  ChunkedArray dropNull() => _dropNullChunked(this);

  /// First index of [value] within `[start, end)` as an int64 Scalar, or -1.
  Scalar index(Object? value, {int? start, int? end}) =>
      _indexOf(_combine(this), value, start, end);

  /// Boolean mask of NaN values, combined into one chunk.
  ChunkedArray isNan() => ChunkedArray._(
    List.unmodifiable([if (chunks.isNotEmpty) _isNanArray(_combine(this))]),
    boolType(),
  );

  /// Struct fields as chunked arrays (parent nulls applied); any other type
  /// yields `[this]`.
  List<ChunkedArray> flatten() {
    final t = _physicalType(type);
    if (t is! StructType) return [this];
    final fields = [for (final c in chunks) _flattenStruct(c)];
    return [
      for (var f = 0; f < t.fields.length; f++)
        ChunkedArray._(
          List.unmodifiable([for (final c in fields) c[f]]),
          t.fields[f].type,
        ),
    ];
  }

  /// Sum of each chunk's [Array.nbytes].
  int get nbytes => chunks.fold(0, (sum, c) => sum + _referencedBufferSize(c));

  /// Total size of every distinct buffer across chunks, ignoring offsets.
  int getTotalBufferSize() => _totalBufferSize(chunks);
}

ChunkedArray chunkedArray(Iterable<Object?> chunks, {DataType? type}) =>
    ChunkedArray(chunks, type: type);

const int _int64Max = 0x7fffffffffffffff;

int _checkedLengthAdd(int total, int length) {
  if (length > _int64Max - total) {
    throw ArrowInvalid('Logical length exceeds signed 64-bit capacity');
  }
  return total + length;
}
