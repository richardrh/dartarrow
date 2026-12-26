part of 'core.dart';

// The ORC writer. Each stripe is encoded column by column; every stream
// restarts its runs and compression chunks at each row group, so that the
// row index positions are the stream offsets at the group starts.

/// An ORC column to write: its id, ORC kind and the Arrow field it holds.
final class _OrcNode {
  _OrcNode(this.id, this.kind, this.field, this.storage, this.children);
  final int id;
  final int kind;
  final Field field;
  final DataType storage;
  final List<_OrcNode> children;
}

/// Statistics of one column over some rows, as ORC's `ColumnStatistics`.
final class _OrcStats {
  _OrcStats(this.node);
  final _OrcNode node;
  int count = 0;
  bool hasNull = false;
  int? intMin, intMax;
  int intSum = 0;
  bool sumValid = true;
  double? doubleMin, doubleMax;
  double doubleSum = 0;
  Uint8List? bytesMin, bytesMax;
  int lengthSum = 0;
  int trues = 0;
  BigInt? decimalMin, decimalMax;
  BigInt decimalSum = BigInt.zero;

  /// Whether the sum never left the 128-bit range while summing.
  bool decimalSumValid = true;
  int? childMin, childMax;
  int childSum = 0;

  void integer(int v) {
    if (intMin == null || v < intMin!) intMin = v;
    if (intMax == null || v > intMax!) intMax = v;
    final sum = intSum + v;
    if ((v >= 0) == (intSum >= 0) && (sum >= 0) != (v >= 0)) sumValid = false;
    intSum = sum;
  }

  void float(double v) {
    doubleSum += v;
    if (v.isNaN) return;
    if (doubleMin == null || v < doubleMin!) doubleMin = v;
    if (doubleMax == null || v > doubleMax!) doubleMax = v;
  }

  void bytes(Uint8List v) {
    lengthSum += v.length;
    if (node.kind == _orcBinary) return;
    if (bytesMin == null || _compareBytes(v, bytesMin!) < 0) bytesMin = v;
    if (bytesMax == null || _compareBytes(v, bytesMax!) > 0) bytesMax = v;
  }

  void decimal(BigInt v) {
    if (decimalMin == null || v < decimalMin!) decimalMin = v;
    if (decimalMax == null || v > decimalMax!) decimalMax = v;
    decimalSum += v;
    if (decimalSum.bitLength > 127) decimalSumValid = false;
  }

  void children(int n) {
    if (childMin == null || n < childMin!) childMin = n;
    if (childMax == null || n > childMax!) childMax = n;
    childSum += n;
  }

  void merge(_OrcStats o) {
    count += o.count;
    hasNull |= o.hasNull;
    T? low<T extends Comparable<Object>>(T? a, T? b) =>
        a == null || b != null && b.compareTo(a) < 0 ? b : a;
    T? high<T extends Comparable<Object>>(T? a, T? b) =>
        a == null || b != null && b.compareTo(a) > 0 ? b : a;
    intMin = low(intMin, o.intMin);
    intMax = high(intMax, o.intMax);
    final sum = intSum + o.intSum;
    if ((o.intSum >= 0) == (intSum >= 0) && (sum >= 0) != (o.intSum >= 0)) {
      sumValid = false;
    }
    intSum = sum;
    sumValid &= o.sumValid;
    doubleMin = low(doubleMin, o.doubleMin);
    doubleMax = high(doubleMax, o.doubleMax);
    doubleSum += o.doubleSum;
    if (o.bytesMin != null &&
        (bytesMin == null || _compareBytes(o.bytesMin!, bytesMin!) < 0)) {
      bytesMin = o.bytesMin;
    }
    if (o.bytesMax != null &&
        (bytesMax == null || _compareBytes(o.bytesMax!, bytesMax!) > 0)) {
      bytesMax = o.bytesMax;
    }
    lengthSum += o.lengthSum;
    trues += o.trues;
    decimalMin = low(decimalMin, o.decimalMin);
    decimalMax = high(decimalMax, o.decimalMax);
    decimalSum += o.decimalSum;
    decimalSumValid &= o.decimalSumValid && decimalSum.bitLength <= 127;
    childMin = low(childMin, o.childMin);
    childMax = high(childMax, o.childMax);
    childSum += o.childSum;
  }

