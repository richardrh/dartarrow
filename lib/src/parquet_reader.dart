part of 'core.dart';

// Arrow arrays from decoded Parquet columns, and the file reader. Nested
// arrays are rebuilt from definition and repetition levels as in Arrow C++:
// every node scans the levels of one of its leaves.

/// The slots of [node]: their number and which are valid.
(int, Uint8List, int) _pqSlots(_PqLevels levels, _PqColumn column) {
  final definitions = column.definitions;
  final repetitions = column.repetitions;
  final count = column.count;
  final bits = Uint8List((count + 7) >> 3);
  if (definitions == null) {
    bits.fillRange(0, bits.length, 0xff);
    return (count, bits, count);
  }
  var slots = 0;
  var valid = 0;
  for (var i = 0; i < count; i++) {
    if (definitions[i] < levels.ancestor ||
        repetitions != null && repetitions[i] > levels.rep) {
      continue;
    }
    if (definitions[i] >= levels.def) {
      bits[slots >> 3] |= 1 << (slots & 7);
      valid++;
    }
    slots++;
  }
  return (slots, Uint8List.sublistView(bits, 0, (slots + 7) >> 3), valid);
}

/// Moves [dense] values of [width] bytes to the set slots of [bits].
Uint8List _pqSpread(Uint8List dense, int width, int slots, Uint8List bits) {
  final out = Uint8List(slots * width);
  var from = 0;
  switch (width) {
    case 1:
      for (var i = 0; i < slots; i++) {
        if (_bitAt(bits, i)) out[i] = dense[from++];
      }
    case 4:
      final source = Int32List.view(dense.buffer, 0, dense.lengthInBytes >> 2);
      final target = Int32List.view(out.buffer);
      for (var i = 0; i < slots; i++) {
        if (_bitAt(bits, i)) target[i] = source[from++];
      }
    case 8:
      final source = Int64List.view(dense.buffer, 0, dense.lengthInBytes >> 3);
      final target = Int64List.view(out.buffer);
      for (var i = 0; i < slots; i++) {
        if (_bitAt(bits, i)) target[i] = source[from++];
      }
    default:
      for (var i = 0; i < slots; i++) {
        if (!_bitAt(bits, i)) continue;
        out.setRange(i * width, (i + 1) * width, dense, from);
        from += width;
      }
  }
  return out;
}

/// Little-endian integers of [from] bytes as [to] bytes, sign-extended.
Uint8List _pqResize(Uint8List source, int from, int to, int count) {
  if (from == to) return Uint8List.sublistView(source, 0, count * to);
  final out = Uint8List(count * to);
  final common = math.min(from, to);
  for (var i = 0; i < count; i++) {
    final a = i * from;
    final b = i * to;
    for (var k = 0; k < common; k++) {
      out[b + k] = source[a + k];
    }
    if (to > from && source[a + from - 1] >= 0x80) {
      out.fillRange(b + from, b + to, 0xff);
    }
  }
  return out;
}

/// Big-endian decimals of [values] as little-endian integers of [to] bytes.
Uint8List _pqDecimals(_PqValues values, int to) {
  final out = Uint8List(values.count * to);
  final data = values.data;
  var start = 0;
  for (var i = 0; i < values.count; i++) {
    final end = values.width == 0 ? values.ends[i] : start + values.width;
    final fill = end > start && data[start] >= 0x80 ? 0xff : 0;
    for (var k = 0; k < to; k++) {
      out[i * to + k] = end - 1 - k >= start ? data[end - 1 - k] : fill;
    }
    for (var k = start; k < end - to; k++) {
      if (data[k] != fill) {
        throw const FormatException('Parquet decimal exceeds its precision');
      }
    }
    start = end;
  }
  return out;
}

/// INT96 timestamps (nanoseconds of the day, Julian day) as int64
/// nanoseconds since the epoch, wrapping out of range.
Uint8List _pqInt96Nanos(_PqValues values) {
  final source = ByteData.sublistView(values.data);
  final out = Int64List(values.count);
  for (var i = 0; i < values.count; i++) {
    final nanos = source.getInt64(i * 12, Endian.little);
    final day = source.getUint32(i * 12 + 8, Endian.little) - 2440588;
    out[i] = day * 86400000000000 + nanos;
  }
  return out.buffer.asUint8List();
}

