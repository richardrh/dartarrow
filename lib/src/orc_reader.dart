part of 'core.dart';

// Arrow arrays from ORC stripes, and the file reader. Columns are the
// pre-order ids of the ORC type tree; the children of a column hold values
// only for the rows where the column itself is present.

const _orcPresent = 0;
const _orcData = 1;
const _orcLength = 2;
const _orcDictionaryData = 3;
const _orcSecondary = 5;
const _orcStreamNames = {
  _orcPresent: 'PRESENT',
  _orcData: 'DATA',
  _orcLength: 'LENGTH',
  _orcDictionaryData: 'DICTIONARY_DATA',
  _orcSecondary: 'SECONDARY',
};

/// Seconds from the Unix epoch to 2015-01-01, ORC's timestamp base.
const _orcEpoch = 1420070400;

/// The streams of one stripe.
final class _OrcStripe {
  _OrcStripe(_OrcTail tail, _OrcStripeInfo info, Uint8List bytes)
    : _compression = tail.compression,
      _blockSize = tail.blockSize,
      rows = info.rows {
    final footerStart = info.indexLength + info.dataLength;
    final footer = _OrcMessage(
      _orcDecompress(
        _compression,
        _blockSize,
        Uint8List.sublistView(
          bytes,
          footerStart,
          footerStart + info.footerLength,
        ),
      ),
    );
    var offset = 0;
    for (final stream in footer.messages(1)) {
      final length = stream.uint(3) ?? 0;
      if (length > footerStart - offset) {
        throw const FormatException('ORC stream past its stripe');
      }
      final kind = stream.uint(1) ?? 0;
      final column = stream.uint(2) ?? 0;
      if (kind <= _orcSecondary && column < tail.types.length) {
        _streams[column * 8 + kind] = Uint8List.sublistView(
          bytes,
          offset,
          offset + length,
        );
      }
      offset += length;
    }
    encodings = footer.messages(2);
    final zone = footer.text(3);
    this.zone = zone == null || zone.isEmpty ? null : _zoneOf(zone);
  }

  final int _compression;
  final int _blockSize;
  final int rows;
  final _streams = <int, Uint8List>{};
  late final List<_OrcMessage> encodings;
  late final _Zone? zone;

  Uint8List? stream(int column, int kind) =>
      switch (_streams[column * 8 + kind]) {
        final bytes? => _orcDecompress(_compression, _blockSize, bytes),
        null => null,
      };

  Uint8List need(int column, int kind, String reader) =>
      stream(column, kind) ??
      (throw FormatException(
        '${_orcStreamNames[kind]} stream not found in $reader',
      ));

  /// The encoding kind of [column]: DIRECT, DICTIONARY, DIRECT_V2 or
  /// DICTIONARY_V2.
  int encoding(int column) => column < encodings.length
      ? encodings[column].uint(1) ?? 0
      : throw FormatException('No encoding for ORC column $column');
}

/// [count] values of integer RLE, refusing counts the stream cannot hold.
Int64List _orcIntStream(Uint8List bytes, int count, bool signed, int kind) {
  if (count > bytes.length * 130 + 130) {
    throw const FormatException('ORC integer stream too short');
  }
  return _orcInts(bytes, count, signed, kind >= 2 ? 2 : 1);
}

int _orcCount(Uint8List bits, int length) {
  var count = 0;
  for (var i = 0; i < length; i++) {
    if (bits[i >> 3] & (1 << (i & 7)) != 0) count++;
  }
  return count;
}

/// Reads the columns of an ORC file into Arrow arrays.
final class _OrcColumns {
  _OrcColumns(this.tail, this.selected, this.decimal64);

  final _OrcTail tail;

  /// Which columns are read; null for all.
  final List<bool>? selected;

  /// Whether decimals of up to 18 digits are integer RLE (file version
  /// UNSTABLE-PRE-2.0).
  final bool decimal64;

  bool isSelected(int id) => selected?[id] ?? true;

  late final List<DataType?> _types = List.filled(tail.types.length, null);

  /// The Arrow type of column [id] as selected.
  DataType type(int id) {
    if (!isSelected(id)) return const NullType();
    return _types[id] ??= _arrowType(id);
  }

  Field field(int id, String name, {bool nullable = true}) {
    final attributes = tail.types[id].attributes;
    return Field(
      name,
      type(id),
      nullable: nullable,
      metadata: attributes.isEmpty ? null : attributes,
    );
  }