  _OrcProto proto() {
    final p = _OrcProto()..uint(1, count);
    final any = count > 0;
    switch (node.kind) {
      case _orcByte || _orcShort || _orcInt || _orcLong:
        p.message(
          2,
          _OrcProto()
            ..sint(1, any ? intMin : null)
            ..sint(2, any ? intMax : null)
            ..sint(3, sumValid ? intSum : null),
        );
      case _orcFloat || _orcDouble:
        p.message(
          3,
          _OrcProto()
            ..float64(1, any ? doubleMin : null)
            ..float64(2, any ? doubleMax : null)
            ..float64(3, doubleSum),
        );
      case _orcString:
        p.message(
          4,
          _OrcProto()
            ..bytes(1, any ? bytesMin : null)
            ..bytes(2, any ? bytesMax : null)
            ..sint(3, lengthSum),
        );
      case _orcBoolean:
        p.message(5, _OrcProto()..packed(1, [trues]));
      case _orcDecimal:
        final scale = (node.storage as DecimalType).scale;
        p.message(
          6,
          _OrcProto()
            ..text(1, any ? _orcDecimalText(decimalMin!, scale) : null)
            ..text(2, any ? _orcDecimalText(decimalMax!, scale) : null)
            ..text(
              3,
              decimalSumValid ? _orcDecimalText(decimalSum, scale) : null,
            ),
        );
      case _orcDate:
        p.message(
          7,
          _OrcProto()
            ..sint(1, any ? intMin : null)
            ..sint(2, any ? intMax : null),
        );
      case _orcBinary:
        p.message(8, _OrcProto()..sint(1, lengthSum));
      case _orcTimestamp || _orcInstant:
        if (any) {
          // Truncated milliseconds, and the signed nanoseconds within them
          // plus one unless they are the default 0 (minimum) or 999999
          // (maximum), as ORC C++ writes.
          final low = intMin!.remainder(1000000);
          final high = intMax!.remainder(1000000);
          p.message(
            9,
            _OrcProto()
              ..sint(3, intMin! ~/ 1000000)
              ..sint(4, intMax! ~/ 1000000)
              ..uint(5, low == 0 ? null : low + 1)
              ..uint(6, high == 999999 ? null : high + 1),
          );
        }
    }
    p.uint(10, hasNull ? 1 : 0);
    if (node.kind == _orcList || node.kind == _orcMap) {
      p.message(
        12,
        _OrcProto()
          ..uint(1, childMin)
          ..uint(2, childMax)
          ..uint(3, childSum),
      );
    }
    return p;
  }
}

/// [value] at [scale] as ORC C++ prints it: without trailing zeros.
String _orcDecimalText(BigInt value, int scale) {
  final digits = value.abs().toString().padLeft(scale + 1, '0');
  final sign = value.isNegative ? '-' : '';
  final point = digits.length - scale;
  final fraction = digits.substring(point).replaceFirst(RegExp(r'0+$'), '');
  final whole = '$sign${digits.substring(0, point)}';
  return fraction.isEmpty ? whole : '$whole.$fraction';
}

/// One output stream of a stripe.
final class _OrcStreamOut {
  _OrcStreamOut(this.kind, this.column);
  final int kind;
  final int column;
  final out = BytesBuilder(copy: false);
}

/// The streams, positions and statistics of a stripe being encoded.
final class _OrcStripeOut {
  _OrcStripeOut(this.writer, this.groups, int columns)
    : positions = [
        for (var c = 0; c < columns; c++)
          [for (var g = 0; g < groups; g++) <int>[]],
      ],
      stats = List.filled(columns, const <_OrcStats>[]),
      encodings = List.filled(columns, null);

  final ORCWriter writer;
  final int groups;
  final streams = <_OrcStreamOut>[];
  final List<List<List<int>>> positions;
  List<List<_OrcStats>> stats;
  final List<_OrcProto?> encodings;

  /// Bloom filter hashes of each row group, by column.
  final hashes = <int, List<List<int>>>{};

  _OrcStreamOut stream(int column, int kind) {
    final s = _OrcStreamOut(kind, column);
    streams.add(s);
    return s;
  }

  /// Appends [raw] to [s] as one row group's segment, recording its
  /// position followed by [extra] (the run and bit offsets).
  void segment(
    _OrcStreamOut s,
    int group,
    Uint8List raw, [
    List<int> extra = const [0],
  ]) {
    positions[s.column][group]
      ..add(s.out.length)
      ..addAll([if (writer._compression != 0) 0, ...extra]);
    writer._compress(raw, s.out);
  }

  /// Writes the LSB-first [bits] to the boolean stream [s], the bits of
  /// group g starting at `starts[g]`. A group starting inside a byte starts
  /// at the bit offset of that byte, which the previous group leaves out.
  void bits(_OrcStreamOut s, Uint8List bits, List<int> starts) {
    for (var g = 0; g < groups; g++) {
      final from = starts[g] >> 3;
      final to = g == groups - 1
          ? (starts[g + 1] + 7) >> 3
          : starts[g + 1] >> 3;
      final b = BytesBuilder(copy: false);
      _orcPutBits(b, Uint8List.sublistView(bits, from), 0, (to - from) * 8);
      segment(s, g, b.toBytes(), [0, starts[g] & 7]);
    }
  }
}