/// Offsets of the byte arrays of [values] over slots, repeating the last end
/// at nulls.
Uint8List _pqOffsets(_PqValues values, int slots, Uint8List bits, int width) {
  if (width == 4 && values.size > 0x7fffffff) {
    throw ArrowInvalid(
      'A Parquet row group holds more than 2 GiB of string or binary data in '
      'one column, which 32-bit offsets cannot address',
    );
  }
  final out = Uint8List((slots + 1) * width);
  final ends = values.ends;
  var from = 0;
  var end = 0;
  if (width == 4) {
    final offsets = Int32List.view(out.buffer);
    for (var i = 0; i < slots; i++) {
      if (_bitAt(bits, i)) end = ends[from++];
      offsets[i + 1] = end;
    }
  } else {
    final offsets = Int64List.view(out.buffer);
    for (var i = 0; i < slots; i++) {
      if (_bitAt(bits, i)) end = ends[from++];
      offsets[i + 1] = end;
    }
  }
  return out;
}

Uint8List _pqUsed(_PqValues values) =>
    Uint8List.sublistView(values.data, 0, values.size);

Array _pqLeafArray(_PqNode node, _PqColumn column) {
  final (slots, bits, valid) = _pqSlots(node.levels, column);
  final values = column.values;
  if (values.count != valid) {
    throw const FormatException('Parquet levels disagree with the values');
  }
  final hasNulls = valid != slots;
  final validity = hasNulls && node.field.nullable ? bits : null;
  final type = node.type;
  final storage = _ipcUnwrapExtensions(type);
  Array fixed(Uint8List dense, int width) => _owned(type, slots, [
    validity,
    hasNulls ? _pqSpread(dense, width, slots, bits) : dense,
  ]);

  switch (storage) {
    case NullType():
      return _nullArray(type, slots);
    case DictionaryType(:final IntegerType indexType, :final valueType):
      return _pqDictionaryArray(
        type,
        indexType,
        valueType,
        values,
        slots,
        validity,
        bits,
      );
    case Utf8Type() || BinaryType():
      if (_isView(storage)) {
        final plain = _owned(_pqNarrowBinary(storage), slots, [
          validity,
          _pqOffsets(values, slots, bits, 4),
          _pqUsed(values),
        ]);
        final views = _castArray(plain, storage, safe: false);
        return _owned(type, slots, views._physicalBuffers);
      }
      return _owned(type, slots, [
        validity,
        _pqOffsets(values, slots, bits, _offsetSize(storage)),
        _pqUsed(values),
      ]);
    case BooleanType():
      final bytes = hasNulls
          ? _pqSpread(values.data, 1, slots, bits)
          : values.data;
      final packed = Uint8List((slots + 7) >> 3);
      for (var i = 0; i < slots; i++) {
        packed[i >> 3] |= bytes[i] << (i & 7);
      }
      return _owned(type, slots, [validity, packed]);
    default:
      final width = _byteWidth(storage);
      final dense = switch (values.physical) {
        _pqInt96 => _pqInt96Nanos(values),
        _pqByteArray => _pqDecimals(values, width),
        _pqFixed when storage is DecimalType => _pqDecimals(values, width),
        _ => _pqResize(values.data, values.width, width, valid),
      };
      return fixed(dense, width);
  }
}

Array _pqDictionaryArray(
  DataType type,
  IntegerType indexType,
  DataType valueType,
  _PqValues values,
  int slots,
  Uint8List? validity,
  Uint8List bits,
) {
  final width = indexType.bitWidth ~/ 8;
  Array plain(_PqValues values, int slots, Uint8List bits) =>
      _owned(valueType, slots, [
        null,
        _pqOffsets(values, slots, bits, _offsetSize(valueType)),
        _pqUsed(values),
      ]);
  Uint8List all(int count) =>
      Uint8List((count + 7) >> 3)..fillRange(0, (count + 7) >> 3, 0xff);
  final Array dictionary;
  Uint8List dense;
  if (values.keepIndices) {
    final source = values.dictionary ?? _PqValues(_pqByteArray, 0);
    dictionary = plain(source, source.count, all(source.count));
    dense = values.indices.buffer.asUint8List();
  } else {
    // Some pages were not dictionary encoded.
    final encoded = _dictionaryEncode(
      plain(values, values.count, all(values.count)),
      'mask',
    );
    dictionary = encoded.dictionary!;
    dense = Uint8List.fromList(encoded._physicalBuffers[1]!);
  }
  final limit = indexType.signed ? indexType.bitWidth - 1 : indexType.bitWidth;
  if (limit < 31 && dictionary.length > 1 << limit) {
    throw ArrowInvalid(
      '${dictionary.length} dictionary values do not fit index type $indexType',
    );
  }
  dense = _pqResize(dense, 4, width, values.count);
  final array = _owned(type, slots, [
    validity,
    values.count == slots ? dense : _pqSpread(dense, width, slots, bits),
  ]);
  return Array._(type, slots, 0, array._physicalBuffers, const [], dictionary);
}

