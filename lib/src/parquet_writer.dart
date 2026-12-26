part of 'core.dart';

// Writing Parquet files, as Arrow C++'s writer: the Parquet schema of an
// Arrow schema, definition and repetition levels from offsets, pages and
// footer. A row group is encoded column by column and written out before the
// next one starts.

const _pqCreatedBy = 'parquet-cpp-arrow version 26.0.0';
const _pqRequired = 0, _pqOptional = 1, _pqRepeated = 2;

/// How the values of a leaf compare, for statistics.
const _pqOrderNone = 0,
    _pqOrderSigned = 1,
    _pqOrderUnsigned = 2,
    _pqOrderFloat = 3,
    _pqOrderHalf = 4,
    _pqOrderBytes = 5,
    _pqOrderDecimal = 6;

/// How Arrow values become physical values.
enum _PqConvert {
  copy, // Same bytes, same width.
  boolean,
  signExtend, // Narrow signed integers to INT32.
  zeroExtend, // Unsigned integers to a wider physical type.
  date64,
  scale, // Multiply or divide temporal values by [_PqLeaf.factor].
  int96,
  decimalBytes, // Big-endian FIXED_LEN_BYTE_ARRAY.
  decimalInteger, // Low bytes of a decimal as INT32 or INT64.
  binary,
  none, // Null type: never a value.
}

/// A field in the Parquet schema and how its Arrow values are written.
final class _PqWNode {
  _PqWNode(this.field, this.storage, this.optional, this.def, this.rep);

  final Field field;
  final DataType storage;
  final bool optional;

  /// Definition level of a non-null value of this node; for lists and maps
  /// that of an empty one, whose elements are at [def] + 1.
  final int def;

  /// Repetition level of the elements of a list or map, else of the node.
  final int rep;
  List<_PqWNode> children = const [];
  _PqLeaf? leaf;
}

/// A leaf column.
final class _PqLeaf {
  _PqLeaf(this.index, this.parts, this.def, this.rep);
  final int index;
  final List<String> parts;
  final int def;
  final int rep;
  late int physical;
  int width = 0;
  _PqConvert convert = _PqConvert.copy;

  /// Bytes per source value.
  int sourceWidth = 0;

  /// Signed factor for [_PqConvert.scale]: positive multiplies, negative
  /// divides.
  int factor = 1;
  DataType? sourceType;
  String targetType = '';
  int order = _pqOrderNone;
  bool signedOrder = false;

  String get path => parts.join('.');
}

/// Options of [writeTable] and [ParquetWriter], checked as PyArrow does.
final class _PqOptions {
  _PqOptions({
    required String version,
    required Object useDictionary,
    required Object compression,
    required Object writeStatistics,
    required this.int96,
    required this.coerceTimestamps,
    required this.allowTruncatedTimestamps,
    required int? dataPageSize,
    required Object? compressionLevel,
    required Object useByteStreamSplit,
    required Object? columnEncoding,
    required String dataPageVersion,
    required this.compliantNested,
    required int? writeBatchSize,
    required int? dictionaryPagesizeLimit,
    required this.storeSchema,
    required Object writePageIndex,
    required this.writePageChecksum,
    required this.sortingColumns,
    required this.decimalAsInteger,
    required this.timeAdjustedToUtc,
    required int? maxRowsPerPage,
    required Map<String, Object>? bloomFilterOptions,
  }) : version = switch (version) {
         '1.0' || '2.4' || '2.6' => version,
         _ => throw ArgumentError(
           'Unsupported Parquet format version: $version',
         ),
       },
       pageV2 = switch (dataPageVersion) {
         '1.0' => false,
         '2.0' => true,
         _ => throw ArgumentError(
           'Unsupported Parquet data page version: $dataPageVersion',
         ),
       },
       dataPageSize = dataPageSize ?? 1024 * 1024,
       writeBatchSize = writeBatchSize ?? 1024,
       dictionaryLimit = dictionaryPagesizeLimit ?? 1024 * 1024,
       maxRowsPerPage = maxRowsPerPage ?? 20000,
       _dictionary = useDictionary,
       _statistics = writeStatistics,
       _pageIndex = writePageIndex,
       _byteStreamSplit = useByteStreamSplit,
       _compression = compression,
       _level = compressionLevel,
       _encoding = columnEncoding,
       _bloom = bloomFilterOptions {
    if (coerceTimestamps != null &&
        coerceTimestamps != 'ms' &&
        coerceTimestamps != 'us') {
      throw ArgumentError(
        'Invalid value for coerce_timestamps: $coerceTimestamps',
      );
    }
    if (_encoding != null) {
      if (_dictionary != false) {
        throw ArgumentError(
          "To use 'column_encoding' set 'use_dictionary' to False",
        );
      }
      if (_byteStreamSplit != false) {
        throw ArgumentError(
          "'use_byte_stream_split' cannot be passedtogether with "
          "'column_encoding'",
        );
      }
      for (final name in switch (_encoding) {
        final String one => [one],
        final Map<String, String> all => all.values,
        _ => throw ArrowTypeError(
          'column_encoding must be a String or a Map<String, String>',
        ),
      }) {
        if (name == 'RLE_DICTIONARY' || name == 'PLAIN_DICTIONARY') {
          throw ArgumentError("'$name' is already used by default.");
        }
        if (!_pqEncodingIds.containsKey(name)) {
          throw ArgumentError("Unsupported column encoding: '$name'");
        }
      }
    }
    for (final name in switch (_compression) {
      final String one => [one],
      final Map<String, String> all => all.values,
      _ => throw ArrowTypeError(
        'compression must be a String or a Map<String, String>',
      ),
    }) {
      _pqCodecId(name);
    }
    for (final MapEntry(:key, :value) in (_bloom ?? const {}).entries) {
      final options = switch (value) {
        true => const <Object?, Object?>{},
        final Map<Object?, Object?> map => map,
        _ => throw ArrowTypeError(
          'Bloom filter options for $key must be a bool or a map',
        ),
      };
      final ndv = options['ndv'] ?? 1048576;
      final fpp = options['fpp'] ?? 0.05;
      if (ndv is! int || ndv <= 0) {
        throw ArgumentError("'ndv' for column '$key' must be > 0, got $ndv");
      }
      if (fpp is! num || fpp <= 0 || fpp >= 1) {
        throw ArgumentError(
          "'fpp' for column '$key' must be in (0.0, 1.0), got $fpp",
        );
      }
    }
  }

  final String version;
  final bool pageV2;
  final bool? int96;
  final String? coerceTimestamps;
  final bool allowTruncatedTimestamps;
  final int dataPageSize;
  final int writeBatchSize;
  final int dictionaryLimit;
  final int maxRowsPerPage;
  final bool compliantNested;
  final bool storeSchema;
  final bool writePageChecksum;
  final List<SortingColumn>? sortingColumns;
  final bool decimalAsInteger;
  final bool timeAdjustedToUtc;
  final Object _dictionary;
  final Object _statistics;
  final Object _pageIndex;
  final Object _byteStreamSplit;
  final Object _compression;
  final Object? _level;
  final Object? _encoding;
  final Map<String, Object>? _bloom;

  /// Whether [option], a bool or a list of column paths, holds for [path].
  static bool _flag(Object option, String path, String name) =>
      switch (option) {
        final bool all => all,
        final Iterable<Object?> paths => paths.contains(path),
        final String one => one == path,
        _ => throw ArrowTypeError('$name must be a bool or a list of columns'),
      };

  bool dictionary(String path) => _flag(_dictionary, path, 'use_dictionary');
  bool statistics(String path) => _flag(_statistics, path, 'write_statistics');
  bool pageIndex(String path) => _flag(_pageIndex, path, 'write_page_index');
  bool byteStreamSplit(String path) =>
      _flag(_byteStreamSplit, path, 'use_byte_stream_split');

  String compression(String path) => switch (_compression) {
    final String one => one,
    final Map<String, String> all => all[path] ?? 'snappy',
    _ => 'snappy',
  };

  int? level(String path) => switch (_level) {
    null => null,
    final int one => one,
    final Map<String, int> all => all[path],
    _ => throw ArrowTypeError('compression_level must be an int or a map'),
  };

  String? encoding(String path) => switch (_encoding) {
    final String one => one,
    final Map<String, String> all => all[path],
    _ => null,
  };

  (int, double)? bloom(String path) {
    final value = _bloom?[path];
    if (value == null || value == false) return null;
    final options = value is Map<Object?, Object?> ? value : const {};
    return (
      (options['ndv'] ?? 1048576) as int,
      ((options['fpp'] ?? 0.05) as num).toDouble(),
    );
  }
}

const _pqEncodingIds = {
  'PLAIN': 0,
  'BYTE_STREAM_SPLIT': 9,
  'DELTA_BINARY_PACKED': 5,
  'DELTA_LENGTH_BYTE_ARRAY': 6,
  'DELTA_BYTE_ARRAY': 7,
  'RLE': 3,
};