/// Writes ORC files, as PyArrow's `orc.ORCWriter`.
///
/// [where] is a path, a `File`, or a `BytesBuilder` that receives the file.
/// Tables and batches given to [write] must share one schema; [close]
/// finishes the file.
final class ORCWriter {
  /// A writer with PyArrow's options:
  ///
  /// - [fileVersion] `'0.12'` (integer RLE v2) or `'0.11'`.
  /// - [stripeSize]: the bytes of Arrow data buffered per stripe.
  /// - [compression] `'uncompressed'`, `'zlib'`, `'snappy'`, `'lz4'` or
  ///   `'zstd'` (any case), in chunks of [compressionBlockSize] bytes;
  ///   [compressionStrategy] `'speed'` or `'compression'`.
  /// - [rowIndexStride]: rows per row index entry.
  /// - [dictionaryKeySizeThreshold] between 0 and 1: strings are dictionary
  ///   encoded when the distinct values are at most this fraction of the
  ///   values of a stripe.
  /// - [bloomFilterColumns]: ORC column ids with Bloom filters of false
  ///   positive rate [bloomFilterFpp].
  ///
  /// [batchSize] and [paddingTolerance] are checked but have no effect.
  ORCWriter(
    Object where, {
    String fileVersion = '0.12',
    int batchSize = 1024,
    int stripeSize = 67108864,
    String compression = 'uncompressed',
    int compressionBlockSize = 65536,
    String compressionStrategy = 'speed',
    int rowIndexStride = 10000,
    double paddingTolerance = 0.0,
    double dictionaryKeySizeThreshold = 0.0,
    Iterable<Object>? bloomFilterColumns,
    double bloomFilterFpp = 0.05,
  }) : _version = switch (fileVersion) {
         '0.11' => 1,
         '0.12' => 2,
         _ => throw ArgumentError('Unsupported ORC file version: $fileVersion'),
       },
       _stripeSize = stripeSize,
       _blockSize = compressionBlockSize,
       _stride = rowIndexStride,
       _threshold = dictionaryKeySizeThreshold,
       _fpp = bloomFilterFpp,
       _compression = switch (compression.toUpperCase()) {
         'UNCOMPRESSED' => 0,
         'ZLIB' => 1,
         'SNAPPY' => 2,
         'LZ4' => 4,
         'ZSTD' => 5,
         _ => throw ArgumentError(
           'Unknown CompressionKind: ${compression.toUpperCase()}',
         ),
       } {
    final strategy = compressionStrategy.toUpperCase();
    if (strategy != 'SPEED' && strategy != 'COMPRESSION') {
      throw ArgumentError('Unknown CompressionStrategy: $strategy');
    }
    _level = switch (_compression) {
      1 => strategy == 'SPEED' ? 1 : 6,
      5 => strategy == 'SPEED' ? 1 : 3,
      _ => null,
    };
    if (batchSize <= 0) {
      throw ArgumentError('Invalid ORC writer batch size: $batchSize');
    }
    if (stripeSize <= 0) {
      throw ArgumentError('Invalid ORC stripe size: $stripeSize');
    }
    if (compressionBlockSize <= 0) {
      throw ArgumentError(
        'Invalid ORC compression block size: $compressionBlockSize',
      );
    }
    if (rowIndexStride <= 0) {
      throw ArgumentError('Invalid ORC row index stride: $rowIndexStride');
    }
    if (dictionaryKeySizeThreshold < 0 || dictionaryKeySizeThreshold > 1) {
      throw ArgumentError(
        'Invalid ORC dictionary key size threshold: '
        '${_pyFloat(dictionaryKeySizeThreshold)}',
      );
    }
    final columns = bloomFilterColumns?.toList() ?? const [];
    if (columns.any((c) => c is! int || c < 0)) {
      throw ArgumentError('Invalid ORC BloomFilter columns: $columns');
    }
    _bloom = {for (final c in columns) c as int};
    if (bloomFilterFpp < 0 || bloomFilterFpp > 1) {
      throw ArgumentError(
        'Invalid ORC BloomFilter false positive rate: '
        '${_pyFloat(bloomFilterFpp)}',
      );
    }
    _sink = switch (where) {
      final String path => File(path).openSync(mode: FileMode.write),
      final File file => file.openSync(mode: FileMode.write),
      final BytesBuilder builder => builder,
      _ => throw ArrowTypeError(
        'Expected a path, File or BytesBuilder, not ${where.runtimeType}',
      ),
    };
  }

  final int _version;
  final int _stripeSize;
  final int _blockSize;
  final int _stride;
  final double _threshold;
  final double _fpp;
  final int _compression;
  late final int? _level;
  late final Set<int> _bloom;
  late final Object _sink;
  int _length = 0;
  bool _open = true;

  Schema? _schema;
  late final List<_OrcNode> _nodes;
  final _pending = <RecordBatch>[];
  int _pendingBytes = 0;
  int _rows = 0;
  final _stripes = <_OrcProto>[];
  final _stripeStats = <_OrcProto>[];
  List<_OrcStats>? _fileStats;

  /// Whether the writer is still open.
  bool get isOpen => _open;

  void _put(Uint8List bytes) {
    final sink = _sink;
    if (sink is RandomAccessFile) {
      sink.writeFromSync(bytes);
    } else {
      (sink as BytesBuilder).add(bytes);
    }
    _length += bytes.length;
  }

  void _compress(Uint8List raw, BytesBuilder out) {
    if (raw.isEmpty) return;
    if (_compression == 0) {
      out.add(raw);
      return;
    }
    final codec = _orcCodec(_compression, level: _level);
    final block = math.min(_blockSize, (1 << 23) - 1);
    for (var start = 0; start < raw.length; start += block) {
      final chunk = Uint8List.sublistView(
        raw,
        start,
        math.min(start + block, raw.length),
      );
      final packed = codec.compress(chunk);
      final original = packed.length >= chunk.length;
      final body = original ? chunk : packed;
      final header = body.length << 1 | (original ? 1 : 0);
      out
        ..addByte(header & 0xff)
        ..addByte(header >> 8 & 0xff)
        ..addByte(header >> 16)
        ..add(body);
    }
  }

  Uint8List _compressed(Uint8List raw) {
    final out = BytesBuilder(copy: false);
    _compress(raw, out);
    return out.toBytes();
  }