Array _pqBuild(_PqNode node, Map<int, _PqColumn> columns) {
  if (node.leaf case final leaf?) {
    return _pqLeafArray(node, columns[leaf.leaf]!);
  }
  final column = columns[node.leaves.first.leaf]!;
  final children = [
    for (final child in node.children) _pqBuild(child, columns),
  ];
  final storage = _ipcUnwrapExtensions(node.type);
  if (storage is! StructType) {
    return _pqListArray(node, storage, column, children.single);
  }
  final (slots, bits, valid) = _pqSlots(node.levels, column);
  if (children.any((child) => child.length != slots)) {
    throw const FormatException('Parquet struct fields disagree in length');
  }
  final validity = valid != slots && node.field.nullable ? bits : null;
  return _owned(node.type, slots, [validity], children);
}

Array _pqListArray(
  _PqNode node,
  DataType storage,
  _PqColumn column,
  Array child,
) {
  final levels = node.levels;
  final definitions = column.definitions!;
  final repetitions = column.repetitions!;
  final bits = Uint8List((column.count + 7) >> 3);
  final offsets = Int64List(column.count + 1);
  var slots = 0;
  var valid = 0;
  var end = 0;
  for (var i = 0; i < column.count; i++) {
    final definition = definitions[i];
    final repetition = repetitions[i];
    if (definition < levels.ancestor || repetition > levels.rep) continue;
    if (repetition == levels.rep) {
      if (slots == 0) {
        throw const FormatException('Parquet column starts inside a list');
      }
      offsets[slots] = ++end;
      continue;
    }
    if (definition >= levels.def - 1) {
      bits[slots >> 3] |= 1 << (slots & 7);
      valid++;
    }
    if (definition >= levels.def) end++;
    offsets[++slots] = end;
  }
  if (end != child.length) {
    throw const FormatException('Parquet list disagrees with its elements');
  }
  final validity = valid != slots && node.field.nullable
      ? Uint8List.sublistView(bits, 0, (slots + 7) >> 3)
      : null;
  if (storage is FixedSizeListType) {
    final size = storage.size;
    for (var i = 0; i < slots; i++) {
      if (_bitAt(bits, i) && offsets[i + 1] - offsets[i] != size) {
        throw ArrowInvalid(
          'Expected all lists to be of size=$size but index $i had '
          'size=${offsets[i + 1] - offsets[i]}',
        );
      }
    }
    final values = valid == slots
        ? child
        : _takeArray(child, [
            for (var i = 0; i < slots; i++)
              for (var k = 0; k < size; k++)
                _bitAt(bits, i) ? offsets[i] + k : null,
          ]);
    return _owned(node.type, slots, [validity], [values]);
  }
  final width = _offsetSize(storage);
  if (width == 4 && end > 0x7fffffff) {
    throw ArrowInvalid('Parquet list has more than 2^31 elements');
  }
  final view = storage is ListType && storage.view;
  final starts = _pqResize(
    offsets.buffer.asUint8List(),
    8,
    width,
    view ? slots : slots + 1,
  );
  if (!view) return _owned(node.type, slots, [validity, starts], [child]);
  final sizes = Int64List(slots);
  for (var i = 0; i < slots; i++) {
    sizes[i] = offsets[i + 1] - offsets[i];
  }
  return _owned(
    node.type,
    slots,
    [validity, starts, _pqResize(sizes.buffer.asUint8List(), 8, width, slots)],
    [child],
  );
}

// ---------------------------------------------------------------- file --

