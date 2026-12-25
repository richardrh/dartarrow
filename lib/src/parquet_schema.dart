part of 'core.dart';

// Parquet schemas as Arrow types, with the definition and repetition levels
// that arrays are rebuilt from (parquet_reader.dart). The type of a leaf
// follows its Parquet annotation; the `ARROW:schema` stored by Arrow writers
// then restores what Parquet cannot express (time zones, large and view
// layouts, dictionaries, ...), with Arrow C++'s rules.

const _pqStoredSchemaKey = 'ARROW:schema';
const _pqFieldIdKey = 'PARQUET:field_id';

/// One SchemaElement with its children.
final class _PqElement {
  _PqElement(this.name, this.fields, this.children, this.leaf, this.paths);

  final String name;
  final _ThriftStruct fields;
  final List<_PqElement> children;

  /// Leaf column index; -1 for groups.
  final int leaf;

  /// Dotted paths of its ancestors below the root, and its own.
  final List<String> paths;

  String get path => paths.lastOrNull ?? '';

  bool get isGroup => leaf < 0;
  bool get isRepeated => fields.get<int>(3) == 2;
  bool get isOptional => fields.get<int>(3) == 1;
  int? get physical => fields.get<int>(1);
  int? get converted => fields.get<int>(6);

  /// The set member of the LogicalType union (id and parameters), if any.
  (int, _ThriftStruct)? get logical {
    final union = fields.get<_ThriftStruct>(10);
    if (union == null || union.isEmpty) return null;
    final id = union.keys.first;
    return (id, union.need<_ThriftStruct>(id));
  }

  bool get isList => logical == null ? converted == 3 : logical!.$1 == 3;
  bool get isMap =>
      logical == null ? converted == 1 || converted == 2 : logical!.$1 == 2;

  Map<Object, Object>? get metadata => switch (fields.get<int>(9)) {
    final int id when id >= 0 => {_pqFieldIdKey: '$id'},
    _ => null,
  };
}

/// Definition and repetition levels where a node starts, and the definition
/// level its innermost repeated ancestor needs to have an entry at all.
typedef _PqLevels = ({int def, int rep, int ancestor});

/// An Arrow field and how to build it. A map is a list of entry structs.
final class _PqNode {
  _PqNode(this.field, this.levels, this.children, [this.leaf]);

  final Field field;

  /// `def` is the level at which a value is present: a non-null leaf or
  /// struct, or an element of a list, whose `rep` is that of its elements.
  final _PqLevels levels;

  /// Struct fields, or the single element of a list.
  final List<_PqNode> children;

  /// The column this primitive is stored in.
  final _PqElement? leaf;

  DataType get type => field.type;

  Iterable<_PqElement> get leaves sync* {
    if (leaf case final leaf?) yield leaf;
    for (final child in children) {
      yield* child.leaves;
    }
  }

  _PqNode _with(Field field, List<_PqNode> children) =>
      _PqNode(field, levels, children, leaf);

  /// This node with only the columns in [selected], or null without any.
  _PqNode? prune(Set<int> selected) {
    if (leaf case final leaf?) {
      return selected.contains(leaf.leaf) ? this : null;
    }
    final kept = [for (final child in children) ?child.prune(selected)];
    if (kept.isEmpty) return null;
    if (kept.length == children.length &&
        Iterable<int>.generate(kept.length)
            .every((i) => identical(kept[i], children[i]))) {
      return this;
    }
    final storage = _ipcUnwrapExtensions(type);
    final child = kept.first.field;
    final pruned = switch (storage) {
      StructType() => StructType([for (final node in kept) node.field]),
      MapType(:final keysSorted) => switch (child.type) {
        StructType(fields: [final key, final value]) => MapType(
          key,
          value,
          keysSorted: keysSorted,
          entriesName: child.name,
        ),
        _ => ListType(child),
      },
      FixedSizeListType(:final size) => FixedSizeListType(child, size),
      ListType(:final offsetWidth, :final view) => ListType(
        child,
        offsetWidth: offsetWidth,
        view: view,
      ),
      _ => throw StateError('Unexpected nested type $storage'),
    };
    return _with(field.withType(pruned), kept);
  }
}

/// The Arrow schema of a file.
final class _PqSchema {
  _PqSchema(FileMetaData file, Set<String> readDictionary)
    : this._(file, _elementTree(file._elements), _stored(file), readDictionary);