/// The Parquet codec id of [name], as `ParquetWriter` accepts it.
int _pqCodecId(String name) => switch (name.toUpperCase()) {
  'NONE' || 'UNCOMPRESSED' => 0,
  'SNAPPY' => 1,
  'GZIP' => 2,
  'LZO' => 3,
  'BROTLI' => 4,
  'LZ4' || 'LZ4_RAW' => 7,
  'ZSTD' => 6,
  _ => throw ArgumentError('Unsupported compression: $name'),
};

/// The sort order of a row group, as PyArrow's `parquet.SortingColumn`.
final class SortingColumn {
  /// Column [columnIndex] (a leaf index) sorted [descending] or not, with
  /// nulls first or last.
  const SortingColumn(
    this.columnIndex, {
    this.descending = false,
    this.nullsFirst = false,
  });

  final int columnIndex;
  final bool descending;
  final bool nullsFirst;

  @override
  bool operator ==(Object other) =>
      other is SortingColumn &&
      other.columnIndex == columnIndex &&
      other.descending == descending &&
      other.nullsFirst == nullsFirst;

  @override
  int get hashCode => Object.hash(columnIndex, descending, nullsFirst);

  @override
  String toString() =>
      'SortingColumn(column_index=$columnIndex, descending=$descending, '
      'nulls_first=$nullsFirst)';
}

// -------------------------------------------------------------- schema --

/// The Parquet schema of an Arrow schema: its elements and the write tree.
final class _PqWSchema {
  _PqWSchema(this.schema, this.options) {
    for (final field in schema.fields) {
      roots.add(_node(field, 0, 0, [], false));
    }
    elements.insert(0, {4: _tstr('schema'), 5: _ti32(schema.length)});
  }

  final Schema schema;
  final _PqOptions options;
  final List<Map<int, _TValue?>> elements = [];
  final List<_PqWNode> roots = [];
  final List<_PqLeaf> leaves = [];

  static _TValue? _fieldId(Field field) {
    final id = field.metadata?[utf8.encode(_pqFieldIdKey)];
    if (id == null) return null;
    final value = int.tryParse(utf8.decode(id, allowMalformed: true));
    return value == null ? null : _ti32(value);
  }

  _PqWNode _node(
    Field field,
    int def,
    int rep,
    List<String> parents,
    bool repeatedElement,
  ) {
    final storage = _ipcUnwrapExtensions(field.type);
    final optional = field.nullable || storage is NullType;
    final level = def + (optional ? 1 : 0);
    final parts = [...parents, field.name];
    final element = <int, _TValue?>{
      3: _ti32(optional ? _pqOptional : _pqRequired),
      4: _tstr(field.name),
      9: _fieldId(field),
    };
    elements.add(element);
    switch (storage) {
      case StructType(:final fields):
        if (fields.isEmpty) {
          throw ArrowNotImplementedError(
            "Cannot write struct type '${field.name}' with no child field to "
            'Parquet. Consider adding a dummy child field.',
          );
        }
        element[5] = _ti32(fields.length);
        final node = _PqWNode(field, storage, optional, level, rep);
        node.children = [
          for (final child in fields) _node(child, level, rep, parts, false),
        ];
        return node;
      case ListType(:final valueField) || FixedSizeListType(:final valueField):
        element
          ..[5] = _ti32(1)
          ..[6] = _ti32(3)
          ..[10] = _tstruct({3: _tstruct({})});
        elements.add({3: _ti32(_pqRepeated), 4: _tstr('list'), 5: _ti32(1)});
        final node = _PqWNode(field, storage, optional, level, rep + 1);
        final name = options.compliantNested ? 'element' : valueField.name;
        node.children = [
          _node(valueField.withName(name), level + 1, rep + 1, [
            ...parts,
            'list',
          ], true),
        ];
        return node;
      case MapType(:final keyField, :final valueField):
        element
          ..[5] = _ti32(1)
          ..[6] = _ti32(1)
          ..[10] = _tstruct({2: _tstruct({})});
        elements.add({
          3: _ti32(_pqRepeated),
          4: _tstr('key_value'),
          5: _ti32(2),
        });
        final node = _PqWNode(field, storage, optional, level, rep + 1);
        final inner = [...parts, 'key_value'];
        node.children = [
          _node(keyField.withNullable(false), level + 1, rep + 1, inner, true),
          _node(valueField, level + 1, rep + 1, inner, true),
        ];
        return node;
      default:
        final node = _PqWNode(field, storage, optional, level, rep);
        final leaf = _PqLeaf(leaves.length, parts, level, rep);
        _leafType(field, storage, leaf, element);
        node.leaf = leaf;
        leaves.add(leaf);
        return node;
    }
  }

  void _leafType(
    Field field,
    DataType storage,
    _PqLeaf leaf,
    Map<int, _TValue?> element,
  ) {
    var type = storage;
    if (type is DictionaryType) {
      type = _ipcUnwrapExtensions(type.valueType);
      if (type is StructType ||
          type is ListType ||
          type is FixedSizeListType ||
          type is MapType ||
          type is DictionaryType) {
        throw ArrowNotImplementedError(
          'Writing DictionaryArray with nested dictionary type not yet '
          'supported',
        );
      }
    }
    leaf.sourceType = type;
    final extension = field.type is ExtensionType
        ? (field.type as ExtensionType).extensionName
        : null;
    void set(
      int physical,
      int order, {
      int width = 0,
      _PqConvert convert = _PqConvert.copy,
      int? converted,
      _TValue? logical,
    }) {
      leaf
        ..physical = physical
        ..width = width
        ..order = order
        ..convert = convert;
      element[1] = _ti32(physical);
      if (physical == _pqFixed) element[2] = _ti32(width);
      if (converted != null) element[6] = _ti32(converted);
      if (logical != null) element[10] = logical;
    }

    _TValue intType(int bits, bool signed) => _tstruct({
      10: _tstruct({1: _TValue(_tI8, bits), 2: _tbool(signed)}),
    });
    _TValue unit(TimeUnit unit) => _tstruct({
      switch (unit) {
        TimeUnit.millisecond => 1,
        TimeUnit.microsecond => 2,
        _ => 3,
      }: _tstruct(
        {},
      ),
    });

    switch (type) {
      case NullType():
        set(
          _pqInt32,
          _pqOrderNone,
          convert: _PqConvert.none,
          logical: _tstruct({11: _tstruct({})}),
        );
      case BooleanType():
        set(_pqBoolean, _pqOrderSigned, convert: _PqConvert.boolean);
      case IntegerType(:final bitWidth, :final signed):
        leaf.sourceWidth = bitWidth ~/ 8;
        if (bitWidth == 64) {
          set(
            _pqInt64,
            signed ? _pqOrderSigned : _pqOrderUnsigned,
            converted: signed ? null : 14,
            logical: signed ? null : intType(64, false),
          );
        } else if (bitWidth == 32 && signed) {
          set(_pqInt32, _pqOrderSigned);
        } else if (bitWidth == 32 && options.version == '1.0') {
          set(_pqInt64, _pqOrderSigned, convert: _PqConvert.zeroExtend);
        } else if (bitWidth == 32) {
          set(
            _pqInt32,
            _pqOrderUnsigned,
            converted: 13,
            logical: intType(32, false),
          );
        } else {
          set(
            _pqInt32,
            signed ? _pqOrderSigned : _pqOrderUnsigned,
            convert: signed ? _PqConvert.signExtend : _PqConvert.zeroExtend,
            converted: (signed ? 15 : 11) + (bitWidth == 16 ? 1 : 0),
            logical: intType(bitWidth, signed),
          );
        }
      case FloatingType(:final bitWidth):
        leaf.sourceWidth = bitWidth ~/ 8;
        if (bitWidth == 16) {
          set(
            _pqFixed,
            _pqOrderHalf,
            width: 2,
            logical: _tstruct({15: _tstruct({})}),
          );
        } else {
          set(bitWidth == 32 ? _pqFloat : _pqDouble, _pqOrderFloat);
        }
      case DecimalType(:final precision, :final scale, :final bitWidth):
        leaf.sourceWidth = bitWidth ~/ 8;
        final logical = _tstruct({
          5: _tstruct({1: _ti32(scale), 2: _ti32(precision)}),
        });
        element
          ..[7] = _ti32(scale)
          ..[8] = _ti32(precision);
        if (options.decimalAsInteger && precision <= 18) {
          set(
            precision <= 9 ? _pqInt32 : _pqInt64,
            _pqOrderSigned,
            convert: _PqConvert.decimalInteger,
            converted: 5,
            logical: logical,
          );
        } else {
          var bytes = 1;
          while (BigInt.two.pow(8 * bytes - 1) - BigInt.one <
              BigInt.from(10).pow(precision) - BigInt.one) {
            bytes++;
          }
          set(
            _pqFixed,
            _pqOrderDecimal,
            width: bytes,
            convert: _PqConvert.decimalBytes,
            converted: 5,
            logical: logical,
          );
        }
      case Utf8Type():
        final json = extension == 'arrow.json';
        set(
          _pqByteArray,
          _pqOrderBytes,
          convert: _PqConvert.binary,
          converted: json ? 19 : 0,
          logical: _tstruct({(json ? 12 : 1): _tstruct({})}),
        );
      case BinaryType():
        set(_pqByteArray, _pqOrderBytes, convert: _PqConvert.binary);
      case FixedSizeBinaryType(:final byteWidth):
        leaf.sourceWidth = byteWidth;
        final uuid = extension == 'arrow.uuid' && byteWidth == 16;
        set(
          _pqFixed,
          _pqOrderBytes,
          width: byteWidth,
          logical: uuid ? _tstruct({14: _tstruct({})}) : null,
        );
      case DateType(unit: final dateUnit):
        leaf.sourceWidth = dateUnit == DateUnit.day ? 4 : 8;
        set(
          _pqInt32,
          _pqOrderSigned,
          convert: dateUnit == DateUnit.day
              ? _PqConvert.copy
              : _PqConvert.date64,
          converted: 6,
          logical: _tstruct({6: _tstruct({})}),
        );
      case TimeType(unit: final timeUnit):
        final adjusted = options.timeAdjustedToUtc;
        final target = timeUnit == TimeUnit.second
            ? TimeUnit.millisecond
            : timeUnit;
        leaf
          ..sourceWidth = _byteWidth(type)
          ..factor = timeUnit == TimeUnit.second ? 1000 : 1;
        final millis = target == TimeUnit.millisecond;
        set(
          millis ? _pqInt32 : _pqInt64,
          _pqOrderSigned,
          convert: leaf.factor == 1 ? _PqConvert.copy : _PqConvert.scale,
          converted: !adjusted || target == TimeUnit.nanosecond
              ? null
              : (millis ? 7 : 8),
          logical: _tstruct({
            7: _tstruct({1: _tbool(adjusted), 2: unit(target)}),
          }),
        );
      case TimestampType(unit: final timeUnit, :final timeZone):
        leaf.sourceWidth = 8;
        if (options.int96 ?? false) {
          leaf.factor = _pqUnitFactor(timeUnit, TimeUnit.nanosecond);
          set(_pqInt96, _pqOrderNone, width: 12, convert: _PqConvert.int96);
          return;
        }
        final target = switch (options.coerceTimestamps) {
          'ms' => TimeUnit.millisecond,
          'us' => TimeUnit.microsecond,
          _ when timeUnit == TimeUnit.second => TimeUnit.millisecond,
          _ when timeUnit == TimeUnit.nanosecond && options.version != '2.6' =>
            TimeUnit.microsecond,
          _ => timeUnit,
        };
        leaf
          ..factor = _pqUnitFactor(timeUnit, target)
          ..targetType = TimestampType(target, timeZone: timeZone).toString();
        set(
          _pqInt64,
          _pqOrderSigned,
          convert: leaf.factor == 1 ? _PqConvert.copy : _PqConvert.scale,
          converted: switch (target) {
            TimeUnit.millisecond => 9,
            TimeUnit.microsecond => 10,
            _ => null,
          },
          logical: _tstruct({
            8: _tstruct({
              1: _tbool(timeZone != null && timeZone.isNotEmpty),
              2: unit(target),
            }),
          }),
        );
      case DurationType():
        leaf.sourceWidth = 8;
        set(_pqInt64, _pqOrderSigned);
      default:
        throw ArrowNotImplementedError(
          'Unhandled type for Arrow to Parquet schema conversion: '
          '${field.type}',
        );
    }
    leaf.signedOrder = switch (leaf.order) {
      _pqOrderSigned ||
      _pqOrderFloat ||
      _pqOrderHalf ||
      _pqOrderDecimal => true,
      _ => false,
    };
  }
}