/// Reads a Parquet file, as PyArrow's `parquet.ParquetFile`.
///
/// The source is a path, a `File`, or the bytes as a `Uint8List` or
/// [Buffer]. A path is opened until [close] and only the footer and the
/// requested columns are read from it.
final class ParquetFile {
  /// Opens [source]. String and binary columns whose dotted path is in
  /// [readDictionary] are read as dictionary arrays. With
  /// [pageChecksumVerification], a page whose CRC disagrees raises
  /// [FormatException].
  factory ParquetFile(
    Object source, {
    Iterable<String> readDictionary = const [],
    bool pageChecksumVerification = false,
  }) {
    final opened = _PqSource(source);
    try {
      return _pqGuard(() {
        final metadata = FileMetaData._read(opened);
        final schema = _PqSchema(metadata, readDictionary.toSet());
        return ParquetFile._(opened, metadata, schema)
          .._verify = pageChecksumVerification;
      });
    } on Object {
      opened.close();
      rethrow;
    }
  }

  ParquetFile._(this._source, this.metadata, this._schema)
    : schemaArrow = Schema([
        for (final node in _schema.nodes) node.field,
      ], metadata: _schema.metadata);

  final _PqSource _source;
  final _PqSchema _schema;
  bool _closed = false;
  bool _verify = false;

  /// The footer.
  final FileMetaData metadata;

  /// The Arrow schema of the file.
  final Schema schemaArrow;

  int get numRowGroups => metadata.numRowGroups;

  bool get closed => _closed;

  /// Closes a file opened by path.
  void close() {
    if (!_closed) _source.close();
    _closed = true;
  }

  /// Reads the whole file into a table with one chunk per row group.
  ///
  /// [columns] are dotted paths; naming a group selects everything below it
  /// (`'a'` also selects field `'a.b'`) and unknown names are ignored, as in
  /// PyArrow. Fields are in the order they are first named.
  Table read({Iterable<String>? columns}) =>
      readRowGroups(Iterable<int>.generate(numRowGroups), columns: columns);

  /// Reads row group [i]; see [read].
  Table readRowGroup(int i, {Iterable<String>? columns}) =>
      readRowGroups([i], columns: columns);

  /// Reads the row groups [rowGroups] in that order; see [read].
  Table readRowGroups(Iterable<int> rowGroups, {Iterable<String>? columns}) {
    final groups = _checkedGroups(rowGroups);
    final nodes = _selected(columns);
    return _pqGuard(
      () => _tableOf(nodes, [for (final i in groups) _readGroup(i, nodes)]),
    );
  }

  /// The rows of [rowGroups] (default all) in batches of [batchSize], the
  /// last of which may be shorter. One row group is held at a time.
  Iterable<RecordBatch> iterBatches({
    int batchSize = 65536,
    Iterable<int>? rowGroups,
    Iterable<String>? columns,
  }) {
    if (batchSize <= 0) {
      throw ArgumentError('batchSize must be greater than zero');
    }
    return _batches(
      batchSize,
      _checkedGroups(rowGroups ?? Iterable<int>.generate(numRowGroups)),
      _selected(columns),
    );
  }

  Iterable<RecordBatch> _batches(
    int batchSize,
    List<int> groups,
    List<_PqNode> nodes,
  ) sync* {
    RecordBatch batch(Table rows) => RecordBatch._(rows.schema, [
      for (final column in rows.columns) column.combineChunks(),
    ], rows.numRows);
    // Rows left over from earlier groups, fewer than a batch.
    var rest = <(int, List<Array>)>[];
    for (final i in groups) {
      final table = _pqGuard(
        () => _tableOf(nodes, [...rest, _readGroup(i, nodes)]),
      );
      var start = 0;
      for (; table.numRows - start >= batchSize; start += batchSize) {
        yield batch(table.slice(start, batchSize));
      }
      final tail = table.slice(start);
      rest = [
        if (tail.numRows > 0)
          (
            tail.numRows,
            [for (final column in tail.columns) column.combineChunks()],
          ),
      ];
    }
    if (rest.isNotEmpty) yield batch(_tableOf(nodes, rest));
  }

  List<int> _checkedGroups(Iterable<int> rowGroups) {
    if (_closed) throw StateError('The Parquet file is closed');
    return [
      for (final i in rowGroups)
        i >= 0 && i < numRowGroups
            ? i
            : throw ArrowInvalid(
                'Some index in row_group_indices is $i, which is either < 0 '
                'or >= num_row_groups($numRowGroups)',
              ),
    ];
  }