  /// Writes the rows of [table], a [Table] or [RecordBatch].
  void write(Object table) {
    if (!_open) throw StateError('The ORC writer is closed');
    final List<RecordBatch> batches;
    final Schema schema;
    switch (table) {
      case Table t:
        schema = t.schema;
        batches = t.toBatches();
      case RecordBatch b:
        schema = b.schema;
        batches = [b];
      default:
        throw ArrowTypeError(
          'Expected a Table or RecordBatch, not ${table.runtimeType}',
        );
    }
    if (_schema == null) {
      var id = 0;
      _OrcNode node(Field field) {
        final at = id++;
        final storage = field.type;
        final kind = _orcKindOf(storage);
        final children = switch (storage) {
          ListType(:final valueField) ||
          FixedSizeListType(:final valueField) => [node(valueField)],
          MapType(:final keyField, :final valueField) => [
            node(keyField),
            node(valueField),
          ],
          StructType(:final fields) ||
          UnionType(:final fields) => [for (final f in fields) node(f)],
          _ => const <_OrcNode>[],
        };
        return _OrcNode(at, kind, field, storage, children);
      }

      final root = node(Field('', StructType(schema.fields)));
      final nodes = <_OrcNode>[];
      void flatten(_OrcNode n) {
        nodes.add(n);
        n.children.forEach(flatten);
      }

      flatten(root);
      _nodes = nodes;
      _schema = schema;
      _put(Uint8List.fromList(const [79, 82, 67]));
    } else if (!schema.equals(_schema!)) {
      throw ArrowTypeError(
        'The schema of the RecordBatch does not match the initial schema. '
        'All exported RecordBatches/Tables must have the same schema.\n'
        'Initial:\n$_schema\nCurrent:\n$schema',
      );
    }
    for (final batch in batches) {
      if (batch.numRows == 0) continue;
      _pending.add(batch);
      _pendingBytes += batch.nbytes;
      if (_pendingBytes >= _stripeSize) _flush();
    }
  }

  /// Finishes the file and closes a file opened by path. A writer that was
  /// given nothing writes nothing, as in PyArrow.
  void close() {
    if (!_open) return;
    _open = false;
    if (_schema == null) {
      if (_sink case final RandomAccessFile file) file.closeSync();
      return;
    }
    _flush();
    final metadata = _OrcProto();
    for (final s in _stripeStats) {
      metadata.message(1, s);
    }
    final metadataBytes = _compressed(metadata.toBytes());
    _put(metadataBytes);
    final footer = _OrcProto()
      ..uint(1, 3)
      ..uint(2, _length - 3);
    for (final s in _stripes) {
      footer.message(3, s);
    }
    for (final n in _nodes) {
      footer.message(4, _orcTypeProto(n));
    }
    footer.uint(6, _rows);
    final stats = _fileStats ?? [for (final n in _nodes) _OrcStats(n)];
    for (final s in stats) {
      footer.message(7, s.proto());
    }
    footer
      ..uint(8, _stride)
      ..uint(9, 1);
    final footerBytes = _compressed(footer.toBytes());
    _put(footerBytes);
    final postscript = _OrcProto()
      ..uint(1, footerBytes.length)
      ..uint(2, _compression)
      ..uint(3, _blockSize)
      ..packed(4, [0, _version == 1 ? 11 : 12])
      ..uint(5, metadataBytes.length)
      ..uint(6, 6)
      ..text(8000, 'ORC');
    final ps = postscript.toBytes();
    _put(ps);
    _put(Uint8List.fromList([ps.length]));
    final sink = _sink;
    if (sink is RandomAccessFile) sink.closeSync();
  }

  void _flush() {
    if (_pending.isEmpty) return;
    final rows = _pending.fold(0, (sum, b) => sum + b.numRows);
    final columns = [
      for (var c = 0; c < _schema!.length; c++)
        _pending.length == 1
            ? _pending.single.columns[c]
            : _concatArrays([for (final b in _pending) b.columns[c]]),
    ];
    _pending.clear();
    _pendingBytes = 0;
    final groups = (rows + _stride - 1) ~/ _stride;
    final bounds = [for (var g = 0; g < groups; g++) g * _stride, rows];
    final out = _OrcStripeOut(this, groups, _nodes.length);
    final root = _nodes[0];
    out.stats[0] = [
      for (var g = 0; g < groups; g++)
        _OrcStats(root)..count = bounds[g + 1] - bounds[g],
    ];
    out.encodings[0] = _OrcProto()..uint(1, 0);
    for (final (i, child) in root.children.indexed) {
      _orcEncode(out, child, columns[i], bounds);
    }
    final index = BytesBuilder(copy: false);
    final data = BytesBuilder(copy: false);
    final footer = _OrcProto();
    for (final n in _nodes) {
      final entries = _OrcProto();
      for (var g = 0; g < groups; g++) {
        entries.message(
          1,
          _OrcProto()
            ..packed(1, out.positions[n.id][g])
            ..message(2, out.stats[n.id][g].proto()),
        );
      }
      final bytes = _compressed(entries.toBytes());
      index.add(bytes);
      footer.message(
        1,
        _OrcProto()
          ..uint(1, 6)
          ..uint(2, n.id)
          ..uint(3, bytes.length),
      );
      if (_bloom.contains(n.id) && _orcBloomable(n.kind)) {
        final bloom = _compressed(
          _orcBloomFilters(n, out, groups, _stride, _fpp),
        );
        index.add(bloom);
        footer.message(
          1,
          _OrcProto()
            ..uint(1, 8)
            ..uint(2, n.id)
            ..uint(3, bloom.length),
        );
      }
    }
    for (final s in out.streams) {
      data.add(s.out.toBytes());
      footer.message(
        1,
        _OrcProto()
          ..uint(1, s.kind)
          ..uint(2, s.column)
          ..uint(3, s.out.length),
      );
    }
    for (final n in _nodes) {
      final encoding =
          out.encodings[n.id] ?? (_OrcProto()..uint(1, _version == 1 ? 0 : 2));
      if (_bloom.contains(n.id) && _orcBloomable(n.kind)) encoding.uint(3, 1);
      footer.message(2, encoding);
    }
    footer.text(3, 'GMT');
    final footerBytes = _compressed(footer.toBytes());
    final offset = _length;
    final indexBytes = index.toBytes();
    final dataBytes = data.toBytes();
    _put(indexBytes);
    _put(dataBytes);
    _put(footerBytes);
    _stripes.add(
      _OrcProto()
        ..uint(1, offset)
        ..uint(2, indexBytes.length)
        ..uint(3, dataBytes.length)
        ..uint(4, footerBytes.length)
        ..uint(5, rows),
    );
    final stripeStats = [
      for (final n in _nodes)
        out.stats[n.id].fold(_OrcStats(n), (all, s) => all..merge(s)),
    ];
    final proto = _OrcProto();
    for (final s in stripeStats) {
      proto.message(1, s.proto());
    }
    _stripeStats.add(proto);
    final file = _fileStats ??= [for (final n in _nodes) _OrcStats(n)];
    for (var i = 0; i < file.length; i++) {
      file[i].merge(stripeStats[i]);
    }
    _rows += rows;
  }
}