  DataType _arrowType(int id) {
    final t = tail.types[id];
    final sub = t.subtypes;
    return switch (t.kind) {
      _orcBoolean => const BooleanType(),
      _orcByte => IntegerType(8),
      _orcShort => IntegerType(16),
      _orcInt => IntegerType(32),
      _orcLong => IntegerType(64),
      _orcFloat => FloatingType(32),
      _orcDouble => FloatingType(64),
      _orcString || _orcVarchar || _orcChar => const Utf8Type(),
      _orcBinary => const BinaryType(),
      _orcTimestamp => const TimestampType(TimeUnit.nanosecond),
      _orcInstant => const TimestampType(TimeUnit.nanosecond, timeZone: 'UTC'),
      _orcDate => const DateType(),
      _orcDecimal => _orcDecimalType(t),
      _orcList => ListType(field(sub[0], 'item')),
      _orcMap => MapType(
        field(sub[0], 'key', nullable: false),
        field(sub[1], 'value'),
      ),
      _orcStruct => StructType([
        for (final (i, child) in sub.indexed)
          if (isSelected(child)) field(child, t.names[i]),
      ]),
      _ => UnionType([
        for (final (i, child) in sub.indexed) field(child, '_union_$i'),
      ]),
    };
  }

  /// Column [id] of [s] with [rows] entries.
  Array read(_OrcStripe s, int id, int rows) {
    final arrow = type(id);
    if (arrow is NullType) return _nullArray(arrow, rows);
    final t = tail.types[id];
    final present = s.stream(id, _orcPresent);
    if (present != null && rows > present.length * 520 + 520) {
      throw const FormatException('ORC PRESENT stream too short');
    }
    final bits = present == null ? null : _orcBits(present, rows);
    final valid = bits == null ? rows : _orcCount(bits, rows);
    final validity = valid == rows ? null : bits;
    final encoding = s.encoding(id);
    Uint8List data(String reader) => s.need(id, _orcData, reader);
    Int64List ints(int kind, bool signed, String reader) =>
        _orcIntStream(s.need(id, kind, reader), valid, signed, encoding);
    Array fixed(Uint8List dense, int width) => _owned(arrow, rows, [
      validity,
      validity == null ? dense : _pqSpread(dense, width, rows, validity),
    ]);
    Array integers(int width, String reader) => fixed(
      _pqResize(
        ints(_orcData, true, reader).buffer.asUint8List(),
        8,
        width,
        valid,
      ),
      width,
    );

    switch (t.kind) {
      case _orcBoolean:
        final stream = data('BooleanColumnReader');
        if (valid > stream.length * 520 + 520) {
          throw const FormatException('ORC boolean stream too short');
        }
        final dense = _orcBits(stream, valid);
        if (validity == null) return _owned(arrow, rows, [null, dense]);
        final out = Uint8List((rows + 7) >> 3);
        var from = 0;
        for (var i = 0; i < rows; i++) {
          if (_bitAt(validity, i) && _bitAt(dense, from++)) {
            out[i >> 3] |= 1 << (i & 7);
          }
        }
        return _owned(arrow, rows, [validity, out]);
      case _orcByte:
        final stream = data('ByteColumnReader');
        if (valid > stream.length * 65 + 130) {
          throw const FormatException('ORC byte stream too short');
        }
        return fixed(_orcByteRle(stream, valid), 1);
      case _orcShort:
        return integers(2, 'IntegerColumnReader');
      case _orcInt || _orcDate:
        return integers(4, 'IntegerColumnReader');
      case _orcLong:
        return integers(8, 'IntegerColumnReader');
      case _orcFloat || _orcDouble:
        final width = t.kind == _orcFloat ? 4 : 8;
        final stream = data('DoubleColumnReader');
        if (stream.length < valid * width) {
          throw const FormatException('ORC floating stream too short');
        }
        return fixed(
          Uint8List.fromList(stream.sublist(0, valid * width)),
          width,
        );
      case _orcString || _orcVarchar || _orcChar || _orcBinary:
        return _strings(s, id, arrow, rows, valid, validity, encoding);
      case _orcTimestamp || _orcInstant:
        final seconds = ints(_orcData, true, 'TimestampColumnReader');
        final nanos = ints(_orcSecondary, false, 'TimestampColumnReader');
        final zone = t.kind == _orcInstant ? null : s.zone;
        final epoch = zone == null
            ? _orcEpoch
            : _orcEpoch - zone.offsetAt(BigInt.from(_orcEpoch));
        final out = Int64List(valid);
        for (var i = 0; i < valid; i++) {
          final raw = nanos[i];
          final zeros = raw & 7;
          // ORC C++ stores the nanoseconds of negative times negated.
          var nano = raw >> 3;
          for (var k = zeros == 0 ? 0 : zeros + 1; k > 0; k--) {
            nano *= 10;
          }
          var second = seconds[i] + epoch;
          if (zone != null) second += zone.offsetAt(BigInt.from(second));
          if (second < 0 && nano > 999999) second -= 1;
          out[i] = second * 1000000000 + nano;
        }
        return fixed(out.buffer.asUint8List(), 8);
      case _orcDecimal:
        return fixed(_decimals(s, id, t, valid, encoding), 16);
      case _orcStruct:
        final children = [
          for (final child in t.subtypes)
            if (isSelected(child))
              _spread(read(s, child, valid), validity, rows),
        ];
        return _owned(arrow, rows, [validity], children);
      case _orcList || _orcMap:
        final lengths = ints(_orcLength, false, 'ListColumnReader');
        final offsets = Int32List(rows + 1);
        var total = 0;
        var from = 0;
        for (var i = 0; i < rows; i++) {
          if (validity == null || _bitAt(validity, i)) {
            final length = lengths[from++];
            if (length < 0 || length > 0x7fffffff - total) {
              throw const FormatException('Invalid ORC list length');
            }
            total += length;
          }
          offsets[i + 1] = total;
        }
        final Array child;
        if (t.kind == _orcList) {
          child = read(s, t.subtypes[0], total);
        } else {
          final map = arrow as MapType;
          child = _owned(
            map.entriesField.type,
            total,
            [null],
            [read(s, t.subtypes[0], total), read(s, t.subtypes[1], total)],
          );
        }
        return _owned(
          arrow,
          rows,
          [validity, offsets.buffer.asUint8List()],
          [child],
        );
      default:
        final stream = data('UnionColumnReader');
        if (valid > stream.length * 65 + 130) {
          throw const FormatException('ORC union stream too short');
        }
        final tags = _orcByteRle(stream, valid);
        final arity = t.subtypes.length;
        final counts = List.filled(arity, 0);
        for (final tag in tags) {
          if (tag >= arity) throw FormatException('Invalid ORC union tag $tag');
          counts[tag]++;
        }
        final ids = Uint8List(rows);
        final indices = [
          for (var c = 0; c < arity; c++) List<int?>.filled(rows, null),
        ];
        final seen = List.filled(arity, 0);
        var from = 0;
        for (var i = 0; i < rows; i++) {
          if (validity != null && !_bitAt(validity, i)) continue;
          final tag = tags[from++];
          ids[i] = tag;
          indices[tag][i] = seen[tag]++;
        }
        return _owned(
          arrow,
          rows,
          [null, ids],
          [
            for (var c = 0; c < arity; c++)
              _takeArray(read(s, t.subtypes[c], counts[c]), indices[c]),
          ],
        );
    }
  }