  List<_PqNode> _selected(Iterable<String>? columns) {
    if (columns == null) return _schema.nodes;
    final leaves = {
      for (final name in columns)
        for (final leaf in _schema.leaves)
          if (leaf.paths.contains(name)) leaf.leaf,
    };
    final order = {
      for (final node in _schema.nodes)
        for (final leaf in node.leaves) leaf.leaf: node,
    };
    return [
      for (final node in {for (final leaf in leaves) order[leaf]!})
        node.prune(leaves)!,
    ];
  }

  List<_PqNode> _pruned(Set<int> leaves) => [
    for (final node in _schema.nodes) ?node.prune(leaves),
  ];

  Table _tableOf(List<_PqNode> nodes, List<(int, List<Array>)> groups) =>
      Table._(
        Schema([
          for (final node in nodes) node.field,
        ], metadata: _schema.metadata),
        [
          for (final (i, node) in nodes.indexed)
            ChunkedArray._(
              List.unmodifiable([for (final (_, arrays) in groups) arrays[i]]),
              node.type,
            ),
        ],
        groups.fold(0, (sum, group) => sum + group.$1),
      );

  (int, List<Array>) _readGroup(int index, List<_PqNode> nodes) {
    final group = metadata.rowGroup(index);
    if (group.numColumns != _schema.leaves.length) {
      throw const FormatException('Parquet row group has missing columns');
    }
    return (
      group.numRows,
      [
        for (final node in nodes)
          () {
            final columns = <int, _PqColumn>{};
            void load(_PqNode node) {
              if (node.leaf case final leaf?) {
                final chunk = group.column(leaf.leaf);
                columns[leaf.leaf] = _pqReadColumn(
                  leaf,
                  node.levels,
                  chunk,
                  chunk._bytes(_source),
                  keepIndices: node.type is DictionaryType,
                  verifyChecksums: _verify,
                );
              }
              node.children.forEach(load);
            }

            load(node);
            final array = _pqBuild(node, columns);
            if (array.length != group.numRows) {
              throw FormatException(
                'Parquet column ${node.field.name} has ${array.length} rows, '
                'not ${group.numRows}',
              );
            }
            return array;
          }(),
      ],
    );
  }
}

// ---------------------------------------------------------- read_table --

/// A selected column: its field, the leaves it needs and how to take it from
/// a table of (at least) those leaves.
typedef _PqProjection = (
  Field field,
  Iterable<int> leaves,
  ChunkedArray Function(Table table) take,
);

_PqProjection _pqProject(ParquetFile file, String name) {
  Never missing() => throw ArrowInvalid(
    'No match for FieldRef.Name($name) in ${file.schemaArrow}',
  );
  _PqNode find(List<_PqNode> nodes, String name) {
    final matches = nodes.where((node) => node.field.name == name);
    if (matches.isEmpty) missing();
    if (matches.length > 1) {
      throw ArrowInvalid('Multiple matches for FieldRef.Name($name)');
    }
    return matches.single;
  }

  Iterable<int> leaves(_PqNode node) => node.leaves.map((leaf) => leaf.leaf);
  final nodes = file._schema.nodes;
  if (nodes.any((node) => node.field.name == name)) {
    final node = find(nodes, name);
    return (node.field, leaves(node), (table) => table.column(name));
  }
  // A path through structs, such as `point.x`, is a column named `x`.
  final path = name.split('.');
  var node = find(nodes, path.first);
  for (final part in path.skip(1)) {
    if (node.type is! StructType) missing();
    node = find(node.children, part);
  }
  return (
    node.field.withNullable(true),
    leaves(node),
    (table) {
      var column = table.column(path.first);
      for (final part in path.skip(1)) {
        final fields = (column.type as StructType).fields;
        final index = fields.indexWhere((field) => field.name == part);
        column = column.flatten()[index];
      }
      return column;
    },
  );
}