/// Writes [table] to [where] as an ORC file, as `pyarrow.orc.write_table`;
/// the options are those of [ORCWriter].
void writeOrcTable(
  Object table,
  Object where, {
  String fileVersion = '0.12',
  int batchSize = 1024,
  int stripeSize = 67108864,
  String compression = 'uncompressed',
  int compressionBlockSize = 65536,
  String compressionStrategy = 'speed',
  int rowIndexStride = 10000,
  double paddingTolerance = 0.0,
  double dictionaryKeySizeThreshold = 0.0,
  Iterable<Object>? bloomFilterColumns,
  double bloomFilterFpp = 0.05,
}) {
  final writer = ORCWriter(
    where,
    fileVersion: fileVersion,
    batchSize: batchSize,
    stripeSize: stripeSize,
    compression: compression,
    compressionBlockSize: compressionBlockSize,
    compressionStrategy: compressionStrategy,
    rowIndexStride: rowIndexStride,
    paddingTolerance: paddingTolerance,
    dictionaryKeySizeThreshold: dictionaryKeySizeThreshold,
    bloomFilterColumns: bloomFilterColumns,
    bloomFilterFpp: bloomFilterFpp,
  );
  writer.write(table);
  writer.close();
}

String _pyFloat(double v) =>
    v == v.truncateToDouble() && v.isFinite ? v.toStringAsFixed(1) : '$v';

int _orcKindOf(DataType type) => switch (type) {
  BooleanType() => _orcBoolean,
  IntegerType(signed: true, bitWidth: 8) => _orcByte,
  IntegerType(signed: true, bitWidth: 16) => _orcShort,
  IntegerType(signed: true, bitWidth: 32) => _orcInt,
  IntegerType(signed: true, bitWidth: 64) => _orcLong,
  FloatingType(bitWidth: 32) => _orcFloat,
  FloatingType(bitWidth: 64) => _orcDouble,
  Utf8Type(:final offsetWidth) when offsetWidth != OffsetWidth.view =>
    _orcString,
  BinaryType(:final offsetWidth) when offsetWidth != OffsetWidth.view =>
    _orcBinary,
  FixedSizeBinaryType() => _orcBinary,
  DateType(unit: DateUnit.day) => _orcDate,
  DateType() => _orcTimestamp,
  TimestampType(:final timeZone) =>
    timeZone == null ? _orcTimestamp : _orcInstant,
  DecimalType(bitWidth: 128) => _orcDecimal,
  ListType(:final view) when !view => _orcList,
  FixedSizeListType() => _orcList,
  MapType() => _orcMap,
  StructType() => _orcStruct,
  UnionType() => _orcUnion,
  _ => throw ArrowNotImplementedError(
    'Unknown or unsupported Arrow type: $type',
  ),
};

_OrcProto _orcTypeProto(_OrcNode n) {
  final p = _OrcProto()
    ..uint(1, n.kind)
    ..packed(2, [for (final c in n.children) c.id]);
  if (n.kind == _orcStruct) {
    for (final c in n.children) {
      p.text(3, c.field.name);
    }
  }
  if (n.storage case DecimalType(:final precision, :final scale)) {
    p
      ..uint(5, precision)
      ..uint(6, scale);
  }
  final metadata = n.field.metadata;
  if (metadata != null) {
    for (final MapEntry(:key, :value) in metadata.entries) {
      p.message(
        7,
        _OrcProto()
          ..bytes(1, key)
          ..bytes(2, value),
      );
    }
  }
  return p;
}

bool _orcBloomable(int kind) =>
    kind != _orcStruct &&
    kind != _orcList &&
    kind != _orcMap &&
    kind != _orcUnion;

/// Thomas Wang's 64-bit integer hash, as ORC's `BloomFilter.getLongHash`.
int _orcLongHash(int key) {
  key = ~key + (key << 21);
  key ^= key >> 24;
  key = key + (key << 3) + (key << 8);
  key ^= key >> 14;
  key = key + (key << 2) + (key << 4);
  key ^= key >> 28;
  return key + (key << 31);
}

int _orcRotate(int v, int bits) => v << bits | v >>> (64 - bits);

int _orcMix(int h) {
  h ^= h >>> 33;
  h *= 0xff51afd7ed558ccd;
  h ^= h >>> 33;
  h *= 0xc4ceb9fe1a85ec53;
  return h ^ h >>> 33;
}