/// The factor from [from] to [to]: positive multiplies, negative divides.
int _pqUnitFactor(TimeUnit from, TimeUnit to) {
  final diff = to.index - from.index;
  var factor = 1;
  for (var i = 0; i < diff.abs(); i++) {
    factor *= 1000;
  }
  return diff < 0 ? -factor : factor;
}

// -------------------------------------------------------------- levels --

/// Level entries pushed down a path. A present entry has `pos[i] >= 0`, a
/// logical index into the current array; an absent one has its definition
/// level in `def[i]`.
final class _PqEntries {
  _PqEntries(this.pos, this.def, this.rep);
  final Int64List pos;
  final Int32List def;
  final Int32List? rep;
  int get length => pos.length;

  _PqEntries copy() => _PqEntries(
    Int64List.fromList(pos),
    Int32List.fromList(def),
    rep == null ? null : Int32List.fromList(rep!),
  );
}

/// The levels of a leaf and the physical indices of its present values in
/// [array] (a dictionary's values for dictionary arrays).
typedef _PqLeafLevels = ({
  Int32List? def,
  Int32List? rep,
  Int64List present,
  Array? array,
  bool dictionary,
});

void _pqLevels(
  _PqWNode node,
  Array array,
  _PqEntries entries,
  Map<int, _PqLeafLevels> out,
) {
  final storage = node.storage;
  final pos = entries.pos;
  final def = entries.def;
  final offset = array.offset;
  // Nulls of this node.
  if (storage is NullType) {
    for (var i = 0; i < pos.length; i++) {
      if (pos[i] >= 0) {
        pos[i] = -1;
        def[i] = node.def - 1;
      }
    }
  } else if (array._physicalBuffers.isNotEmpty) {
    final bits = array._physicalBuffers[0];
    if (bits != null) {
      final level = node.optional ? node.def - 1 : node.def;
      for (var i = 0; i < pos.length; i++) {
        final p = pos[i];
        if (p < 0) continue;
        final at = offset + p;
        if (bits[at >> 3] & (1 << (at & 7)) == 0) {
          if (!node.optional) {
            throw ArrowInvalid(
              'Null value in non-nullable field ${node.field.name}',
            );
          }
          pos[i] = -1;
          def[i] = level;
        }
      }
    }
  }
  if (node.leaf case final leaf?) {
    out[leaf.index] = _pqLeafOutput(leaf, storage, array, entries);
    return;
  }
  switch (storage) {
    case StructType():
      for (final (c, child) in node.children.indexed) {
        final copy = c == node.children.length - 1 ? entries : entries.copy();
        // Struct children share the parent's slots.
        for (var i = 0; i < copy.length; i++) {
          if (copy.pos[i] >= 0) copy.pos[i] += offset;
        }
        _pqLevels(child, array.children[c], copy, out);
      }
    default:
      final expanded = _pqExpand(node, storage, array, entries);
      if (storage is MapType) {
        final struct = array.children.single;
        for (final (c, child) in node.children.indexed) {
          final copy = c == 1 ? expanded : expanded.copy();
          for (var i = 0; i < copy.length; i++) {
            if (copy.pos[i] >= 0) copy.pos[i] += struct.offset;
          }
          _pqLevels(child, struct.children[c], copy, out);
        }
      } else {
        _pqLevels(node.children.single, array.children.single, expanded, out);
      }
  }
}

/// Replaces each present list by its elements.
_PqEntries _pqExpand(
  _PqWNode node,
  DataType storage,
  Array array,
  _PqEntries entries,
) {
  final offset = array.offset;
  final pos = entries.pos;
  final n = pos.length;
  if (n == 0) return entries;
  final starts = Int64List(n);
  final ends = Int64List(n);
  final buffers = array._physicalBuffers;
  final data = buffers.length > 1 && buffers[1] != null
      ? ByteData.sublistView(buffers[1]!)
      : null;
  final wide = _offsetSize(storage) == 8;
  final view = storage is ListType && storage.view;
  final size = storage is FixedSizeListType ? storage.size : 0;
  final sizes = view ? ByteData.sublistView(buffers[2]!) : null;
  int read(ByteData d, int i) => wide
      ? d.getInt64(i * 8, Endian.little)
      : d.getInt32(i * 4, Endian.little);
  var total = 0;
  for (var i = 0; i < n; i++) {
    final p = pos[i];
    if (p < 0) {
      total++;
      continue;
    }
    final at = offset + p;
    final int start, end;
    if (storage is FixedSizeListType) {
      start = at * size;
      end = start + size;
    } else if (view) {
      start = read(data!, at);
      end = start + read(sizes!, at);
    } else {
      start = read(data!, at);
      end = read(data, at + 1);
    }
    starts[i] = start;
    ends[i] = end;
    total += end > start ? end - start : 1;
  }
  final outPos = Int64List(total);
  final outDef = Int32List(total);
  final outRep = Int32List(total);
  final rep = entries.rep;
  var k = 0;
  for (var i = 0; i < n; i++) {
    final r = rep == null ? 0 : rep[i];
    final p = pos[i];
    if (p < 0 || ends[i] <= starts[i]) {
      outPos[k] = -1;
      outDef[k] = p < 0 ? entries.def[i] : node.def;
      outRep[k++] = r;
      continue;
    }
    for (var e = starts[i]; e < ends[i]; e++) {
      outPos[k] = e;
      outRep[k++] = e == starts[i] ? r : node.rep;
    }
  }
  return _PqEntries(outPos, outDef, outRep);
}