  _PqSchema._(
    FileMetaData file,
    _PqElement root,
    Schema? stored,
    this._readDictionary,
  ) {
    nodes = [
      for (final (i, element) in root.children.indexed)
        _node(
          element,
          (def: 0, rep: 0, ancestor: 0),
          stored != null &&
                  i < stored.length &&
                  stored.fields[i].name == element.name
              ? stored.fields[i]
              : null,
        ),
    ];
    void collect(_PqElement element) {
      if (!element.isGroup) leaves.add(element);
      element.children.forEach(collect);
    }

    root.children.forEach(collect);
    metadata = file.metadata == null
        ? null
        : {
            for (final MapEntry(:key, :value) in file.metadata!.entries)
              if (!_ipcIsKey(key, _pqStoredSchemaKey)) key: value,
          };
    if (metadata?.isEmpty ?? false) metadata = null;
  }

  final Set<String> _readDictionary;
  late final List<_PqNode> nodes;
  final List<_PqElement> leaves = [];
  Map<Object, Object>? metadata;

  static Schema? _stored(FileMetaData file) {
    final key = utf8.encode(_pqStoredSchemaKey);
    final encoded = file.metadata?[key];
    if (encoded == null) return null;
    final bytes = base64Decode(ascii.decode(encoded));
    const limits = IpcLimits();
    final message = _IpcMessageCursor(
      _IpcBytes(bytes),
      0,
      limits,
      anyVersion: true,
    ).next();
    if (message?.headerType != _ipcHeaderSchema) {
      throw const FormatException('Invalid Arrow schema in Parquet metadata');
    }
    return _ipcGuard(() => _ipcReadSchema(message!.header, limits).schema);
  }

  static _PqElement _elementTree(List<_ThriftStruct> elements) {
    var next = 0;
    var leaf = 0;
    _PqElement read(List<String>? parents, int depth) {
      if (next >= elements.length || depth > 64) {
        throw const FormatException('Invalid Parquet schema');
      }
      final fields = elements[next++];
      final name = fields.text(4) ?? '';
      final paths = switch (parents) {
        null => const <String>[],
        [] => [name],
        _ => [...parents, '${parents.last}.$name'],
      };
      final count = fields.get<int>(5) ?? 0;
      final isLeaf = parents != null && fields.containsKey(1);
      if (isLeaf != (count == 0) && parents != null || count < 0) {
        throw FormatException('Invalid Parquet schema at $name');
      }
      return _PqElement(
        name,
        fields,
        [for (var i = 0; i < count; i++) read(paths, depth + 1)],
        isLeaf ? leaf++ : -1,
        paths,
      );
    }

    final root = read(null, 0);
    if (next != elements.length) {
      throw const FormatException('Invalid Parquet schema');
    }
    return root;
  }

  // ------------------------------------------------------------- nodes --

  _PqNode _node(_PqElement element, _PqLevels levels, Field? origin) {
    if (element.isRepeated) return _bareRepeated(element, levels, origin);
    final inner = element.isOptional
        ? (def: levels.def + 1, rep: levels.rep, ancestor: levels.ancestor)
        : levels;
    return _annotated(element, inner, element.isOptional, origin);
  }

  /// [element] ignoring its repetition, with [levels] already inside it.
  _PqNode _annotated(
    _PqElement element,
    _PqLevels levels,
    bool nullable,
    Field? origin,
  ) {
    if (!element.isGroup) return _leaf(element, levels, nullable, origin);
    if (element.isList) return _list(element, levels, nullable, origin);
    if (element.isMap) return _map(element, levels, nullable, origin);
    return _struct(element, levels, nullable, origin);
  }

  Field _field(
    _PqElement element,
    DataType type,
    bool nullable,
    Field? origin,
  ) {
    final own = element.metadata;
    final stored = origin?.metadata;
    return Field(
      element.name,
      type,
      nullable: nullable,
      metadata: own == null && stored == null
          ? null
          : {
              ...?own,
              if (stored != null)
                for (final MapEntry(:key, :value) in stored.entries)
                  if (own == null || !_ipcIsKey(key, _pqFieldIdKey)) key: value,
            },
    );
  }

  /// [storage] in the extension type of [origin], if it has one over it.
  static DataType _wrap(DataType storage, Field? origin) =>
      switch (origin?.type) {
        final ExtensionType type when type.storageType == storage => type,
        _ => storage,
      };

  static DataType? _originStorage(Field? origin) =>
      origin == null ? null : _ipcUnwrapExtensions(origin.type);

  _PqNode _struct(
    _PqElement element,
    _PqLevels levels,
    bool nullable,
    Field? origin,
  ) {
    final stored = switch (_originStorage(origin)) {
      StructType(:final fields) when fields.length == element.children.length =>
        fields,
      _ => null,
    };
    final children = [
      for (final (i, child) in element.children.indexed)
        _node(child, levels, stored?[i]),
    ];
    final type = StructType([for (final child in children) child.field]);
    return _PqNode(
      _field(element, _wrap(type, origin), nullable, origin),
      levels,
      children,
    );
  }

  static _PqLevels _repeated(_PqLevels outer) =>
      (def: outer.def + 1, rep: outer.rep + 1, ancestor: outer.def + 1);