/// Murmur3 64-bit hash of [data] with ORC's seed.
int _orcMurmur(Uint8List data) {
  const c1 = 0x87c37b91114253d5;
  const c2 = 0x4cf5ad432745937f;
  var hash = 104729;
  final blocks = data.length >> 3;
  final view = ByteData.sublistView(data);
  for (var i = 0; i < blocks; i++) {
    var k = view.getInt64(i * 8, Endian.little);
    k = _orcRotate(k * c1, 31) * c2;
    hash ^= k;
    hash = _orcRotate(hash, 27) * 5 + 0x52dce729;
  }
  var k = 0;
  final tail = blocks << 3;
  for (var i = data.length - tail - 1; i >= 0; i--) {
    k ^= data[tail + i] << (i * 8);
  }
  if (data.length > tail) {
    hash ^= _orcRotate(k * c1, 31) * c2;
  }
  return _orcMix(hash ^ data.length);
}

/// The BLOOM_FILTER_UTF8 stream of column [n].
Uint8List _orcBloomFilters(
  _OrcNode n,
  _OrcStripeOut out,
  int groups,
  int stride,
  double fpp,
) {
  final ln2 = math.ln2;
  final bits = (-stride * math.log(fpp) / (ln2 * ln2)).toInt();
  final words = (bits + 63) >> 6;
  final size = words * 64;
  final functions = math.max(1, (size / stride * ln2).round());
  final index = _OrcProto();
  for (final hashes in out.hashes[n.id]!) {
    final set = Uint8List(words * 8);
    for (final hash in hashes) {
      final hash1 = hash.toSigned(32);
      final hash2 = (hash >>> 32).toSigned(32);
      for (var i = 1; i <= functions; i++) {
        var combined = (hash1 + i * hash2).toSigned(32);
        if (combined < 0) combined = ~combined;
        final position = combined % size;
        set[position >> 3] |= 1 << (position & 7);
      }
    }
    index.message(
      1,
      _OrcProto()
        ..uint(1, functions)
        ..bytes(3, set),
    );
  }
  return index.toBytes();
}

/// The entry counts of [bounds] after keeping the rows where [keep] holds.
List<int> _orcKeptBounds(List<int> bounds, bool Function(int) keep) {
  final out = [0];
  var kept = 0;
  for (var g = 0; g + 1 < bounds.length; g++) {
    for (var i = bounds[g]; i < bounds[g + 1]; i++) {
      if (keep(i)) kept++;
    }
    out.add(kept);
  }
  return out;
}