_PqLeafLevels _pqLeafOutput(
  _PqLeaf leaf,
  DataType storage,
  Array array,
  _PqEntries entries,
) {
  final n = entries.length;
  final pos = entries.pos;
  var present = 0;
  for (var i = 0; i < n; i++) {
    if (pos[i] >= 0) present++;
  }
  Int32List? def;
  if (leaf.def > 0) {
    def = entries.def;
    for (var i = 0; i < n; i++) {
      if (pos[i] >= 0) def[i] = leaf.def;
    }
  }
  final indices = Int64List(present);
  var k = 0;
  Array? source = array;
  if (storage is DictionaryType && present > 0) {
    final width = (storage.indexType as IntegerType).bitWidth ~/ 8;
    final data = ByteData.sublistView(array._physicalBuffers[1]!);
    final dictionary = array.dictionary!;
    source = dictionary;
    for (var i = 0; i < n; i++) {
      final p = pos[i];
      if (p < 0) continue;
      final at = array.offset + p;
      final index = switch (width) {
        1 => data.getInt8(at),
        2 => data.getInt16(at * 2, Endian.little),
        4 => data.getInt32(at * 4, Endian.little),
        _ => data.getInt64(at * 8, Endian.little),
      };
      indices[k++] = dictionary.offset + index;
    }
    if (!(storage.indexType as IntegerType).signed) {
      for (var i = 0; i < present; i++) {
        indices[i] &= (1 << (width * 8)) - 1;
      }
    }
  } else {
    for (var i = 0; i < n; i++) {
      final p = pos[i];
      if (p >= 0) indices[k++] = array.offset + p;
    }
  }
  if (storage is DictionaryType) source = array.dictionary;
  if (storage is NullType) source = null;
  return (
    def: def,
    rep: leaf.rep > 0 ? entries.rep : null,
    present: indices,
    array: source,
    dictionary: storage is DictionaryType,
  );
}

/// The leaf values at physical [indices] of [array] as physical values.
_PqData _pqGather(
  _PqLeaf leaf,
  Array? array,
  Int64List indices,
  _PqOptions options,
) {
  final n = indices.length;
  if (leaf.physical == _pqByteArray && (n == 0 || array == null)) {
    return _PqData.binary(Uint8List(0), Int64List(0), Int64List(0));
  }
  if (n == 0 || leaf.convert == _PqConvert.none || array == null) {
    return _PqData.fixed(
      leaf.physical,
      math.max(leaf.width, 4),
      Uint8List(0),
      0,
    );
  }
  var source = array;
  if (_isView(_ipcUnwrapExtensions(source.type))) {
    // Views are written as plain byte arrays: read the bytes of each view.
    final starts = Int64List(n), ends = Int64List(n);
    final values = <Uint8List>[];
    var size = 0;
    for (var i = 0; i < n; i++) {
      final value = _viewBytes(source, indices[i]);
      values.add(value);
      starts[i] = size;
      size += value.length;
      ends[i] = size;
    }
    final bytes = Uint8List(size);
    for (var i = 0; i < n; i++) {
      bytes.setRange(starts[i], ends[i], values[i]);
    }
    return _PqData.binary(bytes, starts, ends);
  }
  final buffers = source._physicalBuffers;
  switch (leaf.convert) {
    case _PqConvert.binary:
      final wide = _offsetSize(_ipcUnwrapExtensions(source.type)) == 8;
      final offsets = ByteData.sublistView(buffers[1]!);
      final starts = Int64List(n), ends = Int64List(n);
      for (var i = 0; i < n; i++) {
        final at = indices[i];
        if (wide) {
          starts[i] = offsets.getInt64(at * 8, Endian.little);
          ends[i] = offsets.getInt64(at * 8 + 8, Endian.little);
        } else {
          starts[i] = offsets.getInt32(at * 4, Endian.little);
          ends[i] = offsets.getInt32(at * 4 + 4, Endian.little);
        }
      }
      return _PqData.binary(buffers[2] ?? Uint8List(0), starts, ends);
    case _PqConvert.boolean:
      final bits = buffers[1]!;
      final out = Uint8List(n);
      for (var i = 0; i < n; i++) {
        final at = indices[i];
        out[i] = (bits[at >> 3] >> (at & 7)) & 1;
      }
      return _PqData.fixed(_pqBoolean, 1, out, n);
    default:
  }
  final width = switch (leaf.physical) {
    _pqInt32 || _pqFloat => 4,
    _pqInt64 || _pqDouble => 8,
    _ => leaf.width,
  };
  final from = buffers[1]!;
  final out = Uint8List(n * width);
  final sw = leaf.sourceWidth;
  if (leaf.convert == _PqConvert.copy && sw == width) {
    // Contiguous runs copy at once; one run is a view.
    if (indices[n - 1] - indices[0] == n - 1) {
      var run = true;
      for (var k = 1; k < n && run; k++) {
        run = indices[k] == indices[k - 1] + 1;
      }
      if (run) {
        return _PqData.fixed(
          leaf.physical,
          width,
          Uint8List.sublistView(
            from,
            indices[0] * width,
            (indices[0] + n) * width,
          ),
          n,
        );
      }
    }
    var i = 0;
    while (i < n) {
      var j = i + 1;
      while (j < n && indices[j] == indices[j - 1] + 1) {
        j++;
      }
      out.setRange(i * width, j * width, from, indices[i] * width);
      i = j;
    }
    return _PqData.fixed(leaf.physical, width, out, n);
  }
  final input = ByteData.sublistView(from);
  final output = ByteData.sublistView(out);
  int signed(int at) => switch (sw) {
    1 => input.getInt8(at),
    2 => input.getInt16(at * 2, Endian.little),
    4 => input.getInt32(at * 4, Endian.little),
    _ => input.getInt64(at * 8, Endian.little),
  };
  void put(int i, int value) => width == 4
      ? output.setInt32(i * 4, value.toSigned(32), Endian.little)
      : output.setInt64(i * 8, value, Endian.little);
  switch (leaf.convert) {
    case _PqConvert.signExtend:
      for (var i = 0; i < n; i++) {
        put(i, signed(indices[i]));
      }
    case _PqConvert.zeroExtend:
      final mask = (1 << (sw * 8)) - 1;
      for (var i = 0; i < n; i++) {
        put(i, signed(indices[i]) & mask);
      }
    case _PqConvert.date64:
      for (var i = 0; i < n; i++) {
        put(i, signed(indices[i]) ~/ 86400000);
      }
    case _PqConvert.decimalInteger:
      for (var i = 0; i < n; i++) {
        out.setRange(i * width, (i + 1) * width, from, indices[i] * sw);
      }
    case _PqConvert.decimalBytes:
      for (var i = 0; i < n; i++) {
        final base = indices[i] * sw;
        for (var k = 0; k < width; k++) {
          out[i * width + k] = from[base + width - 1 - k];
        }
      }
    case _PqConvert.scale:
      final factor = leaf.factor;
      for (var i = 0; i < n; i++) {
        final value = signed(indices[i]);
        if (factor > 0) {
          put(i, value * factor);
        } else {
          if (value % -factor != 0 && !options.allowTruncatedTimestamps ||
              value % -factor != 0 && options.coerceTimestamps == null) {
            throw ArrowInvalid(
              'Casting from ${leaf.sourceType} to ${leaf.targetType} would '
              'lose data: $value',
            );
          }
          put(i, value ~/ -factor);
        }
      }
    case _PqConvert.int96:
      final factor = leaf.factor;
      const day = 86400000000000;
      for (var i = 0; i < n; i++) {
        final nanos = signed(indices[i]) * factor;
        final days = (nanos - nanos % day) ~/ day;
        output
          ..setInt64(i * 12, nanos - days * day, Endian.little)
          ..setUint32(i * 12 + 8, days + 2440588, Endian.little);
      }
    default:
      throw StateError('Unexpected conversion ${leaf.convert}');
  }
  return _PqData.fixed(leaf.physical, width, out, n);
}

// -------------------------------------------------------------- column --

/// A dictionary of the distinct values of a column chunk.
final class _PqDictionary {
  _PqDictionary(this.data);

  /// Every value of [data], in order.
  _PqDictionary.all(this.data) : plainSize = data.plainSize(0, data.count) {
    entries.addAll(Iterable<int>.generate(data.count));
  }

  final _PqData data;

  /// Value index of each dictionary entry.
  final List<int> entries = [];
  Int32List _table = Int32List(1024)..fillRange(0, 1024, -1);
  int plainSize = 0;

  int _hash(int i) {
    if (data.isBinary) {
      final bytes = data.bytes!;
      var h = 0xcbf29ce484222325;
      for (var k = data.starts![i]; k < data.ends![i]; k++) {
        h = (h ^ bytes[k]) * 0x100000001b3;
      }
      return h ^ (h >>> 29);
    }
    final w = data.width;
    if (w == 8 || w == 4) {
      var h = w == 8
          ? _view.getInt64(i * 8, Endian.little)
          : _view.getInt32(i * 4, Endian.little);
      h *= -7046029288634856825;
      return h ^ (h >>> 32);
    }
    final bytes = data.fixed!;
    var h = 0xcbf29ce484222325;
    for (var k = i * w; k < (i + 1) * w; k++) {
      h = (h ^ bytes[k]) * 0x100000001b3;
    }
    return h ^ (h >>> 29);
  }

  late final ByteData _view = ByteData.sublistView(data.fixed!);