  /// A list node around [element], built for the [_repeated] levels.
  _PqNode _listOf(
    _PqElement group,
    _PqLevels levels,
    _PqNode element,
    bool nullable,
    Field? origin,
  ) {
    final type = switch (_originStorage(origin)) {
      ListType(:final offsetWidth, :final view) => ListType(
        element.field,
        offsetWidth: offsetWidth,
        view: view,
      ),
      FixedSizeListType(:final size) => FixedSizeListType(element.field, size),
      _ => ListType(element.field),
    };
    return _PqNode(
      _field(group, _wrap(type, origin), nullable, origin),
      (def: levels.def + 1, rep: levels.rep + 1, ancestor: levels.ancestor),
      [element],
    );
  }

  static Field? _originElement(Field? origin) =>
      switch (_originStorage(origin)) {
        ListType(:final valueField) ||
        FixedSizeListType(:final valueField) => valueField,
        _ => null,
      };

  /// A repeated field outside any LIST or MAP group: a required list of
  /// required elements.
  _PqNode _bareRepeated(_PqElement element, _PqLevels levels, Field? origin) =>
      _listOf(
        element,
        levels,
        _annotated(element, _repeated(levels), false, _originElement(origin)),
        false,
        origin,
      );

  /// A LIST group, in the current three-level form or the older two-level one
  /// whose repeated field is itself the element.
  _PqNode _list(
    _PqElement group,
    _PqLevels levels,
    bool nullable,
    Field? origin,
  ) {
    if (group.children.length != 1) {
      throw ArrowInvalid('LIST-annotated groups must have a single child.');
    }
    final repeated = group.children.single;
    if (!repeated.isRepeated) {
      throw ArrowInvalid(
        'Non-repeated nodes in a LIST-annotated group are not supported.',
      );
    }
    final inner = _repeated(levels);
    final stored = _originElement(origin);
    final threeLevel =
        repeated.isGroup &&
        repeated.children.length == 1 &&
        !repeated.isList &&
        !repeated.isMap &&
        !repeated.children.single.isRepeated &&
        repeated.name != 'array' &&
        repeated.name != '${group.name}_tuple';
    return _listOf(
      group,
      levels,
      threeLevel
          ? _node(repeated.children.single, inner, stored)
          : _annotated(repeated, inner, false, stored),
      nullable,
      origin,
    );
  }

  _PqNode _map(
    _PqElement group,
    _PqLevels levels,
    bool nullable,
    Field? origin,
  ) {
    if (group.children.length != 1) {
      throw ArrowInvalid('MAP-annotated groups must have a single child.');
    }
    final entries = group.children.single;
    if (!entries.isRepeated ||
        !entries.isGroup ||
        entries.children.length > 2) {
      throw ArrowInvalid(
        'Key-value map node must be a repeated group of a key and a value',
      );
    }
    // A map without values is read as a list of its keys.
    if (entries.children.length == 1) {
      return _list(group, levels, nullable, origin);
    }
    final inner = _repeated(levels);
    final stored = switch (_originStorage(origin)) {
      final MapType type => type,
      _ => null,
    };
    final key = _node(entries.children[0], inner, stored?.keyField);
    if (key.field.nullable) {
      throw ArrowInvalid('Map keys must be annotated as required.');
    }
    final value = _node(entries.children[1], inner, stored?.valueField);
    final type = MapType(
      key.field,
      value.field,
      keysSorted: stored?.keysSorted ?? false,
      entriesName: group.name,
    );
    return _PqNode(
      _field(group, _wrap(type, origin), nullable, origin),
      (def: inner.def, rep: inner.rep, ancestor: levels.ancestor),
      [
        _PqNode(type.entriesField, inner, [key, value]),
      ],
    );
  }

  _PqNode _leaf(
    _PqElement element,
    _PqLevels levels,
    bool nullable,
    Field? origin,
  ) {
    var type = _pqRestoreType(_pqLeafType(element), origin?.type);
    if (_readDictionary.contains(element.path) &&
        (type is Utf8Type || type is BinaryType)) {
      type = DictionaryType(int32(), _pqNarrowBinary(type));
    }
    return _PqNode(
      _field(element, type, nullable, origin),
      levels,
      const [],
      element,
    );
  }
}

DataType _pqNarrowBinary(DataType type) =>
    type is Utf8Type ? const Utf8Type() : const BinaryType();