  /// [child] of the present rows spread over [rows] rows of [validity].
  Array _spread(Array child, Uint8List? validity, int rows) {
    if (validity == null) return child;
    var from = 0;
    return _takeArray(child, [
      for (var i = 0; i < rows; i++)
        if (_bitAt(validity, i)) from++ else null,
    ]);
  }

  Array _strings(
    _OrcStripe s,
    int id,
    DataType arrow,
    int rows,
    int valid,
    Uint8List? validity,
    int encoding,
  ) {
    final reader = encoding.isOdd
        ? 'StringDictionaryColumn'
        : 'StringDirectColumnReader';
    final offsets = Int32List(rows + 1);
    Uint8List bytes;
    if (encoding.isEven) {
      final lengths = _orcIntStream(
        s.need(id, _orcLength, reader),
        valid,
        false,
        encoding,
      );
      bytes = s.stream(id, _orcData) ?? Uint8List(0);
      var total = 0;
      var from = 0;
      for (var i = 0; i < rows; i++) {
        if (validity == null || _bitAt(validity, i)) {
          final length = lengths[from++];
          if (length < 0 || length > bytes.length - total) {
            throw const FormatException('Invalid ORC string length');
          }
          total += length;
        }
        offsets[i + 1] = total;
      }
      bytes = Uint8List.sublistView(bytes, 0, total);
    } else {
      final size = s.encodings[id].uint(2) ?? 0;
      final dictionary = s.stream(id, _orcDictionaryData) ?? Uint8List(0);
      final lengthStream = s.need(id, _orcLength, reader);
      if (size > lengthStream.length * 130 + 130) {
        throw const FormatException('ORC dictionary too large');
      }
      final lengths = _orcInts(
        lengthStream,
        size,
        false,
        encoding >= 2 ? 2 : 1,
      );
      final starts = Int64List(size + 1);
      for (var i = 0; i < size; i++) {
        final length = lengths[i];
        if (length < 0) {
          throw const FormatException('Negative dictionary entry length');
        }
        if (length > dictionary.length - starts[i]) {
          throw const FormatException('ORC dictionary entry past its data');
        }
        starts[i + 1] = starts[i] + length;
      }
      final indices = _orcIntStream(
        s.need(id, _orcData, reader),
        valid,
        false,
        encoding,
      );
      var total = 0;
      for (final index in indices) {
        if (index < 0 || index >= size) {
          throw FormatException('ORC dictionary index $index out of range');
        }
        total += lengths[index];
        if (total > 0x7fffffff) {
          throw ArrowInvalid('ORC string column exceeds 2 GiB');
        }
      }
      bytes = Uint8List(total);
      total = 0;
      var from = 0;
      for (var i = 0; i < rows; i++) {
        if (validity == null || _bitAt(validity, i)) {
          final index = indices[from++];
          final start = starts[index];
          bytes.setRange(total, total += lengths[index], dictionary, start);
        }
        offsets[i + 1] = total;
      }
    }
    return _owned(arrow, rows, [validity, offsets.buffer.asUint8List(), bytes]);
  }