  bool _equal(int a, int b) {
    if (data.isBinary) {
      final bytes = data.bytes!;
      final sa = data.starts![a], sb = data.starts![b];
      final length = data.ends![a] - sa;
      if (data.ends![b] - sb != length) return false;
      for (var k = 0; k < length; k++) {
        if (bytes[sa + k] != bytes[sb + k]) return false;
      }
      return true;
    }
    final w = data.width;
    if (w == 8) {
      return _view.getInt64(a * 8, Endian.little) ==
          _view.getInt64(b * 8, Endian.little);
    }
    if (w == 4) {
      return _view.getInt32(a * 4, Endian.little) ==
          _view.getInt32(b * 4, Endian.little);
    }
    final bytes = data.fixed!;
    for (var k = 0; k < w; k++) {
      if (bytes[a * w + k] != bytes[b * w + k]) return false;
    }
    return true;
  }

  /// The dictionary index of value [i], adding it if new.
  int add(int i) {
    var mask = _table.length - 1;
    var slot = _hash(i) & mask;
    while (true) {
      final entry = _table[slot];
      if (entry < 0) break;
      if (_equal(entries[entry], i)) return entry;
      slot = (slot + 1) & mask;
    }
    final index = entries.length;
    entries.add(i);
    _table[slot] = index;
    plainSize += data.isBinary ? 4 + data.lengthOf(i) : data.width;
    if (entries.length * 2 > _table.length) {
      _table = Int32List(_table.length * 2)
        ..fillRange(0, _table.length * 2, -1);
      mask = _table.length - 1;
      for (var e = 0; e < entries.length; e++) {
        var s = _hash(entries[e]) & mask;
        while (_table[s] >= 0) {
          s = (s + 1) & mask;
        }
        _table[s] = e;
      }
    }
    return index;
  }

  void plain(_PqSink sink) {
    if (data.isBinary) {
      for (final i in entries) {
        sink
          ..int32(data.lengthOf(i))
          ..add(data.bytes!, data.starts![i], data.ends![i]);
      }
    } else {
      for (final i in entries) {
        sink.add(data.fixed!, i * data.width, (i + 1) * data.width);
      }
    }
  }
}

/// A written page: where it is in the chunk and what it holds.
typedef _PqPage = ({
  int offset,
  int size,
  int firstRow,
  int nulls,
  int values,
  int from,
  int to,
  int encoding,
});

/// An encoded column chunk, ready to be written at some file offset.
final class _PqChunk {
  _PqChunk(this.leaf);
  final _PqLeaf leaf;

  /// The bytes, in parts written one after another.
  final List<Uint8List> parts = [];
  int length = 0;

  void add(Uint8List part) {
    parts.add(part);
    length += part.length;
  }

  int uncompressed = 0;
  int? dictionaryOffset;
  int dataOffset = 0;
  final List<_PqPage> pages = [];
  final List<int> encodings = [];
  final Map<(int, int), int> encodingStats = {};
  late Map<int, _TValue?> metadata;
  Uint8List? bloom;
  Map<int, _TValue?>? columnIndex;
}

Uint8List _pqCompressPage(int codec, int? level, Uint8List bytes) {
  if (codec == 0) return bytes;
  final name = switch (codec) {
    1 => 'snappy',
    2 => 'gzip',
    6 => 'zstd',
    7 => 'lz4_raw',
    3 => throw ArrowNotImplementedError("Support for codec 'lzo' not built"),
    _ => throw ArrowNotImplementedError("Support for codec 'brotli' not built"),
  };
  return Codec(name, compressionLevel: level).compress(bytes).bytes;
}