/// [type], inferred from the Parquet annotation, adjusted to the [origin]
/// type the writer had.
DataType _pqRestoreType(DataType type, DataType? origin) {
  if (origin is ExtensionType) {
    if (type is ExtensionType) return type;
    final storage = _pqRestoreType(type, origin.storageType);
    return storage == origin.storageType ? origin : storage;
  }
  return switch ((type, origin)) {
    (Utf8Type(), Utf8Type()) || (BinaryType(), BinaryType()) => origin!,
    (
      Utf8Type() || BinaryType(),
      DictionaryType(:final indexType, :final ordered),
    ) =>
      DictionaryType(indexType, type, ordered: ordered),
    (
      TimestampType(:final unit, timeZone: 'UTC'),
      TimestampType(:final timeZone?),
    )
        when timeZone.isNotEmpty =>
      TimestampType(unit, timeZone: timeZone),
    (IntegerType(bitWidth: 64, signed: true), DurationType()) => origin!,
    (
      DecimalType(:final precision, :final scale),
      DecimalType(:final bitWidth),
    ) =>
      DecimalType(precision, scale, bitWidth: bitWidth),
    _ => type,
  };
}

/// The Arrow type of a leaf from its annotation and physical type.
DataType _pqLeafType(_PqElement element) {
  final physical = element.physical!;
  final width = element.fields.get<int>(2) ?? 0;
  Never unsupported() => throw ArrowNotImplementedError(
    'Unhandled annotation of Parquet column ${element.path} '
    '(${_pqPhysicalTypes[physical]})',
  );
  if (physical < 0 || physical >= _pqPhysicalTypes.length) {
    throw FormatException('Unknown Parquet type $physical');
  }
  if (physical == _pqFixed && width <= 0) {
    throw FormatException('Invalid length $width of ${element.path}');
  }
  DataType decimal(int? precision, int? scale) {
    if (precision == null) {
      throw FormatException('Decimal ${element.path} has no precision');
    }
    return DecimalType(
      precision,
      scale ?? 0,
      bitWidth: precision > 38 ? 256 : 128,
    );
  }

  final plain = switch (physical) {
    _pqBoolean => const BooleanType(),
    _pqInt32 => int32(),
    _pqInt64 => int64(),
    _pqInt96 => const TimestampType(TimeUnit.nanosecond),
    _pqFloat => float32(),
    _pqDouble => float64(),
    _pqByteArray => const BinaryType(),
    _ => FixedSizeBinaryType(width),
  };
  final isBytes = physical == _pqByteArray;
  final isDecimalStorage = const {
    _pqInt32,
    _pqInt64,
    _pqByteArray,
    _pqFixed,
  }.contains(physical);

  if (element.logical case (final id, final fields)) {
    TimeUnit unit() => switch (fields.need<_ThriftStruct>(2).keys.firstOrNull) {
      1 => TimeUnit.millisecond,
      2 => TimeUnit.microsecond,
      3 => TimeUnit.nanosecond,
      _ => unsupported(),
    };
    switch (id) {
      case 1 when isBytes:
        return const Utf8Type();
      case 5 when isDecimalStorage:
        return decimal(fields.get<int>(2), fields.get<int>(1));
      case 6 when physical == _pqInt32:
        return const DateType();
      case 7:
        final resolution = unit();
        if (physical !=
            (resolution == TimeUnit.millisecond ? _pqInt32 : _pqInt64)) {
          unsupported();
        }
        return TimeType(resolution);
      case 8 when physical == _pqInt64:
        return TimestampType(
          unit(),
          timeZone: fields.get<bool>(1) ?? false ? 'UTC' : null,
        );
      case 8:
        unsupported();
      case 10 when physical == _pqInt32 || physical == _pqInt64:
        return IntegerType(
          fields.need<int>(1),
          signed: fields.get<bool>(2) ?? true,
        );
      case 11:
        return const NullType();
      case 12 when isBytes:
        return JsonType();
      case 14 when physical == _pqFixed && width == 16:
        return UuidType();
      case 15 when physical == _pqFixed && width == 2:
        return float16();
      // ENUM, BSON, GEOMETRY and GEOGRAPHY are bytes; unknown annotations and
      // those of another physical type are ignored, as the format requires.
      default:
        return plain;
    }
  }
  final converted = element.converted;
  return switch (converted) {
    0 when isBytes => const Utf8Type(),
    5 when isDecimalStorage => decimal(
      element.fields.get<int>(8),
      element.fields.get<int>(7),
    ),
    6 when physical == _pqInt32 => const DateType(),
    7 when physical == _pqInt32 => const TimeType(TimeUnit.millisecond),
    8 when physical == _pqInt64 => const TimeType(TimeUnit.microsecond),
    9 when physical == _pqInt64 => const TimestampType(
      TimeUnit.millisecond,
      timeZone: 'UTC',
    ),
    10 when physical == _pqInt64 => const TimestampType(
      TimeUnit.microsecond,
      timeZone: 'UTC',
    ),
    != null && >= 11 && <= 18
        when physical == _pqInt32 || physical == _pqInt64 =>
      IntegerType(8 << ((converted - 11) % 4), signed: converted >= 15),
    19 when isBytes => JsonType(),
    _ => plain,
  };
}