/// Encodes [array], the entries of column [n], split into row groups at
/// [bounds].
///
/// [nullGroups] marks the row groups where a parent struct has nulls, which
/// ORC C++ also counts as nulls of the children.
void _orcEncode(
  _OrcStripeOut out,
  _OrcNode n,
  Array array,
  List<int> bounds, [
  List<bool>? nullGroups,
]) {
  final groups = out.groups;
  final stats = [
    for (var g = 0; g < groups; g++)
      _OrcStats(n)..hasNull = nullGroups?[g] ?? false,
  ];
  out.stats[n.id] = stats;
  final storage = n.storage;
  final offset = array.offset;
  final buffers = array._physicalBuffers;
  final isUnion = storage is UnionType;
  final bits = isUnion
      ? null
      : buffers.isEmpty
      ? null
      : buffers[0];
  final nulls = !isUnion && array.nullCount > 0;
  bool valid(int i) => bits == null || _bitAt(bits, offset + i);
  final hashes = out.writer._bloom.contains(n.id) && _orcBloomable(n.kind)
      ? (out.hashes[n.id] = [for (var g = 0; g < groups; g++) <int>[]])
      : null;
  final v2 = out.writer._version == 2;
  final direct = _OrcProto()
    ..uint(1, v2 && n.kind != _orcStruct && n.kind != _orcUnion ? 2 : 0);
  out.encodings[n.id] = direct;

  if (nulls) {
    final packed = Uint8List((array.length + 7) >> 3);
    for (var g = 0; g < groups; g++) {
      for (var i = bounds[g]; i < bounds[g + 1]; i++) {
        if (valid(i)) {
          packed[i >> 3] |= 1 << (i & 7);
        } else {
          stats[g].hasNull = true;
        }
      }
    }
    out.bits(out.stream(n.id, _orcPresent), packed, bounds);
  }
  for (var g = 0; g < groups; g++) {
    for (var i = bounds[g]; i < bounds[g + 1]; i++) {
      if (valid(i)) stats[g].count++;
    }
  }

  Uint8List ints(Int64List values, bool signed) {
    final b = BytesBuilder(copy: false);
    v2 ? _orcPutIntsV2(b, values, signed) : _orcPutIntsV1(b, values, signed);
    return b.toBytes();
  }

  /// The valid entries of group [g].
  List<int> entries(int g) => [
    for (var i = bounds[g]; i < bounds[g + 1]; i++)
      if (valid(i)) i,
  ];

  switch (n.kind) {
    case _orcBoolean:
      final values = buffers[1]!;
      final packed = Uint8List((array.length + 7) >> 3);
      final starts = [0];
      var k = 0;
      for (var g = 0; g < groups; g++) {
        for (final i in entries(g)) {
          final set = _bitAt(values, offset + i);
          if (set) {
            packed[k >> 3] |= 1 << (k & 7);
            stats[g].trues++;
          }
          k++;
          hashes?[g].add(_orcLongHash(set ? 1 : 0));
        }
        starts.add(k);
      }
      out.bits(out.stream(n.id, _orcData), packed, starts);
    case _orcByte:
      final data = out.stream(n.id, _orcData);
      final values = buffers[1]!;
      for (var g = 0; g < groups; g++) {
        final rows = entries(g);
        final bytes = Uint8List(rows.length);
        for (final (k, i) in rows.indexed) {
          bytes[k] = values[offset + i];
          stats[g].integer(bytes[k].toSigned(8));
          hashes?[g].add(_orcLongHash(bytes[k].toSigned(8)));
        }
        final b = BytesBuilder(copy: false);
        _orcPutByteRle(b, bytes);
        out.segment(data, g, b.toBytes());
      }
    case _orcShort || _orcInt || _orcLong || _orcDate:
      final data = out.stream(n.id, _orcData);
      final view = ByteData.sublistView(buffers[1]!);
      final width = _byteWidth(storage);
      for (var g = 0; g < groups; g++) {
        final rows = entries(g);
        final values = Int64List(rows.length);
        for (final (k, i) in rows.indexed) {
          stats[g].integer(values[k] = _intAt(view, offset + i, width, true));
          hashes?[g].add(_orcLongHash(values[k]));
        }
        out.segment(data, g, ints(values, true));
      }
    case _orcFloat || _orcDouble:
      final data = out.stream(n.id, _orcData);
      final width = n.kind == _orcFloat ? 4 : 8;
      final view = ByteData.sublistView(buffers[1]!);
      final source = buffers[1]!;
      for (var g = 0; g < groups; g++) {
        final rows = entries(g);
        final bytes = Uint8List(rows.length * width);
        for (final (k, i) in rows.indexed) {
          final at = (offset + i) * width;
          bytes.setRange(k * width, k * width + width, source, at);
          final v = width == 4
              ? view.getFloat32(at, Endian.little)
              : view.getFloat64(at, Endian.little);
          stats[g].float(v);
          if (hashes != null) {
            final double = ByteData(8)..setFloat64(0, v);
            hashes[g].add(_orcLongHash(double.getInt64(0)));
          }
        }
        out.segment(data, g, bytes, const []);
      }
    case _orcString || _orcBinary:
      Uint8List at(int i) => switch (storage) {
        FixedSizeBinaryType(:final byteWidth) => Uint8List.sublistView(
          buffers[1]!,
          (offset + i) * byteWidth,
          (offset + i + 1) * byteWidth,
        ),
        _ => Uint8List.sublistView(
          buffers[2] ?? Uint8List(0),
          array._offsetAt(offset + i),
          array._offsetAt(offset + i + 1),
        ),
      };
      final all = [for (var g = 0; g < groups; g++) entries(g)];
      final total = all.fold(0, (sum, rows) => sum + rows.length);
      final threshold = out.writer._threshold;
      Map<String, int>? keys;
      List<Uint8List>? sorted;
      if (n.kind == _orcString && threshold > 0) {
        final distinct = <String, Uint8List>{};
        for (final rows in all) {
          for (final i in rows) {
            final v = at(i);
            distinct[latin1.decode(v)] ??= v;
          }
        }
        if (distinct.length <= threshold * total) {
          sorted = distinct.values.toList()..sort(_compareBytes);
          keys = {for (final (k, v) in sorted.indexed) latin1.decode(v): k};
        }
      }
      if (keys != null) {
        out.encodings[n.id] = _OrcProto()
          ..uint(1, v2 ? 3 : 1)
          ..uint(2, keys.length);
        final data = out.stream(n.id, _orcData);
        for (var g = 0; g < groups; g++) {
          final values = Int64List(all[g].length);
          for (final (k, i) in all[g].indexed) {
            final v = at(i);
            stats[g].bytes(v);
            hashes?[g].add(_orcMurmur(v));
            values[k] = keys[latin1.decode(v)]!;
          }
          out.segment(data, g, ints(values, false));
        }
        final dictionary = BytesBuilder(copy: false);
        final lengths = Int64List(sorted!.length);
        for (final (k, v) in sorted.indexed) {
          dictionary.add(v);
          lengths[k] = v.length;
        }
        out.writer._compress(
          dictionary.toBytes(),
          out.stream(n.id, _orcDictionaryData).out,
        );
        out.writer._compress(
          ints(lengths, false),
          out.stream(n.id, _orcLength).out,
        );
      } else {
        final data = out.stream(n.id, _orcData);
        final length = out.stream(n.id, _orcLength);
        for (var g = 0; g < groups; g++) {
          final bytes = BytesBuilder(copy: false);
          final lengths = Int64List(all[g].length);
          for (final (k, i) in all[g].indexed) {
            final v = at(i);
            stats[g].bytes(v);
            hashes?[g].add(_orcMurmur(v));
            bytes.add(v);
            lengths[k] = v.length;
          }
          out.segment(data, g, bytes.toBytes(), const []);
          out.segment(length, g, ints(lengths, false));
        }
      }
    case _orcTimestamp || _orcInstant:
      final data = out.stream(n.id, _orcData);
      final secondary = out.stream(n.id, _orcSecondary);
      final view = ByteData.sublistView(buffers[1]!);
      final perSecond = switch (storage) {
        TimestampType(:final unit) => math.pow(10, _unitScale(unit)).toInt(),
        _ => 1000,
      };
      for (var g = 0; g < groups; g++) {
        final rows = entries(g);
        final seconds = Int64List(rows.length);
        final nanos = Int64List(rows.length);
        for (final (k, i) in rows.indexed) {
          final v = view.getInt64((offset + i) * 8, Endian.little);
          // Truncated seconds and signed nanoseconds, as ORC C++ writes.
          final second = v ~/ perSecond;
          var nano = v.remainder(perSecond) * (1000000000 ~/ perSecond);
          seconds[k] = second - _orcEpoch;
          stats[g].integer(second * 1000000000 + nano);
          hashes?[g].add(_orcLongHash(second * 1000 + nano ~/ 1000000));
          if (nano != 0 && nano.remainder(100) == 0) {
            nano ~/= 100;
            var zeros = 1;
            while (nano.remainder(10) == 0 && zeros < 7) {
              nano ~/= 10;
              zeros++;
            }
            nano = nano << 3 | zeros;
          } else {
            nano <<= 3;
          }
          nanos[k] = nano;
        }
        out.segment(data, g, ints(seconds, true));
        out.segment(secondary, g, ints(nanos, false));
      }
    case _orcDecimal:
      final data = out.stream(n.id, _orcData);
      final secondary = out.stream(n.id, _orcSecondary);
      final view = ByteData.sublistView(buffers[1]!);
      final scale = (storage as DecimalType).scale;
      for (var g = 0; g < groups; g++) {
        final rows = entries(g);
        final bytes = BytesBuilder(copy: false);
        final scales = Int64List(rows.length)..fillRange(0, rows.length, scale);
        for (final i in rows) {
          final low = view.getInt64((offset + i) * 16, Endian.little);
          final high = view.getInt64((offset + i) * 16 + 8, Endian.little);
          final BigInt value;
          if (high == low >> 63) {
            _orcPutVarint(bytes, _orcZigzag(low));
            value = BigInt.from(low);
          } else {
            value = _readInteger(view, (offset + i) * 16, 16, true);
            var zigzag = value.isNegative
                ? (-value << 1) - BigInt.one
                : value << 1;
            final mask = BigInt.from(0x7f);
            while (zigzag > mask) {
              bytes.addByte((zigzag & mask).toInt() | 0x80);
              zigzag >>= 7;
            }
            bytes.addByte(zigzag.toInt());
          }
          stats[g].decimal(value);
          hashes?[g].add(
            _orcMurmur(utf8.encode(_orcDecimalText(value, scale))),
          );
        }
        out.segment(data, g, bytes.toBytes(), const []);
        out.segment(secondary, g, ints(scales, true));
      }
    case _orcStruct:
      final keep = nulls ? _orcKeptBounds(bounds, valid) : bounds;
      for (final (k, child) in n.children.indexed) {
        var values = array.children[k].slice(offset, array.length);
        if (nulls) {
          values = _takeArray(values, [
            for (var i = 0; i < array.length; i++)
              if (valid(i)) i,
          ]);
        }
        _orcEncode(out, child, values, keep, [
          for (final s in stats) s.hasNull,
        ]);
      }
    case _orcList || _orcMap:
      final length = out.stream(n.id, _orcLength);
      final size = storage is FixedSizeListType ? storage.size : null;
      (int, int) range(int i) => size != null
          ? ((offset + i) * size, size)
          : _listRange(array, offset + i);
      final childBounds = [0];
      final indices = <int>[];
      var contiguous = true;
      var first = -1;
      var end = 0;
      for (var g = 0; g < groups; g++) {
        final rows = entries(g);
        final lengths = Int64List(rows.length);
        for (final (k, i) in rows.indexed) {
          final (start, count) = range(i);
          lengths[k] = count;
          stats[g].children(count);
          if (count == 0) continue;
          if (first < 0) {
            first = start;
          } else if (start != end) {
            contiguous = false;
          }
          end = start + count;
          for (var j = start; j < end; j++) {
            indices.add(j);
          }
        }
        childBounds.add(indices.length);
        out.segment(length, g, ints(lengths, false));
      }
      Array child(Array values) => contiguous
          ? values.slice(first < 0 ? 0 : first, indices.length)
          : _takeArray(values, indices);
      if (storage is MapType) {
        final entries = array.children[0];
        _orcEncode(
          out,
          n.children[0],
          child(entries.children[0].slice(entries.offset, entries.length)),
          childBounds,
        );
        _orcEncode(
          out,
          n.children[1],
          child(entries.children[1].slice(entries.offset, entries.length)),
          childBounds,
        );
      } else {
        _orcEncode(out, n.children[0], child(array.children[0]), childBounds);
      }
    default:
      final union = storage as UnionType;
      final data = out.stream(n.id, _orcData);
      final ids = buffers[1]!;
      final dense = union.mode == UnionMode.dense;
      final offsets = dense ? ByteData.sublistView(buffers[2]!) : null;
      final arity = union.fields.length;
      final indices = [for (var c = 0; c < arity; c++) <int>[]];
      final childBounds = [
        for (var c = 0; c < arity; c++) [0],
      ];
      for (var g = 0; g < groups; g++) {
        final tags = Uint8List(bounds[g + 1] - bounds[g]);
        for (var i = bounds[g]; i < bounds[g + 1]; i++) {
          final tag = union.childIndexForTypeId(ids[offset + i]);
          tags[i - bounds[g]] = tag;
          indices[tag].add(
            dense
                ? offsets!.getInt32((offset + i) * 4, Endian.little)
                : offset + i,
          );
        }
        for (var c = 0; c < arity; c++) {
          childBounds[c].add(indices[c].length);
        }
        final b = BytesBuilder(copy: false);
        _orcPutByteRle(b, tags);
        out.segment(data, g, b.toBytes());
      }
      for (var c = 0; c < arity; c++) {
        _orcEncode(
          out,
          n.children[c],
          _takeArray(array.children[c], indices[c]),
          childBounds[c],
        );
      }
  }
}