/// Encodes the column chunk of [leaf].
_PqChunk _pqWriteChunk(
  _PqLeaf leaf,
  _PqLeafLevels levels,
  _PqData data,
  _PqOptions options, [
  _PqDictionary? arrowDictionary,
  Int32List? codes,
]) {
  final path = leaf.path;
  final chunk = _PqChunk(leaf);
  final codec = _pqCodecId(options.compression(path));
  final level = options.level(path);
  if (level != null && codec == 1) {
    throw ArrowInvalid(
      "Codec 'snappy' doesn't support setting a compression level.",
    );
  }
  final physical = leaf.physical;
  // The encoding of values outside the dictionary.
  var fallback = 0;
  final named = options.encoding(path);
  if (named != null) {
    fallback = _pqEncodingIds[named]!;
    final ok = switch (fallback) {
      5 => physical == _pqInt32 || physical == _pqInt64,
      6 => physical == _pqByteArray,
      7 => physical == _pqByteArray || physical == _pqFixed,
      9 => const {
        _pqFloat,
        _pqDouble,
        _pqInt32,
        _pqInt64,
        _pqFixed,
      }.contains(physical),
      3 => physical == _pqBoolean,
      _ => true,
    };
    if (!ok) {
      throw FormatException(switch (fallback) {
        5 => 'DELTA_BINARY_PACKED encoder only supports INT32 and INT64',
        6 => 'DELTA_LENGTH_BYTE_ARRAY only supports BYTE_ARRAY',
        7 =>
          'DELTA_BYTE_ARRAY only supports BYTE_ARRAY and '
              'FIXED_LEN_BYTE_ARRAY',
        9 =>
          'BYTE_STREAM_SPLIT only supports FLOAT, DOUBLE, INT32, INT64 '
              'and FIXED_LEN_BYTE_ARRAY',
        _ => 'RLE only supports BOOLEAN',
      });
    }
  } else if (options.byteStreamSplit(path) &&
      (!options.dictionary(path) ||
          const {
            _pqFloat,
            _pqDouble,
            _pqInt32,
            _pqInt64,
            _pqFixed,
          }.contains(physical))) {
    if (!const {
      _pqFloat,
      _pqDouble,
      _pqInt32,
      _pqInt64,
      _pqFixed,
    }.contains(physical)) {
      throw const FormatException(
        'BYTE_STREAM_SPLIT only supports FLOAT, DOUBLE, INT32, INT64 and '
        'FIXED_LEN_BYTE_ARRAY',
      );
    }
    fallback = 9;
  } else if (physical == _pqBoolean && options.pageV2) {
    fallback = 3;
  }
  final useDictionary =
      named == null && options.dictionary(path) && physical != _pqBoolean;
  final dictionaryEncoding = options.version == '1.0' ? 2 : 8;
  // An Arrow dictionary is written as it is, as Arrow C++ does.
  final arrow =
      useDictionary &&
      arrowDictionary != null &&
      arrowDictionary.plainSize < options.dictionaryLimit;
  final dictionary = arrow
      ? arrowDictionary
      : (useDictionary ? _PqDictionary(data) : null);
  final indices = arrow
      ? codes
      : (useDictionary ? Int32List(data.count) : null);

  final def = levels.def;
  final rep = levels.rep;
  final entries = def?.length ?? rep?.length ?? data.count;
  final statistics = options.statistics(path);
  final pageIndex = options.pageIndex(path);

  // Pages: batches of entries ending at row starts.
  var dictionaryValues = 0; // Values before the dictionary fell back.
  var fallen = false;
  var pageStart = 0, pageValues = 0, pageRows = 0, pagePlain = 0;
  var rowsBefore = 0;
  var entry = 0, value = 0;
  final levelWidth =
      (def == null ? 0 : _pqBitWidth(leaf.def)) +
      (rep == null ? 0 : _pqBitWidth(leaf.rep));
  void flush(int end, int valueEnd) {
    final count = end - pageStart;
    if (count == 0 && entries > 0) return;
    // A page of its own: its bytes are kept until the chunk is written.
    final page = _PqSink((count * levelWidth >> 3) + pagePlain + 64);
    final from = valueEnd - pageValues;
    final dictionaryPage = !fallen || from < dictionaryValues;
    final encoding = dictionary != null && dictionaryPage
        ? dictionaryEncoding
        : fallback;
    var nulls = 0;
    if (def != null) {
      for (var i = pageStart; i < end; i++) {
        if (def[i] < leaf.def) nulls++;
      }
    }
    var levelBytes = 0;
    var repBytes = 0;
    if (options.pageV2) {
      if (rep != null) {
        _pqHybridEncode(page, rep, pageStart, count, _pqBitWidth(leaf.rep));
      }
      repBytes = page.length;
      if (def != null) {
        _pqHybridEncode(page, def, pageStart, count, _pqBitWidth(leaf.def));
      }
      levelBytes = page.length;
    } else {
      if (rep != null) _pqLevelsV1(page, rep, pageStart, count, leaf.rep);
      if (def != null) _pqLevelsV1(page, def, pageStart, count, leaf.def);
    }
    final valuesAt = page.length;
    if (encoding == dictionaryEncoding) {
      final width = _pqBitWidth(math.max(0, dictionary!.entries.length - 1));
      page.byte(width);
      _pqHybridEncode(page, indices!, from, valueEnd - from, width);
    } else {
      data.encode(page, encoding, from, valueEnd);
    }
    final raw = page.take();
    final Uint8List body;
    final Map<int, _TValue?> header;
    if (options.pageV2) {
      final values = Uint8List.sublistView(raw, valuesAt);
      final compressed = _pqCompressPage(codec, level, values);
      body = Uint8List(levelBytes + compressed.length)
        ..setRange(0, levelBytes, raw)
        ..setRange(levelBytes, levelBytes + compressed.length, compressed);
      header = {
        1: _ti32(3),
        2: _ti32(raw.length),
        3: _ti32(body.length),
        8: _tstruct({
          1: _ti32(count),
          2: _ti32(nulls),
          3: _ti32(rep == null ? count : _pqRowsIn(rep, pageStart, end)),
          4: _ti32(encoding),
          5: _ti32(levelBytes - repBytes),
          6: _ti32(repBytes),
          7: _tbool(codec != 0),
        }),
      };
    } else {
      body = _pqCompressPage(codec, level, raw);
      header = {
        1: _ti32(0),
        2: _ti32(raw.length),
        3: _ti32(body.length),
        5: _tstruct({
          1: _ti32(count),
          2: _ti32(encoding),
          3: _ti32(3),
          4: _ti32(3),
        }),
      };
    }
    if (options.writePageChecksum) header[4] = _ti32(_pqCrc32(body));
    final at = chunk.length;
    final head = (_PqSink(64)..thrift(header)).take();
    chunk
      ..add(head)
      ..add(body);
    chunk.uncompressed += head.length + raw.length;
    if (chunk.pages.isEmpty) chunk.dataOffset = at;
    chunk.pages.add((
      offset: at,
      size: chunk.length - at,
      firstRow: rowsBefore,
      nulls: nulls,
      values: count,
      from: from,
      to: valueEnd,
      encoding: encoding,
    ));
    if (count > 0) {
      if (!chunk.encodings.contains(encoding)) chunk.encodings.add(encoding);
      chunk.encodingStats.update(
        (0, encoding),
        (n) => n + 1,
        ifAbsent: () => 1,
      );
    }
    rowsBefore += pageRows;
    pageStart = end;
    pageValues = 0;
    pagePlain = 0;
    pageRows = 0;
  }

  while (entry < entries) {
    // One batch.
    var end = math.min(entries, entry + options.writeBatchSize);
    var batchRows = 0;
    if (rep != null) {
      var i = entry;
      final limit = options.maxRowsPerPage - pageRows;
      while (i < entries && (i < end || rep[i] != 0)) {
        if (rep[i] == 0) {
          if (batchRows == limit) break;
          batchRows++;
        }
        i++;
      }
      end = i;
    } else {
      end = math.min(end, entry + options.maxRowsPerPage - pageRows);
      batchRows = end - entry;
    }
    var batchValues = 0;
    if (def == null) {
      batchValues = end - entry;
    } else {
      for (var i = entry; i < end; i++) {
        if (def[i] == leaf.def) batchValues++;
      }
    }
    if (dictionary != null && !fallen && !arrow) {
      for (var i = value; i < value + batchValues; i++) {
        indices![i] = dictionary.add(i);
      }
    }
    entry = end;
    pagePlain += data.plainSize(value, value + batchValues);
    value += batchValues;
    pageValues += batchValues;
    pageRows += batchRows;
    if (dictionary != null && !fallen) dictionaryValues = value;
    final valueSize = dictionary != null && !fallen
        ? (pageValues *
                      _pqBitWidth(math.max(0, dictionary.entries.length - 1)) +
                  7) >>
              3
        : pagePlain;
    final size = ((end - pageStart) * levelWidth + 7) ~/ 8 + valueSize;
    final fallsBack =
        dictionary != null &&
        !fallen &&
        !arrow &&
        dictionary.plainSize >= options.dictionaryLimit;
    if (size >= options.dataPageSize ||
        pageRows >= options.maxRowsPerPage ||
        fallsBack) {
      flush(end, value);
    }
    if (fallsBack) fallen = true;
  }
  flush(entries, value);
  if (chunk.pages.length > 1 && chunk.pages.last.values == 0) {
    chunk.pages.removeLast();
  }

  // The dictionary page goes first.
  if (dictionary != null) {
    final plain = _PqSink();
    dictionary.plain(plain);
    final raw = plain.take();
    final body = _pqCompressPage(codec, level, raw);
    final header = <int, _TValue?>{
      1: _ti32(2),
      2: _ti32(raw.length),
      3: _ti32(body.length),
      if (options.writePageChecksum) 4: _ti32(_pqCrc32(body)),
      7: _tstruct({
        1: _ti32(dictionary.entries.length),
        2: _ti32(options.version == '1.0' ? 2 : 0),
        3: _tbool(false),
      }),
    };
    final head = (_PqSink(64)..thrift(header)).take();
    final prefix = head.length + body.length;
    chunk
      ..parts.insertAll(0, [head, body])
      ..length += prefix;
    chunk
      ..uncompressed += head.length + raw.length
      ..dictionaryOffset = 0
      ..dataOffset += prefix;
    for (var i = 0; i < chunk.pages.length; i++) {
      final p = chunk.pages[i];
      chunk.pages[i] = (
        offset: p.offset + prefix,
        size: p.size,
        firstRow: p.firstRow,
        nulls: p.nulls,
        values: p.values,
        from: p.from,
        to: p.to,
        encoding: p.encoding,
      );
    }
    chunk.encodingStats[(2, options.version == '1.0' ? 2 : 0)] = 1;
  }
  final ordered = <int>[
    if (dictionary != null) options.version == '1.0' ? 2 : 0,
    3,
  ];
  for (final e in chunk.encodings) {
    if (!ordered.contains(e)) ordered.add(e);
  }
  chunk.encodings
    ..clear()
    ..addAll(ordered);

  // Statistics.
  var nulls = 0;
  if (def != null) {
    for (var i = 0; i < entries; i++) {
      if (def[i] < leaf.def) nulls++;
    }
  }
  final stats = statistics && entries > 0 && leaf.order != _pqOrderNone
      ? _pqStatistics(leaf, data, 0, data.count, nulls)
      : null;
  if (pageIndex && entries > 0 && statistics && leaf.order != _pqOrderNone) {
    chunk.columnIndex = _pqColumnIndex(leaf, data, chunk.pages);
  }
  final bloom = options.bloom(path);
  if (bloom != null) {
    final hashes = _pqHashes(data, 0, data.count);
    final filter = _PqBloom(math.min(bloom.$1, hashes.length), bloom.$2);
    hashes.forEach(filter.insert);
    final header = _PqSink()
      ..thrift({
        1: _ti32(filter.bytes.length),
        2: _tstruct({1: _tstruct({})}),
        3: _tstruct({1: _tstruct({})}),
        4: _tstruct({1: _tstruct({})}),
      })
      ..add(filter.bytes);
    chunk.bloom = header.take();
  }
  chunk.metadata = {
    1: _ti32(physical),
    2: _tlist(_tI32, chunk.encodings),
    3: _tlist(_tBinary, [for (final p in leaf.parts) utf8.encode(p)]),
    4: _ti32(codec),
    5: _ti64(entries),
    6: _ti64(chunk.uncompressed),
    7: _ti64(chunk.length),
    9: _ti64(chunk.dataOffset),
    if (chunk.dictionaryOffset != null) 11: _ti64(chunk.dictionaryOffset!),
    12: stats == null ? null : _tstruct(stats),
    13: _tlist(_tStruct, [
      for (final MapEntry(key: (type, encoding), value: count)
          in (chunk.encodingStats.entries.toList()
            ..sort((a, b) => b.key.$1.compareTo(a.key.$1))))
        {1: _ti32(type), 2: _ti32(encoding), 3: _ti32(count)},
    ]),
  };
  return chunk;
}

int _pqRowsIn(Int32List rep, int from, int to) {
  var rows = 0;
  for (var i = from; i < to; i++) {
    if (rep[i] == 0) rows++;
  }
  return rows;
}

// --------------------------------------------------------------- write --

/// The target of a writer: a file, a caller's sink, or memory.
final class _PqTarget {
  _PqTarget(Object? where)
    : _file = switch (where) {
        null => null,
        final String path => File(path).openSync(mode: FileMode.write),
        final File file => file.openSync(mode: FileMode.write),
        Sink<List<int>>() => null,
        _ => throw ArrowTypeError(
          'Expected a path, a File, a Sink<List<int>> or null, not '
          '${where.runtimeType}',
        ),
      },
      _sink = where is Sink<List<int>> ? where : null;

  final RandomAccessFile? _file;
  final Sink<List<int>>? _sink;
  final BytesBuilder _memory = BytesBuilder(copy: false);
  int position = 0;

  void add(Uint8List bytes) {
    if (_file case final file?) {
      file.writeFromSync(bytes);
    } else if (_sink case final sink?) {
      sink.add(bytes);
    } else {
      _memory.add(bytes);
    }
    position += bytes.length;
  }

  Uint8List? close() {
    if (_file case final file?) {
      file.closeSync();
      return null;
    }
    if (_sink != null) return null;
    return _memory.takeBytes();
  }
}