  Uint8List _decimals(
    _OrcStripe s,
    int id,
    _OrcType t,
    int valid,
    int encoding,
  ) {
    const reader = 'DecimalColumnReader';
    final out = Uint8List(valid * 16);
    final view = ByteData.sublistView(out);
    final precision = t.precision;
    if (decimal64 && precision != 0 && precision <= 18) {
      // Always integer RLE v2, whatever the encoding says.
      final values = _orcIntStream(
        s.need(id, _orcData, reader),
        valid,
        true,
        2,
      );
      for (var i = 0; i < valid; i++) {
        view
          ..setInt64(i * 16, values[i], Endian.little)
          ..setInt64(i * 16 + 8, values[i] >> 63, Endian.little);
      }
      return out;
    }
    final data = _OrcBytes(s.need(id, _orcData, reader));
    final scales = _orcIntStream(
      s.need(id, _orcSecondary, reader),
      valid,
      true,
      encoding,
    );
    final ten = BigInt.from(10);
    for (var i = 0; i < valid; i++) {
      // An unbounded zigzag varint.
      var small = 0;
      BigInt? big;
      for (var shift = 0; ; shift += 7) {
        if (shift > 140) {
          throw const FormatException('ORC decimal too long');
        }
        final b = data.byte();
        if (shift < 56) {
          small |= (b & 0x7f) << shift;
        } else {
          big ??= BigInt.from(small);
          big |= BigInt.from(b & 0x7f) << shift;
        }
        if (b < 0x80) break;
      }
      var value = big == null
          ? BigInt.from((small >>> 1) ^ -(small & 1))
          : (big.isOdd ? -((big + BigInt.one) >> 1) : big >> 1);
      if (scales[i] < 0 || scales[i] > 38) {
        throw const FormatException('Decimal scale out of range');
      }
      final shift = t.scale - scales[i];
      if (shift > 0) {
        value *= ten.pow(shift);
      } else if (shift < 0) {
        value = value ~/ ten.pow(-shift);
      }
      if (value.bitLength > 127) {
        throw const FormatException('ORC decimal exceeds 128 bits');
      }
      _writeInteger(view, i * 16, 16, value);
    }
    return out;
  }
}

DecimalType _orcDecimalType(_OrcType t) {
  final precision = t.precision == 0 ? 38 : t.precision;
  if (precision > 38 || t.scale > precision) {
    throw FormatException('Invalid ORC decimal($precision, ${t.scale})');
  }
  return DecimalType(precision, t.scale);
}