/// [filters] as an expression, as `pyarrow.parquet.filters_to_expression`:
/// `(column, operator, value)` records that all must hold, or a list of such
/// lists of which one must; see [readTable]. An [Expression] is itself.
Expression filtersToExpression(Object filters) {
  if (filters is Expression) return filters;
  Expression one(Object? condition) {
    if (condition is! (String, String, Object?)) {
      throw ArgumentError.value(
        condition,
        'filters',
        'Expected (column, operator, value) records',
      );
    }
    final (name, op, value) = condition;
    final field = Expression.field(name);
    Expression among() => value is Iterable<Object?>
        ? field.isin(value is List ? value : value.toList())
        : value is Array
        ? field.isin(value)
        : throw ArrowTypeError("'$op' needs a list of values, not $value");
    return switch (op) {
      '=' || '==' => field.equal(value),
      '!=' => field.notEqual(value),
      '<' => field < value,
      '>' => field > value,
      '<=' => field <= value,
      '>=' => field >= value,
      'in' => among(),
      'not in' => ~among(),
      _ => throw ArgumentError.value(op, 'filters', 'Unknown operator'),
    };
  }

  Expression all(List<Object?> conditions) => conditions.isEmpty
      ? throw ArgumentError('Malformed filters')
      : conditions.map(one).reduce((a, b) => a & b);
  if (filters is! List<Object?>) {
    throw ArrowTypeError('Expected a list or an Expression for filters');
  }
  return filters.isNotEmpty && filters.every((f) => f is List<Object?>)
      ? filters.map((f) => all(f! as List<Object?>)).reduce((a, b) => a | b)
      : all(filters);
}

/// [filter] with fields by name, where a dotted name leads into structs
/// unless a column has it.
Expression _namedFields(Expression filter, Schema schema) => filter._mapped(
  (part) => switch (part) {
    _FieldExpression(path: [final String name])
        when name.contains('.') && !schema.names.contains(name) =>
      _FieldExpression(name.split('.')),
    _FieldExpression(path: [final int _, ...final rest]) => _FieldExpression([
      schema.fields[part._resolve(schema).first].name,
      ...rest,
    ]),
    _ => part,
  },
);

/// Reads Parquet data into a table, as `pyarrow.parquet.read_table`.
///
/// [source] is a path, a `File`, the bytes as a `Uint8List` or [Buffer], or a
/// dataset: a directory, which is read with all files below it, or a list of
/// paths. Only the selected columns are read.
///
/// [columns] are names, in the order wanted; `'point.x'` takes field `x` of
/// struct column `point` as a column named `x`. An unknown name raises
/// [ArrowInvalid]. [filters] keeps the rows for which all conditions hold,
/// or, given a list of such lists, those of any of them:
///
/// ```dart
/// pq.readTable(
///   'sales.parquet',
///   columns: ['city', 'price'],
///   filters: [('year', '>=', 2024), ('city', 'in', ['Oslo', 'Rome'])],
/// );
/// ```
///
/// The operators are `=`, `==`, `!=`, `<`, `>`, `<=`, `>=`, `in` and
/// `not in`; filter columns need not be selected. An [Expression] also works.
/// Files and row groups whose partition values or statistics prove that no
/// row matches are not read.
///
/// String and binary columns of a file whose dotted path is in
/// [readDictionary] become dictionary arrays, and [pageChecksumVerification]
/// checks the CRC of a file's pages that have one.
///
/// The others are for datasets, as in `dataset`: [schema] to read all files
/// as, [filesystem], [ignorePrefixes] of names to leave out, and
/// [partitioning]. The default of the last finds `year=2024` directories and
/// gives a dictionary column for each.
Table readTable(
  Object source, {
  Iterable<String>? columns,
  Object? filters,
  Schema? schema,
  Object? filesystem,
  Object? partitioning = 'hive',
  List<String> ignorePrefixes = const ['.', '_'],
  Iterable<String> readDictionary = const [],
  bool pageChecksumVerification = false,
}) {
  final filter = filters == null ? null : filtersToExpression(filters);
  final path = switch (source) {
    String() => source,
    FileSystemEntity(:final path) => path,
    _ => null,
  };
  final (system, place) = path == null
      ? (null, '')
      : _located(path, filesystem);
  final isFile = system?.getFileInfo(place).type != FileType.directory;
  if (schema != null ||
      !isFile ||
      source is List<Object?> && source is! Uint8List) {
    final data = dataset(
      source is Uint8List || source is Buffer
          ? throw ArgumentError('A schema needs a path to read')
          : source,
      schema: schema,
      filesystem: filesystem,
      partitioning: path != null && isFile
          ? null
          : partitioning == 'hive'
          ? HivePartitioning.discover(inferDictionary: true)
          : partitioning,
      ignorePrefixes: ignorePrefixes,
    );
    return data.toTable(
      columns: columns,
      filter: filter == null ? null : _namedFields(filter, data.schema),
    );
  }
  final file = ParquetFile(
    system == null || system is LocalFileSystem && !place.startsWith('file:')
        ? (system == null ? source : place)
        : system.openInputFile(place),
    readDictionary: readDictionary,
    pageChecksumVerification: pageChecksumVerification,
  );
  try {
    if (columns == null && filter == null) return file.read();
    final outputs = columns == null
        ? null
        : [for (final name in columns) _pqProject(file, name)];
    final nodes = outputs == null
        ? file._schema.nodes
        : file._pruned({for (final (_, leaves, _) in outputs) ...leaves});
    final all = file.schemaArrow;
    final where = filter == null ? null : _namedFields(filter, all);
    final filterNodes = file._pruned({
      for (final field in where?._fields ?? const <_FieldExpression>[])
        ..._pqProject(file, field.path.join('.')).$2,
    });
    if (where != null) {
      _evaluateFilter(where, all, [
        for (final field in all.fields) chunkedArray([], type: field.type),
      ], 0);
    }

    final parts = <Table>[];
    for (var i = 0; i < file.numRowGroups; i++) {
      ChunkedArray? mask;
      if (where != null) {
        final group = file.metadata.rowGroup(i);
        final mayMatch = _mayMatch(where, (field) {
          final type = field._find(all)?.type;
          return type == null ? null : _parquetKnown(group, field, type);
        });
        if (!mayMatch) continue;
        final rows = _pqGuard(
          () => file._tableOf(filterNodes, [file._readGroup(i, filterNodes)]),
        );
        mask = _evaluateFilter(where, rows.schema, rows.columns, rows.numRows);
        if (_selectedPositions(_combine(mask)).isEmpty) continue;
      }
      final part = _pqGuard(
        () => file._tableOf(nodes, [file._readGroup(i, nodes)]),
      );
      parts.add(mask == null ? part : part.filter(mask));
    }
    final rows = parts.fold(0, (sum, part) => sum + part.numRows);
    final found = Table._(file._tableOf(nodes, const []).schema, [
      for (final (i, node) in nodes.indexed)
        ChunkedArray._(
          List.unmodifiable([
            for (final part in parts) ...part.columns[i].chunks,
          ]),
          node.type,
        ),
    ], rows);
    if (outputs == null) return found;
    return Table._(
      Schema([
        for (final (field, _, _) in outputs) field,
      ], metadata: file._schema.metadata),
      [for (final (_, _, take) in outputs) take(found)],
      rows,
    );
  } finally {
    file.close();
  }
}