/// Writes Parquet files, as PyArrow's `parquet.ParquetWriter`.
///
/// [where] is a path, a `File`, a `Sink<List<int>>` that is left open, or null
/// to collect the file in memory and return it from [close]. Each [writeTable] or [writeBatch] call adds at
/// least one row group, written out before the call returns.
final class ParquetWriter {
  /// Opens a writer of tables with [schema]. The options are those of
  /// [writeTable].
  ParquetWriter(
    Object? where,
    Schema schema, {
    String version = '2.6',
    Object useDictionary = true,
    Object compression = 'snappy',
    Object writeStatistics = true,
    bool? useDeprecatedInt96Timestamps,
    String? coerceTimestamps,
    bool allowTruncatedTimestamps = false,
    int? dataPageSize,
    Object? compressionLevel,
    Object useByteStreamSplit = false,
    Object? columnEncoding,
    String dataPageVersion = '1.0',
    bool useCompliantNestedType = true,
    int? writeBatchSize,
    int? dictionaryPagesizeLimit,
    bool storeSchema = true,
    Object writePageIndex = false,
    bool writePageChecksum = false,
    List<SortingColumn>? sortingColumns,
    bool storeDecimalAsInteger = false,
    bool writeTimeAdjustedToUtc = false,
    int? maxRowsPerPage,
    Map<String, Object>? bloomFilterOptions,
  }) : this._(
         where,
         schema,
         _PqOptions(
           version: version,
           useDictionary: useDictionary,
           compression: compression,
           writeStatistics: writeStatistics,
           int96: useDeprecatedInt96Timestamps,
           coerceTimestamps: coerceTimestamps,
           allowTruncatedTimestamps: allowTruncatedTimestamps,
           dataPageSize: dataPageSize,
           compressionLevel: compressionLevel,
           useByteStreamSplit: useByteStreamSplit,
           columnEncoding: columnEncoding,
           dataPageVersion: dataPageVersion,
           compliantNested: useCompliantNestedType,
           writeBatchSize: writeBatchSize,
           dictionaryPagesizeLimit: dictionaryPagesizeLimit,
           storeSchema: storeSchema,
           writePageIndex: writePageIndex,
           writePageChecksum: writePageChecksum,
           sortingColumns: sortingColumns,
           decimalAsInteger: storeDecimalAsInteger,
           timeAdjustedToUtc: writeTimeAdjustedToUtc,
           maxRowsPerPage: maxRowsPerPage,
           bloomFilterOptions: bloomFilterOptions,
         ),
       );

  ParquetWriter._(Object? where, this.schema, this._options)
    : _schema = _PqWSchema(schema, _options),
      _target = _PqTarget(where) {
    _target.add(ascii.encode('PAR1'));
  }

  /// The schema of every table written.
  final Schema schema;
  final _PqOptions _options;
  final _PqWSchema _schema;
  final _PqTarget _target;
  final List<Map<int, _TValue?>> _groups = [];
  final List<List<_PqChunk>> _chunks = [];
  final Map<Object, Object> _metadata = {};
  int _rows = 0;
  bool _closed = false;

  /// The footer, once closed.
  FileMetaData? metadata;

  bool get isOpen => !_closed;

  /// Writes [table] in row groups of at most [rowGroupSize] rows (default
  /// 1Mi rows, at most 64Mi).
  void writeTable(Table table, {int? rowGroupSize}) {
    if (_closed) throw StateError('The Parquet writer is closed');
    if (!table.schema.equals(schema)) {
      throw ArgumentError(
        'Table schema does not match schema used to create file: '
        '\ntable:\n${table.schema} vs. \nfile:\n$schema',
      );
    }
    if (rowGroupSize == 0) {
      throw ArgumentError('Row group size cannot be 0');
    }
    var size = rowGroupSize == null || rowGroupSize < 0
        ? 1024 * 1024
        : rowGroupSize;
    size = math.min(size, 64 * 1024 * 1024);
    final rows = table.numRows;
    for (var start = 0; start < rows || start == 0; start += size) {
      _writeGroup(table.slice(start, math.min(size, rows - start)));
      if (rows == 0) break;
    }
  }

  /// Writes [batch] as a table; see [writeTable].
  void writeBatch(RecordBatch batch, {int? rowGroupSize}) =>
      writeTable(Table.fromBatches([batch]), rowGroupSize: rowGroupSize);

  /// Writes a [Table] or a [RecordBatch].
  void write(Object tableOrBatch, {int? rowGroupSize}) =>
      switch (tableOrBatch) {
        final Table table => writeTable(table, rowGroupSize: rowGroupSize),
        final RecordBatch batch => writeBatch(
          batch,
          rowGroupSize: rowGroupSize,
        ),
        _ => throw ArrowTypeError(
          'Expected a Table or a RecordBatch, not ${tableOrBatch.runtimeType}',
        ),
      };

  /// Adds key-value metadata to the footer.
  void addKeyValueMetadata(Map<Object, Object> metadata) {
    if (_closed) throw StateError('The Parquet writer is closed');
    _metadata.addAll(metadata);
  }

  void _writeGroup(Table table) {
    final rows = table.numRows;
    final chunks = <_PqChunk>[];
    final start = _target.position;
    var total = 0, compressed = 0;
    for (final (c, root) in _schema.roots.indexed) {
      final column = table.columns[c];
      final arrays = column.chunks.where((a) => a.length > 0).toList();
      final array = arrays.isEmpty
          ? _pqEmptyArray(column.type)
          : arrays.length == 1
          ? arrays.single
          : concatArrays(arrays);
      final out = <int, _PqLeafLevels>{};
      final n = array.length;
      final storage = _ipcUnwrapExtensions(array.type);
      if (root.leaf case final leaf?
          when storage is! DictionaryType && storage is! NullType) {
        out[leaf.index] = _pqFlatLevels(leaf, root, array);
      } else {
        final entries = _PqEntries(_pqIota(n), Int32List(n), Int32List(n));
        _pqLevels(root, array, entries, out);
      }
      for (final leaf in _pqLeavesOf(root)) {
        final levels = out[leaf.index]!;
        final data = _pqGather(leaf, levels.array, levels.present, _options);
        _PqDictionary? dictionary;
        Int32List? codes;
        if (levels.array case final values? when levels.dictionary) {
          final all = _pqGather(
            leaf,
            values,
            Int64List.fromList([
              for (var i = 0; i < values.length; i++) values.offset + i,
            ]),
            _options,
          );
          dictionary = _PqDictionary.all(all);
          final present = levels.present;
          codes = Int32List(present.length);
          for (var i = 0; i < present.length; i++) {
            codes[i] = present[i] - values.offset;
          }
        }
        final chunk = _pqWriteChunk(
          leaf,
          levels,
          data,
          _options,
          dictionary,
          codes,
        );
        final offset = _target.position;
        chunk.parts.forEach(_target.add);
        final meta = chunk.metadata;
        meta[9] = _ti64(chunk.dataOffset + offset);
        if (chunk.dictionaryOffset != null) meta[11] = _ti64(offset);
        total += chunk.uncompressed;
        compressed += chunk.length;
        chunk.pages.replaceRange(0, chunk.pages.length, [
          for (final p in chunk.pages)
            (
              offset: p.offset + offset,
              size: p.size,
              firstRow: p.firstRow,
              nulls: p.nulls,
              values: p.values,
              from: p.from,
              to: p.to,
              encoding: p.encoding,
            ),
        ]);
        chunk.parts.clear();
        chunks.add(chunk);
      }
    }
    final sorting = _options.sortingColumns;
    if (sorting != null) {
      for (final s in sorting) {
        if (s.columnIndex < 0 || s.columnIndex >= _schema.leaves.length) {
          throw ArgumentError('Invalid sorting column index ${s.columnIndex}');
        }
      }
    }
    _groups.add({
      2: _ti64(total),
      3: _ti64(rows),
      if (sorting != null && sorting.isNotEmpty)
        4: _tlist(_tStruct, [
          for (final s in sorting)
            {
              1: _ti32(s.columnIndex),
              2: _tbool(s.descending),
              3: _tbool(s.nullsFirst),
            },
        ]),
      5: _ti64(start),
      6: _ti64(compressed),
      7: _TValue(_tI16, _groups.length),
    });
    _chunks.add(chunks);
    _rows += rows;
  }