// ---------------------------------------------------------------- file --

/// Reads an ORC file, as PyArrow's `orc.ORCFile`.
///
/// The source is a path, a `File`, or the bytes as a `Uint8List` or
/// [Buffer]. A path is opened until [close]; only the tail and the stripes
/// read are loaded from it.
final class ORCFile {
  /// Opens [source]. Data that is not ORC is a [FormatException].
  factory ORCFile(Object source) {
    final opened = _PqSource(source);
    try {
      return ORCFile._(opened, _orcGuard(() => _OrcTail.read(opened)));
    } on Object {
      opened.close();
      rethrow;
    }
  }

  ORCFile._(this._source, this._tail);

  final _PqSource _source;
  final _OrcTail _tail;
  bool _closed = false;

  /// Closes a file opened by path.
  void close() {
    if (!_closed) _source.close();
    _closed = true;
  }

  /// The number of rows.
  int get nrows => _tail.rows;

  /// The number of stripes.
  int get nstripes => _tail.stripes.length;

  /// The number of stripe statistics in the file tail.
  int get nstripeStatistics => _orcGuard(() => _tail.stripeStatistics.length);

  /// The user metadata.
  ByteMetadata get metadata => ByteMetadata({
    for (final item in _tail.footer.messages(5))
      utf8.encode(item.text(1) ?? ''): item.bytes(2) ?? Uint8List(0),
  });

  /// The Arrow schema; the user metadata is its metadata.
  Schema get schema => _schema(null);

  Schema _schema(_OrcColumns? columns) {
    final types = _tail.types;
    if (types.isEmpty || types[0].kind != _orcStruct) {
      throw ArrowNotImplementedError(
        'Only ORC files with a top-level struct can be handled',
      );
    }
    columns ??= _columns(null);
    final type = columns.type(0) as StructType;
    final metadata = this.metadata;
    return Schema(type.fields, metadata: metadata.isEmpty ? null : metadata);
  }

  _OrcColumns _columns(List<bool>? selected) {
    final version = _tail.version;
    return _OrcColumns(
      _tail,
      selected,
      version.length == 2 && version[0] == 1 && version[1] == 9999,
    );
  }

  /// The format version, such as `'0.12'`.
  String get fileVersion {
    final version = _tail.version;
    return version.length == 2 ? version.join('.') : '0.11';
  }

  /// The writer and its version, such as `'ORC Java 1.8.0'`.
  String get softwareVersion {
    final id = _tail.footer.uint(9) ?? 0;
    final name = id < _orcWriterNames.length
        ? _orcWriterNames[id]
        : 'Unknown($id)';
    final version = _tail.footer.text(12);
    return version == null ? name : '$name $version';
  }

  /// The compression: `UNCOMPRESSED`, `ZLIB`, `SNAPPY`, `LZO`, `LZ4` or
  /// `ZSTD`.
  String get compression => _tail.compression < _orcCompressions.length
      ? _orcCompressions[_tail.compression]
      : 'UNKNOWN';

  /// The compression block size in bytes.
  int get compressionSize => _tail.blockSize;

  /// The writer, such as `'ORC_JAVA'`; writers PyArrow does not know are an
  /// [ArgumentError].
  String get writer {
    final id = _tail.footer.uint(9) ?? 0;
    return id < 5
        ? _orcWriterIds[id]
        : throw ArgumentError('Unsupported writer ID');
  }

  /// The writer version, such as `'ORC_135'`; versions PyArrow does not
  /// know are an [ArgumentError].
  String get writerVersion {
    final version = _tail.postscript.uint(6) ?? 0;
    return version < _orcWriterVersions.length
        ? _orcWriterVersions[version]
        : throw ArgumentError('Unsupported writer version');
  }

  /// Rows per row index entry; 0 when there is no index.
  int get rowIndexStride => _tail.footer.uint(8) ?? 0;

  /// The length of the stripe statistics section in bytes.
  int get stripeStatisticsLength => _tail.metadataLength;

  /// The length of the stripes in bytes.
  int get contentLength => _tail.footer.uint(2) ?? 0;

  /// The file length in bytes.
  int get fileLength => _tail.fileLength;

  /// The length of the postscript in bytes.
  int get filePostscriptLength => _tail.postscriptLength;