/// Writes [table] as Parquet files below [rootPath], as
/// `pyarrow.parquet.write_to_dataset`: a directory such as `year=2024` for
/// each combination of the columns [partitionCols], and file names of their
/// own for each call, so that calls add to a dataset. The other options are
/// those of `writeDataset`.
void writeToDataset(
  Table table,
  Object rootPath, {
  List<String>? partitionCols,
  Object? filesystem,
  Schema? schema,
  Partitioning? partitioning,
  String? basenameTemplate,
  FileWriteOptions? fileOptions,
  void Function(WrittenFile file)? fileVisitor,
  String existingDataBehavior = 'overwrite_or_ignore',
}) {
  final random = math.Random.secure();
  writeDataset(
    table,
    rootPath,
    format: fileOptions?.format ?? 'parquet',
    schema: schema,
    filesystem: filesystem,
    partitioning: partitioning ?? partitionCols,
    partitioningFlavor: partitioning == null && partitionCols != null
        ? 'hive'
        : null,
    basenameTemplate:
        basenameTemplate ??
        '${[for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join()}-{i}.parquet',
    fileOptions: fileOptions,
    fileVisitor: fileVisitor,
    existingDataBehavior: existingDataBehavior,
  );
}

T _pqOpened<T>(Object source, T Function(ParquetFile file) body) {
  final file = ParquetFile(source);
  try {
    return body(file);
  } finally {
    file.close();
  }
}

/// The Arrow schema of a Parquet file, as `pyarrow.parquet.read_schema`.
Schema readSchema(Object source) =>
    _pqOpened(source, (file) => file.schemaArrow);

/// The footer of a Parquet file, as `pyarrow.parquet.read_metadata`.
FileMetaData readMetadata(Object source) {
  final opened = _PqSource(source);
  try {
    return _pqGuard(() {
      final metadata = FileMetaData._read(opened);
      try {
        // Nested groups must be well formed; leaf annotations need not be
        // ones Arrow can read.
        _PqSchema(metadata, const {});
      } on ArrowNotImplementedError {
        // The footer is still readable.
      }
      return metadata;
    });
  } finally {
    opened.close();
  }
}