  /// Writes the footer and closes the file. Returns the file's bytes when
  /// writing to memory, else null. Later calls do nothing.
  Uint8List? close() {
    if (_closed) return null;
    _closed = true;
    // Bloom filters, then column and offset indexes, as Arrow C++.
    final locations = [
      for (final chunks in _chunks) [for (final _ in chunks) <int, _TValue?>{}],
    ];
    for (final chunk in _chunks.expand((chunks) => chunks)) {
      if (chunk.bloom case final bloom?) {
        chunk.metadata
          ..[14] = _ti64(_target.position)
          ..[15] = _ti32(bloom.length);
        _target.add(bloom);
      }
    }
    for (final (g, chunks) in _chunks.indexed) {
      for (final (c, chunk) in chunks.indexed) {
        if (chunk.columnIndex case final index?) {
          final sink = _PqSink()..thrift(index);
          locations[g][c]
            ..[6] = _ti64(_target.position)
            ..[7] = _ti32(sink.length);
          _target.add(sink.take());
        }
      }
    }
    for (final (g, chunks) in _chunks.indexed) {
      for (final (c, chunk) in chunks.indexed) {
        if (!_options.pageIndex(chunk.leaf.path) ||
            chunk.metadata[5]!.value == 0) {
          continue;
        }
        final sink = _PqSink()
          ..thrift({
            1: _tlist(_tStruct, [
              for (final p in chunk.pages)
                {1: _ti64(p.offset), 2: _ti32(p.size), 3: _ti64(p.firstRow)},
            ]),
          });
        locations[g][c]
          ..[4] = _ti64(_target.position)
          ..[5] = _ti32(sink.length);
        _target.add(sink.take());
      }
    }
    final groups = [
      for (final (g, group) in _groups.indexed)
        {
          ...group,
          1: _tlist(_tStruct, [
            for (final (c, chunk) in _chunks[g].indexed)
              {2: _ti64(0), 3: _tstruct(chunk.metadata), ...locations[g][c]},
          ]),
        },
    ];
    final metadata = <List<int>, List<int>>{};
    void put(Object key, Object value) {
      final k = key is String ? utf8.encode(key) : key as List<int>;
      final v = value is String ? utf8.encode(value) : value as List<int>;
      metadata.removeWhere((old, _) => _pqSameBytes(old, k));
      metadata[k] = v;
    }

    if (_options.storeSchema) {
      put(_pqStoredSchemaKey, _pqStoreSchema(schema));
      for (final MapEntry(:key, :value)
          in schema.metadata?.entries ??
              const <MapEntry<Uint8List, Uint8List>>[]) {
        // A stale stored schema would make the file unreadable.
        if (!_ipcIsKey(key, _pqStoredSchemaKey)) put(key, value);
      }
    }
    _metadata.forEach(put);
    final footer = _PqSink()
      ..thrift({
        1: _ti32(_options.version == '1.0' ? 1 : 2),
        2: _tlist(_tStruct, _schema.elements),
        3: _ti64(_rows),
        4: _tlist(_tStruct, groups),
        if (metadata.isNotEmpty)
          5: _tlist(_tStruct, [
            for (final MapEntry(:key, :value) in metadata.entries)
              {1: _tbin(key), 2: _tbin(value)},
          ]),
        6: _tstr(_pqCreatedBy),
        if (_schema.leaves.isNotEmpty)
          7: _tlist(_tStruct, [
            for (final _ in _schema.leaves) {1: _tstruct({})},
          ]),
      });
    final bytes = footer.take();
    this.metadata = _pqGuard(
      () => FileMetaData._(_ThriftReader(bytes).struct(), bytes.length),
    );
    _target
      ..add(bytes)
      ..add(
        Uint8List(4)
          ..buffer.asByteData().setUint32(0, bytes.length, Endian.little),
      )
      ..add(ascii.encode('PAR1'));
    return _target.close();
  }
}

bool _pqSameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Iterable<_PqLeaf> _pqLeavesOf(_PqWNode node) sync* {
  if (node.leaf case final leaf?) yield leaf;
  for (final child in node.children) {
    yield* _pqLeavesOf(child);
  }
}

/// The levels of a top-level primitive column.
_PqLeafLevels _pqFlatLevels(_PqLeaf leaf, _PqWNode node, Array array) {
  final n = array.length;
  final offset = array.offset;
  final bits = array._physicalBuffers.isEmpty
      ? null
      : array._physicalBuffers[0];
  Int32List? def;
  Int64List present;
  if (bits == null) {
    present = Int64List(n);
    for (var i = 0; i < n; i++) {
      present[i] = offset + i;
    }
    if (leaf.def > 0) def = Int32List(n)..fillRange(0, n, leaf.def);
  } else {
    final valid = n - array.nullCount;
    if (valid != n && !node.optional) {
      throw ArrowInvalid('Null value in non-nullable field ${node.field.name}');
    }
    present = Int64List(valid);
    if (leaf.def > 0) def = Int32List(n);
    var k = 0;
    for (var i = 0; i < n; i++) {
      final at = offset + i;
      if (bits[at >> 3] & (1 << (at & 7)) != 0) {
        present[k++] = at;
        def?[i] = leaf.def;
      } else {
        def![i] = leaf.def - 1;
      }
    }
  }
  return (
    def: def,
    rep: null,
    present: present,
    array: array,
    dictionary: false,
  );
}

Int64List _pqIota(int n) {
  final out = Int64List(n);
  for (var i = 0; i < n; i++) {
    out[i] = i;
  }
  return out;
}

/// A column without rows; only its shape is read.
Array _pqEmptyArray(DataType type) {
  final storage = _ipcUnwrapExtensions(type);
  return Array._(
    type,
    0,
    0,
    const [null],
    [for (final field in _childFields(storage)) _pqEmptyArray(field.type)],
    storage is DictionaryType ? _pqEmptyArray(storage.valueType) : null,
  );
}

/// The `ARROW:schema` value: the base64 IPC schema message.
String _pqStoreSchema(Schema schema) => base64Encode(schema.serialize().bytes);

/// Writes [table] to a Parquet file, as `pyarrow.parquet.write_table`.
///
/// [where] is a path, a `File`, a `Sink<List<int>>` that is left open, or null
/// to return the file's bytes.
///
/// [version] (`'1.0'`, `'2.4'` or `'2.6'`) picks the logical types;
/// [useDictionary], [writeStatistics], [useByteStreamSplit] and
/// [writePageIndex] are a bool or a list of dotted column paths;
/// [compression] (`'snappy'`, `'gzip'`, `'zstd'`, `'lz4'`, `'none'`) and
/// [compressionLevel] are one value or a map from column path;
/// [columnEncoding] (`'PLAIN'`, `'DELTA_BINARY_PACKED'`,
/// `'DELTA_LENGTH_BYTE_ARRAY'`, `'DELTA_BYTE_ARRAY'`, `'BYTE_STREAM_SPLIT'`,
/// `'RLE'`) needs `useDictionary: false`. [bloomFilterOptions] maps column
/// paths to `true` or `{'ndv': int, 'fpp': double}`. The other options are
/// those of PyArrow.
Uint8List? writeTable(
  Table table,
  Object? where, {
  int? rowGroupSize,
  String version = '2.6',
  Object useDictionary = true,
  Object compression = 'snappy',
  Object writeStatistics = true,
  bool? useDeprecatedInt96Timestamps,
  String? coerceTimestamps,
  bool allowTruncatedTimestamps = false,
  int? dataPageSize,
  Object? compressionLevel,
  Object useByteStreamSplit = false,
  Object? columnEncoding,
  String dataPageVersion = '1.0',
  bool useCompliantNestedType = true,
  int? writeBatchSize,
  int? dictionaryPagesizeLimit,
  bool storeSchema = true,
  Object writePageIndex = false,
  bool writePageChecksum = false,
  List<SortingColumn>? sortingColumns,
  bool storeDecimalAsInteger = false,
  bool writeTimeAdjustedToUtc = false,
  int? maxRowsPerPage,
  Map<String, Object>? bloomFilterOptions,
}) {
  final writer = ParquetWriter(
    where,
    table.schema,
    version: version,
    useDictionary: useDictionary,
    compression: compression,
    writeStatistics: writeStatistics,
    useDeprecatedInt96Timestamps: useDeprecatedInt96Timestamps,
    coerceTimestamps: coerceTimestamps,
    allowTruncatedTimestamps: allowTruncatedTimestamps,
    dataPageSize: dataPageSize,
    compressionLevel: compressionLevel,
    useByteStreamSplit: useByteStreamSplit,
    columnEncoding: columnEncoding,
    dataPageVersion: dataPageVersion,
    useCompliantNestedType: useCompliantNestedType,
    writeBatchSize: writeBatchSize,
    dictionaryPagesizeLimit: dictionaryPagesizeLimit,
    storeSchema: storeSchema,
    writePageIndex: writePageIndex,
    writePageChecksum: writePageChecksum,
    sortingColumns: sortingColumns,
    storeDecimalAsInteger: storeDecimalAsInteger,
    writeTimeAdjustedToUtc: writeTimeAdjustedToUtc,
    maxRowsPerPage: maxRowsPerPage,
    bloomFilterOptions: bloomFilterOptions,
  );
  try {
    writer.writeTable(table, rowGroupSize: rowGroupSize);
  } on Object {
    writer.close();
    switch (where) {
      case final String path:
        File(path).deleteSync();
      case final File file:
        file.deleteSync();
    }
    rethrow;
  }
  return writer.close();
}

/// Writes a Parquet file of [schema] without rows, as
/// `pyarrow.parquet.write_metadata`. Returns the bytes when [where] is null.
Uint8List? writeMetadata(
  Schema schema,
  Object? where, {
  String version = '2.6',
  bool storeSchema = true,
  bool useCompliantNestedType = true,
  bool? useDeprecatedInt96Timestamps,
  String? coerceTimestamps,
}) => ParquetWriter(
  where,
  schema,
  version: version,
  storeSchema: storeSchema,
  useCompliantNestedType: useCompliantNestedType,
  useDeprecatedInt96Timestamps: useDeprecatedInt96Timestamps,
  coerceTimestamps: coerceTimestamps,
).close();