  /// The length of the footer in bytes.
  int get fileFooterLength => _tail.footerLength;

  /// Reads the whole file into a table with one chunk per stripe.
  ///
  /// [columns] are top-level field indices, or names where `'a.b'` selects
  /// field `b` of struct `a`; fields keep the file's order. An unknown name
  /// is an [ArgumentError], an index out of range an [ArgumentError].
  Table read({Iterable<Object>? columns}) {
    final selection = _select(columns);
    final schema = _schema(selection);
    final batches = [
      for (var i = 0; i < nstripes; i++) _readStripe(i, selection, schema),
    ];
    return Table._(schema, [
      for (var c = 0; c < schema.length; c++)
        ChunkedArray._(
          List.unmodifiable([for (final b in batches) b.columns[c]]),
          schema.fields[c].type,
        ),
    ], batches.fold(0, (sum, b) => sum + b.numRows));
  }

  /// Reads stripe [n]; see [read].
  RecordBatch readStripe(int n, {Iterable<Object>? columns}) {
    if (n < 0 || n >= nstripes) {
      throw ArrowInvalid('Out of bounds stripe: $n');
    }
    final selection = _select(columns);
    return _readStripe(n, selection, _schema(selection));
  }

  RecordBatch _readStripe(int n, _OrcColumns selection, Schema schema) {
    if (_closed) throw StateError('The ORC file is closed');
    return _orcGuard(() {
      final info = _tail.stripes[n];
      final length = info.indexLength + info.dataLength + info.footerLength;
      if (info.offset < 0 ||
          length < 0 ||
          info.offset > _tail.fileLength - length) {
        throw const FormatException('ORC stripe past the end of the file');
      }
      final stripe = _OrcStripe(_tail, info, _source.read(info.offset, length));
      final root = _tail.types[0];
      final rows = schema.length == 0 ? 0 : stripe.rows;
      final arrays = [
        for (final child in root.subtypes)
          if (selection.isSelected(child)) selection.read(stripe, child, rows),
      ];
      return RecordBatch._(schema, arrays, rows);
    });
  }

  /// The selection of [columns] as PyArrow's `ORCFile._select_names` and
  /// ORC's `include` make it.
  _OrcColumns _select(Iterable<Object>? columns) {
    if (columns == null) return _columns(null);
    final schema = this.schema;
    var names = <Object>[];
    for (final column in columns) {
      if (column is! int) {
        names = columns.toList();
        break;
      }
      if (column < 0 || column >= schema.length) {
        throw ArgumentError(
          'Column indices must be in 0 <= ind < ${schema.length}, '
          'got $column',
        );
      }
      names.add(schema.fields[column].name);
    }
    final ids = <String, int>{};
    void visit(int id, String prefix) {
      final type = _tail.types[id];
      for (final (i, child) in type.subtypes.indexed) {
        if (type.kind == _orcStruct) {
          final name = prefix.isEmpty
              ? type.names[i]
              : '$prefix.${type.names[i]}';
          ids[name] = child;
          visit(child, name);
        } else {
          visit(child, prefix);
        }
      }
    }

    visit(0, '');
    final selected = List.filled(_tail.types.length, false);
    selected[0] = true;
    for (final name in names) {
      if (name is! String) {
        throw ArrowTypeError('Expected a column name or index, not $name');
      }
      final id =
          ids[name] ??
          (throw ArgumentError(
            'Invalid column selected $name. Valid names are '
            '${(ids.keys.toList()..sort()).join(', ')}',
          ));
      for (var up = id; up >= 0 && !selected[up]; up = _tail.parents[up]) {
        selected[up] = true;
      }
      void down(int id) {
        selected[id] = true;
        _tail.types[id].subtypes.forEach(down);
      }

      down(id);
    }
    return _columns(selected);
  }
}

/// Reads an ORC file into a table, as `pyarrow.orc.read_table`; see
/// [ORCFile.read] for [columns].
Table readOrcTable(Object source, {Iterable<Object>? columns}) {
  final file = ORCFile(source);
  try {
    // PyArrow reads everything and selects no column: all rows remain.
    if (columns != null && columns.isEmpty) {
      final schema = file.schema;
      return Table._(
        Schema(const [], metadata: schema.metadata),
        const [],
        file.nrows,
      );
    }
    return file.read(columns: columns);
  } finally {
    file.close();
  }
}
