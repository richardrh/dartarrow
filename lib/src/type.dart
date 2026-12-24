part of 'core.dart';

enum TimeUnit {
  second('seconds'),
  millisecond('milliseconds'),
  microsecond('microseconds'),
  nanosecond('nanoseconds');

  const TimeUnit(this.jsonName);
  final String jsonName;

  String get shortName => switch (this) {
    TimeUnit.second => 's',
    TimeUnit.millisecond => 'ms',
    TimeUnit.microsecond => 'us',
    TimeUnit.nanosecond => 'ns',
  };

  static TimeUnit parse(String value) => values.firstWhere(
    (unit) =>
        unit.jsonName == value || unit.name == value || unit.shortName == value,
    orElse: () => throw FormatException('Unknown time unit: $value'),
  );
}

enum DateUnit { day, millisecond }

/// Offset layout of variable-length strings and binaries. [view] selects the
/// Arrow `Utf8View`/`BinaryView` layouts (16-byte views plus data buffers).
enum OffsetWidth { normal, large, view }

/// Physical layout of a union: sparse (children as long as the union) or
/// dense (an int32 offsets buffer indexes into each child).
enum UnionMode { sparse, dense }

/// Calendar interval units of the Arrow `Interval` type.
enum IntervalUnit { yearMonth, dayTime, monthDayNano }

sealed class DataType {
  const DataType();

  Map<String, Object?> toJson();

  static DataType fromJson(Map<String, Object?> json) {
    try {
      return _fromJson(json);
    } on FormatException {
      rethrow;
    } on ArgumentError catch (error) {
      throw FormatException('Invalid Arrow datatype: $error');
    } on TypeError catch (error) {
      throw FormatException('Invalid Arrow datatype shape: $error');
    }
  }

  static DataType _fromJson(Map<String, Object?> json) {
    final kind = json['kind'];
    if (kind is! String) {
      throw const FormatException('dtype.kind must be a string');
    }
    int integer(String name) {
      final value = json[name];
      if (value is! int) {
        throw FormatException('dtype.$name must be an integer');
      }
      return value;
    }

    String string(String name) {
      final value = json[name];
      if (value is! String) {
        throw FormatException('dtype.$name must be a string');
      }
      return value;
    }

    Map<String, Object?> object(String name) {
      final value = json[name];
      if (value is! Map) throw FormatException('dtype.$name must be an object');
      return _stringObjectMap(value, 'dtype.$name');
    }

    bool boolean(String name, bool defaultValue) {
      final value = json[name];
      if (value == null && !json.containsKey(name)) return defaultValue;
      if (value is! bool) {
        throw FormatException('dtype.$name must be a boolean');
      }
      return value;
    }

    String? optionalString(String name) {
      final value = json[name];
      if (value == null && !json.containsKey(name)) return null;
      if (value is! String) {
        throw FormatException('dtype.$name must be a string');
      }
      return value;
    }

    switch (kind) {
      case 'null':
        return const NullType();
      case 'boolean':
        return const BooleanType();
      case 'int8':
        return IntegerType(8);
      case 'int16':
        return IntegerType(16);
      case 'int32':
        return IntegerType(32);
      case 'int64':
        return IntegerType(64);
      case 'int128':
        return IntegerType(128);
      case 'uint8':
        return IntegerType(8, signed: false);
      case 'uint16':
        return IntegerType(16, signed: false);
      case 'uint32':
        return IntegerType(32, signed: false);
      case 'uint64':
        return IntegerType(64, signed: false);
      case 'uint128':
        return IntegerType(128, signed: false);
      case 'float16':
        return FloatingType(16);
      case 'float32':
        return FloatingType(32);
      case 'float64':
        return FloatingType(64);
      case 'decimal':
        final bitWidth = json['bitWidth'];
        if (bitWidth != null && bitWidth is! int) {
          throw const FormatException('dtype.bitWidth must be an integer');
        }
        return DecimalType(
          integer('precision'),
          integer('scale'),
          bitWidth: (bitWidth as int?) ?? 128,
        );
      case 'string':
      case 'utf8':
        return const Utf8Type();
      case 'largeString':
      case 'largeUtf8':
        return const Utf8Type(OffsetWidth.large);
      case 'binary':
        return const BinaryType();
      case 'largeBinary':
        return const BinaryType(OffsetWidth.large);
      case 'date':
        return switch (string('unit')) {
          'days' => const DateType(),
          'milliseconds' => const DateType(DateUnit.millisecond),
          final unit => throw FormatException('Unknown date unit: $unit'),
        };
      case 'datetime':
      case 'timestamp':
        return TimestampType(
          TimeUnit.parse(string('unit')),
          timeZone: optionalString('timeZone'),
        );
      case 'duration':
        return DurationType(TimeUnit.parse(string('unit')));
      case 'time':
        return TimeType(TimeUnit.parse(string('unit')));
      case 'list':
        return ListType(Field.fromJson(object('field')));
      case 'fixedSizeList':
      case 'array':
        return FixedSizeListType(
          Field.fromJson(object('field')),
          integer('size'),
        );
      case 'struct':
        final fields = json['fields'];
        if (fields is! List) {
          throw const FormatException('dtype.fields must be a list');
        }
        return StructType(
          fields.indexed
              .map(
                (e) => Field.fromJson(
                  _stringObjectMap(e.$2, 'dtype.fields[${e.$1}]'),
                ),
              )
              .toList(),
        );
      case 'dictionary':
        return DictionaryType(
          DataType.fromJson(object('indexType')),
          DataType.fromJson(object('valueType')),
          ordered: boolean('ordered', false),
        );
      case 'extension':
        final text = optionalString('metadata');
        final encoded = optionalString('metadataBase64');
        return _extensionFromParts(
          string('name'),
          DataType.fromJson(object('storageType')),
          encoded != null ? base64Decode(encoded) : utf8.encode(text ?? ''),
        );
      default:
        return _extendedFromJson(kind, json, integer, string, object, boolean);
    }
  }

  static DataType _extendedFromJson(
    String kind,
    Map<String, Object?> json,
    int Function(String) integer,
    String Function(String) string,
    Map<String, Object?> Function(String) object,
    bool Function(String, bool) boolean,
  ) {
    Field field(String name) => Field.fromJson(object(name));
    switch (kind) {
      case 'largeList':
        return ListType(field('field'), offsetWidth: OffsetWidth.large);
      case 'listView':
        return ListType(field('field'), view: true);
      case 'largeListView':
        return ListType(
          field('field'),
          offsetWidth: OffsetWidth.large,
          view: true,
        );
      case 'stringView':
      case 'utf8View':
        return const Utf8Type(OffsetWidth.view);
      case 'binaryView':
        return const BinaryType(OffsetWidth.view);
      case 'fixedSizeBinary':
        return FixedSizeBinaryType(integer('byteWidth'));
      case 'map':
        return MapType(
          field('key'),
          // `item` is PyArrow's spelling of the value field.
          field(json.containsKey('item') ? 'item' : 'value'),
          keysSorted: boolean('keysSorted', false),
          entriesName: json.containsKey('entriesName')
              ? string('entriesName')
              : 'entries',
          entriesMetadata: ByteMetadata.fromJson(json['entriesMetadata']),
        );
      case 'union' || 'sparseUnion' || 'denseUnion':
        final fields = json['fields'];
        // `typeCodes` is PyArrow's spelling of the child type ids.
        final ids = json['typeIds'] ?? json['typeCodes'];
        if (fields is! List) {
          throw const FormatException('dtype.fields must be a list');
        }
        if (ids is! List || ids.any((id) => id is! int)) {
          throw const FormatException('dtype.typeIds must be integers');
        }
        return UnionType(
          [
            for (final (i, f) in fields.indexed)
              Field.fromJson(_stringObjectMap(f, 'dtype.fields[$i]')),
          ],
          mode: switch (kind == 'union' ? string('mode') : kind) {
            'sparseUnion' => UnionMode.sparse,
            'denseUnion' => UnionMode.dense,
            'sparse' => UnionMode.sparse,
            'dense' => UnionMode.dense,
            final mode => throw FormatException('Unknown union mode: $mode'),
          },
          typeIds: ids.cast<int>(),
        );
      case 'interval':
        final unit = string('unit');
        return IntervalType(
          IntervalUnit.values.firstWhere(
            (u) => u.name == unit,
            orElse: () => throw FormatException('Unknown interval unit: $unit'),
          ),
        );
      case 'yearMonthInterval':
        return const IntervalType(IntervalUnit.yearMonth);
      case 'dayTimeInterval':
        return const IntervalType(IntervalUnit.dayTime);
      case 'monthDayNanoInterval':
        return const IntervalType(IntervalUnit.monthDayNano);
      case 'runEndEncoded':
        if (json.containsKey('runEndType')) {
          // PyArrow-style descriptor with the conventional child names.
          return RunEndEncodedType(
            Field(
              'run_ends',
              DataType.fromJson(object('runEndType')),
              nullable: false,
            ),
            Field('values', DataType.fromJson(object('valueType'))),
          );
        }
        return RunEndEncodedType(field('runEnds'), field('values'));
      default:
        throw FormatException('Unknown Arrow datatype kind: $kind');
    }
  }

  /// Whether both types are the same. As in PyArrow, field metadata and the
  /// child field names of lists and maps only count with [checkMetadata].
  bool equals(DataType other, {bool checkMetadata = false}) {
    if (this is ListType && other is ListType) {
      final self = this as ListType;
      return self.offsetWidth == other.offsetWidth &&
          self.view == other.view &&
          _itemFieldEquals(self.valueField, other.valueField, checkMetadata);
    }
    if (this is MapType && other is MapType) {
      final self = this as MapType;
      return self.keysSorted == other.keysSorted &&
          (!checkMetadata ||
              self.entriesName == other.entriesName &&
                  _metadataEquals(
                    self.entriesMetadata,
                    other.entriesMetadata,
                  )) &&
          _itemFieldEquals(self.keyField, other.keyField, checkMetadata) &&
          _itemFieldEquals(self.valueField, other.valueField, checkMetadata);
    }
    if (this is UnionType && other is UnionType) {
      final self = this as UnionType;
      if (self.mode != other.mode ||
          !_listEquals(self.typeIds, other.typeIds) ||
          self.fields.length != other.fields.length) {
        return false;
      }
      for (var i = 0; i < self.fields.length; i++) {
        if (!self.fields[i].equals(
          other.fields[i],
          checkMetadata: checkMetadata,
        )) {
          return false;
        }
      }
      return true;
    }
    if (this is RunEndEncodedType && other is RunEndEncodedType) {
      final self = this as RunEndEncodedType;
      return self.runEndsField.equals(
            other.runEndsField,
            checkMetadata: checkMetadata,
          ) &&
          self.valuesField.equals(
            other.valuesField,
            checkMetadata: checkMetadata,
          );
    }
    if (this is FixedSizeListType && other is FixedSizeListType) {
      final self = this as FixedSizeListType;
      return self.size == other.size &&
          _itemFieldEquals(self.valueField, other.valueField, checkMetadata);
    }
    if (this is StructType && other is StructType) {
      final fields = (this as StructType).fields;
      if (fields.length != other.fields.length) return false;
      for (var i = 0; i < fields.length; i++) {
        if (!fields[i].equals(other.fields[i], checkMetadata: checkMetadata)) {
          return false;
        }
      }
      return true;
    }
    if (this is DictionaryType && other is DictionaryType) {
      final self = this as DictionaryType;
      return self.ordered == other.ordered &&
          self.indexType.equals(
            other.indexType,
            checkMetadata: checkMetadata,
          ) &&
          self.valueType.equals(other.valueType, checkMetadata: checkMetadata);
    }
    if (this is ExtensionType && other is ExtensionType) {
      final self = this as ExtensionType;
      return self.runtimeType == other.runtimeType &&
          self.extensionName == other.extensionName &&
          self.storageType.equals(
            other.storageType,
            checkMetadata: checkMetadata,
          ) &&
          self.extensionEquals(other);
    }
    return _deepEquals(toJson(), other.toJson());
  }

  @override
  bool operator ==(Object other) => other is DataType && equals(other);

  @override
  int get hashCode => switch (this) {
    ListType type => Object.hash(
      ListType,
      type.offsetWidth,
      type.view,
      type.valueField.type,
      type.valueField.nullable,
    ),
    MapType type => Object.hash(
      MapType,
      type.keyField.type,
      type.valueField.type,
      type.valueField.nullable,
      type.keysSorted,
    ),
    UnionType type => Object.hash(
      UnionType,
      type.mode,
      Object.hashAll(type.typeIds),
      Object.hashAll(type.fields),
    ),
    RunEndEncodedType type => Object.hash(
      RunEndEncodedType,
      type.runEndsField,
      type.valuesField,
    ),
    FixedSizeListType type => Object.hash(
      FixedSizeListType,
      type.size,
      type.valueField.type,
      type.valueField.nullable,
    ),
    StructType type => Object.hash(StructType, Object.hashAll(type.fields)),
    DictionaryType type => Object.hash(
      DictionaryType,
      type.indexType,
      type.valueType,
      type.ordered,
    ),
    ExtensionType type => Object.hash(
      ExtensionType,
      type.extensionName,
      type.storageType,
    ),
    _ => _deepHash(toJson()),
  };

  /// The PyArrow `str(type)` spelling, such as `list<item: int64>`.
  @override
  String toString() => _typeToString(this);

  /// Width in bits of a fixed-width type, as PyArrow's `bit_width`.
  ///
  /// Throws [ArgumentError] for variable-width and nested types.
  int get bitWidth => switch (this) {
    BooleanType() => 1,
    DateType(:final unit) => unit == DateUnit.day ? 32 : 64,
    TimeType(:final unit) =>
      unit == TimeUnit.second || unit == TimeUnit.millisecond ? 32 : 64,
    TimestampType() || DurationType() => 64,
    IntervalType(:final unit) => switch (unit) {
      IntervalUnit.yearMonth => 32,
      IntervalUnit.dayTime => 64,
      IntervalUnit.monthDayNano => 128,
    },
    FixedSizeBinaryType(:final byteWidth) => byteWidth * 8,
    DictionaryType(:final indexType) => indexType.bitWidth,
    ExtensionType(:final storageType) => storageType.bitWidth,
    _ => throw ArgumentError('Non-fixed width type'),
  };

  /// Width in bytes of a fixed-width type, as PyArrow's `byte_width`.
  ///
  /// Throws [ArgumentError] for variable-width types and for `bool`.
  int get byteWidth {
    final bits = bitWidth;
    if (bits < 8) throw ArgumentError('Less than one byte');
    return bits ~/ 8;
  }

  /// Number of child fields, as PyArrow's `num_fields`.
  int get numFields => _childFieldsOf(this).length;

  /// Child field [i] (negative counts from the end), as PyArrow's
  /// `DataType.field(i)`; a map's only child is its `entries` struct.
  /// [StructType] also accepts a field name.
  Field field(Object i) {
    if (i is! int) {
      throw ArrowTypeError('Expected an integer field index, got $i');
    }
    final fields = _childFieldsOf(this);
    final index = i < 0 ? i + fields.length : i;
    if (index < 0 || index >= fields.length) {
      throw RangeError('index out of bounds');
    }
    return fields[index];
  }

  /// Number of buffers in this type's own layout, as PyArrow's
  /// `num_buffers` (validity included; variadic view buffers excluded).
  int get numBuffers => switch (this) {
    NullType() => 1,
    Utf8Type(:final offsetWidth) ||
    BinaryType(:final offsetWidth) => offsetWidth == OffsetWidth.view ? 2 : 3,
    ListType(:final view) => view ? 3 : 2,
    FixedSizeListType() || StructType() || RunEndEncodedType() => 1,
    UnionType(:final mode) => mode == UnionMode.dense ? 3 : 2,
    ExtensionType(:final storageType) => storageType.numBuffers,
    _ => 2,
  };

  /// Whether the layout has variadic data buffers (`string_view` and
  /// `binary_view`), as PyArrow's `has_variadic_buffers`.
  bool get hasVariadicBuffers => switch (this) {
    Utf8Type(:final offsetWidth) ||
    BinaryType(:final offsetWidth) => offsetWidth == OffsetWidth.view,
    _ => false,
  };
}

List<Field> _childFieldsOf(DataType type) => switch (type) {
  ListType(:final valueField) => [valueField],
  FixedSizeListType(:final valueField) => [valueField],
  StructType(:final fields) => fields,
  MapType() => [type.entriesField],
  UnionType(:final fields) => fields,
  RunEndEncodedType(:final runEndsField, :final valuesField) => [
    runEndsField,
    valuesField,
  ],
  _ => const [],
};

List<Field> _flattenField(Field field) {
  final type = field.type;
  if (type is! StructType) return [field];
  return [
    for (final child in type.fields)
      Field(
        '${field.name}.${child.name}',
        child.type,
        nullable: field.nullable || child.nullable,
        metadata: child.metadata,
      ),
  ];
}

final class NullType extends DataType {
  const NullType();
  @override
  Map<String, Object?> toJson() => const {'kind': 'null'};
}

final class BooleanType extends DataType {
  const BooleanType();
  @override
  Map<String, Object?> toJson() => const {'kind': 'boolean'};
}

final class IntegerType extends DataType {
  IntegerType(this.bitWidth, {this.signed = true}) {
    if (bitWidth != 8 &&
        bitWidth != 16 &&
        bitWidth != 32 &&
        bitWidth != 64 &&
        bitWidth != 128) {
      throw ArgumentError.value(
        bitWidth,
        'bitWidth',
        'must be 8, 16, 32, 64, or 128',
      );
    }
  }
  final int bitWidth;
  final bool signed;
  BigInt get minimum => signed ? -(BigInt.one << (bitWidth - 1)) : BigInt.zero;
  BigInt get maximum => signed
      ? (BigInt.one << (bitWidth - 1)) - BigInt.one
      : (BigInt.one << bitWidth) - BigInt.one;
  @override
  Map<String, Object?> toJson() => {'kind': '${signed ? '' : 'u'}int$bitWidth'};
}

final class FloatingType extends DataType {
  FloatingType(this.bitWidth) {
    if (bitWidth != 16 && bitWidth != 32 && bitWidth != 64) {
      throw ArgumentError.value(bitWidth, 'bitWidth', 'must be 16, 32, or 64');
    }
  }
  final int bitWidth;
  @override
  Map<String, Object?> toJson() => {'kind': 'float$bitWidth'};
}

final class DecimalType extends DataType {
  /// A decimal stored in [bitWidth] 32, 64, 128 (default), or 256 bits.
  ///
  /// Maximum precision is 9, 18, 38, or 76 respectively. [scale] may be any
  /// signed 32-bit integer, including negative scales and scales above
  /// [precision], as Arrow permits (value = unscaled * 10^-scale).
  DecimalType(this.precision, this.scale, {this.bitWidth = 128}) {
    final maxPrecision = switch (bitWidth) {
      32 => 9,
      64 => 18,
      128 => 38,
      256 => 76,
      _ => throw ArgumentError.value(
        bitWidth,
        'bitWidth',
        'must be 32, 64, 128, or 256',
      ),
    };
    if (precision < 1 || precision > maxPrecision) {
      throw RangeError.range(precision, 1, maxPrecision, 'precision');
    }
    if (scale < -2147483648 || scale > 2147483647) {
      throw RangeError.range(scale, -2147483648, 2147483647, 'scale');
    }
  }
  final int precision;
  final int scale;

  /// Storage width in bits.
  final int bitWidth;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'decimal',
    'precision': precision,
    'scale': scale,
    if (bitWidth != 128) 'bitWidth': bitWidth,
  };
}

final class Utf8Type extends DataType {
  const Utf8Type([this.offsetWidth = OffsetWidth.normal]);
  final OffsetWidth offsetWidth;
  @override
  Map<String, Object?> toJson() => {
    'kind': switch (offsetWidth) {
      OffsetWidth.normal => 'string',
      OffsetWidth.large => 'largeString',
      OffsetWidth.view => 'stringView',
    },
  };
}

final class BinaryType extends DataType {
  const BinaryType([this.offsetWidth = OffsetWidth.normal]);
  final OffsetWidth offsetWidth;
  @override
  Map<String, Object?> toJson() => {
    'kind': switch (offsetWidth) {
      OffsetWidth.normal => 'binary',
      OffsetWidth.large => 'largeBinary',
      OffsetWidth.view => 'binaryView',
    },
  };
}

/// Fixed-width binary: every value has exactly [byteWidth] bytes.
final class FixedSizeBinaryType extends DataType {
  FixedSizeBinaryType(this.byteWidth) {
    if (byteWidth < 0) {
      throw RangeError.value(byteWidth, 'byteWidth', 'must be non-negative');
    }
  }
  final int byteWidth;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'fixedSizeBinary',
    'byteWidth': byteWidth,
  };
}

/// Equality of list and map child fields, whose names are not significant
/// without [checkMetadata].
bool _itemFieldEquals(Field left, Field right, bool checkMetadata) =>
    checkMetadata
    ? left.equals(right, checkMetadata: true)
    : left.nullable == right.nullable && left.type.equals(right.type);

final class DateType extends DataType {
  const DateType([this.unit = DateUnit.day]);
  final DateUnit unit;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'date',
    'unit': unit == DateUnit.day ? 'days' : 'milliseconds',
  };
}

final class TimestampType extends DataType {
  /// An empty [timeZone] means none, as in PyArrow.
  const TimestampType(this.unit, {String? timeZone})
    : timeZone = timeZone == '' ? null : timeZone;
  final TimeUnit unit;
  final String? timeZone;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'datetime',
    'unit': unit.jsonName,
    if (timeZone != null) 'timeZone': timeZone,
  };
}

final class DurationType extends DataType {
  const DurationType(this.unit);
  final TimeUnit unit;
  @override
  Map<String, Object?> toJson() => {'kind': 'duration', 'unit': unit.jsonName};
}

final class TimeType extends DataType {
  const TimeType(this.unit);
  final TimeUnit unit;
  @override
  Map<String, Object?> toJson() => {'kind': 'time', 'unit': unit.jsonName};
}

/// Variable-length list. [offsetWidth] selects `List` (normal) or `LargeList`
/// (large); [view] selects the `ListView`/`LargeListView` layouts.
final class ListType extends DataType {
  ListType(
    this.valueField, {
    this.offsetWidth = OffsetWidth.normal,
    this.view = false,
  }) {
    if (offsetWidth == OffsetWidth.view) {
      throw ArgumentError.value(
        offsetWidth,
        'offsetWidth',
        'use view: true for list views',
      );
    }
  }
  final Field valueField;
  final OffsetWidth offsetWidth;
  final bool view;

  /// The element datatype, as PyArrow's `value_type`.
  DataType get valueType => valueField.type;
  @override
  Map<String, Object?> toJson() => {
    'kind': switch ((offsetWidth == OffsetWidth.large, view)) {
      (false, false) => 'list',
      (true, false) => 'largeList',
      (false, true) => 'listView',
      (true, true) => 'largeListView',
    },
    'field': valueField.toJson(),
  };
}

final class FixedSizeListType extends DataType {
  FixedSizeListType(this.valueField, this.size) {
    if (size < 0) throw RangeError.value(size, 'size', 'must be non-negative');
  }
  final Field valueField;
  final int size;

  /// The element count of every list, as PyArrow's `list_size`.
  int get listSize => size;

  /// The element datatype, as PyArrow's `value_type`.
  DataType get valueType => valueField.type;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'fixedSizeList',
    'field': valueField.toJson(),
    'size': size,
  };
}

final class StructType extends DataType {
  StructType(List<Field> fields) : fields = List.unmodifiable(fields);
  final List<Field> fields;

  /// Field names in order, duplicates included, as PyArrow's `names`.
  List<String> get names => List.unmodifiable(fields.map((f) => f.name));

  /// Index of the field named [name], or -1 when missing or ambiguous.
  int getFieldIndex(String name) => Schema(fields).getFieldIndex(name);

  /// Indices of every field named [name].
  List<int> getAllFieldIndices(String name) =>
      Schema(fields).getAllFieldIndices(name);

  /// Child field by index or by unique name; a missing or ambiguous name
  /// throws [ArgumentError], as PyArrow's `KeyError`.
  @override
  Field field(Object i) {
    if (i is! String) return super.field(i);
    final index = getFieldIndex(i);
    if (index < 0) throw ArgumentError.value(i, 'name', 'missing or ambiguous');
    return fields[index];
  }

  @override
  Map<String, Object?> toJson() => {
    'kind': 'struct',
    'fields': fields.map((f) => f.toJson()).toList(),
  };
}

final class DictionaryType extends DataType {
  DictionaryType(this.indexType, this.valueType, {this.ordered = false}) {
    if (indexType is! IntegerType) {
      throw ArgumentError.value(
        indexType,
        'indexType',
        'must be an integer type',
      );
    }
  }
  final DataType indexType;
  final DataType valueType;
  final bool ordered;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'dictionary',
    'indexType': indexType.toJson(),
    'valueType': valueType.toJson(),
    'ordered': ordered,
  };
}

/// An Arrow extension type: [storageType] annotated with [extensionName]
/// and serialized parameters, like PyArrow's `ExtensionType`.
///
/// Construct a generic instance directly, or subclass to define a
/// parameterized type: pass the name and storage type to the super
/// constructor and override [serialize] and [deserialize] (and optionally
/// [extensionEquals], [scalarAsDart] and [toString]). Register an instance
/// with [registerExtensionType] so IPC readers rebuild it; an unregistered
/// extension field reads back as its storage type with the
/// `ARROW:extension:*` keys left in the field metadata, as in PyArrow.
class ExtensionType extends DataType {
  ExtensionType(this.extensionName, this.storageType, {List<int>? metadata})
    : _metadata = Uint8List.fromList(metadata ?? const [])
          .asUnmodifiableView() {
    if (extensionName.isEmpty) {
      throw ArgumentError.value(extensionName, 'name', 'must not be empty');
    }
  }
  final String extensionName;
  final DataType storageType;
  final Uint8List _metadata;

  /// The parameters written as `ARROW:extension:metadata`, as PyArrow's
  /// `__arrow_ext_serialize__`. Generic instances return their metadata.
  Uint8List serialize() => _metadata;

  /// Rebuilds a type of this kind from IPC metadata, as PyArrow's
  /// `__arrow_ext_deserialize__`; called on the registered instance.
  ExtensionType deserialize(DataType storageType, Uint8List serialized) =>
      ExtensionType(extensionName, storageType, metadata: serialized);

  /// Equality beyond class, name and storage type. Generic instances
  /// compare their metadata; subclasses are equal by default, as with
  /// PyArrow's `ExtensionType.__eq__`.
  bool extensionEquals(ExtensionType other) =>
      runtimeType != ExtensionType ||
      _listEquals(serialize(), other.serialize());

  /// The host value of a valid scalar of this type given its [storage]
  /// scalar, as the `as_py` of PyArrow's extension scalar class.
  Object? scalarAsDart(Scalar storage) => storage.asDart();

  /// `extension<name>` for generic instances and
  /// `extension<name<Subclass>>` for subclasses, as PyArrow prints Python
  /// extension types.
  @override
  String toString() => runtimeType == ExtensionType
      ? 'extension<$extensionName>'
      : 'extension<$extensionName<$runtimeType>>';

  @override
  Map<String, Object?> toJson() {
    final bytes = serialize();
    String? text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      text = null;
    }
    return {
      'kind': 'extension',
      'name': extensionName,
      'storageType': storageType.toJson(),
      if (bytes.isNotEmpty)
        if (text != null)
          'metadata': text
        else
          'metadataBase64': base64Encode(bytes),
    };
  }
}

/// Arrow `Map`: a list of non-null `entries` structs of `<key, value>`.
///
/// The key field must be non-nullable. Entry order and duplicate keys are
/// preserved; [keysSorted] only records the producer's claim.
final class MapType extends DataType {
  MapType(
    this.keyField,
    this.valueField, {
    this.keysSorted = false,
    this.entriesName = 'entries',
    Map<Object, Object>? entriesMetadata,
  }) : entriesMetadata = entriesMetadata == null
           ? null
           : entriesMetadata is ByteMetadata
           ? entriesMetadata
           : ByteMetadata(entriesMetadata) {
    if (keyField.nullable) {
      throw ArgumentError.value(keyField, 'keyField', 'must be non-nullable');
    }
  }
  final Field keyField;
  final Field valueField;
  final bool keysSorted;
  final String entriesName;

  /// Metadata of the physical entries child field, preserved for fidelity.
  final ByteMetadata? entriesMetadata;

  /// The physical child field: a non-null struct of key and value.
  Field get entriesField => Field(
    entriesName,
    StructType([keyField, valueField]),
    nullable: false,
    metadata: entriesMetadata,
  );

  /// The key datatype, as PyArrow's `MapType.key_type`.
  DataType get keyType => keyField.type;

  /// The item datatype, as PyArrow's `MapType.item_type`.
  DataType get itemType => valueField.type;

  /// The item field, as PyArrow's `MapType.item_field`.
  Field get itemField => valueField;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'map',
    'key': keyField.toJson(),
    'value': valueField.toJson(),
    'keysSorted': keysSorted,
    if (entriesName != 'entries') 'entriesName': entriesName,
    if (entriesMetadata != null) 'entriesMetadata': entriesMetadata!.toJson(),
  };
}

/// Arrow sparse or dense union. Each child has a type id (default its index).
final class UnionType extends DataType {
  UnionType(
    List<Field> fields, {
    this.mode = UnionMode.sparse,
    List<int>? typeIds,
  }) : fields = List.unmodifiable(fields),
       typeIds = List.unmodifiable(
         typeIds ?? List.generate(fields.length, (i) => i),
       ) {
    if (this.typeIds.length != fields.length) {
      throw ArgumentError('Union typeIds length must match field count');
    }
    final seen = <int>{};
    for (final id in this.typeIds) {
      if (id < 0 || id > 127) throw RangeError.range(id, 0, 127, 'typeId');
      if (!seen.add(id)) throw ArgumentError('Duplicate union type id: $id');
    }
  }
  final List<Field> fields;
  final UnionMode mode;
  final List<int> typeIds;

  /// The child type codes, as PyArrow's `type_codes`.
  List<int> get typeCodes => typeIds;

  /// Child index for [typeId], or -1 when undeclared.
  int childIndexForTypeId(int typeId) => typeIds.indexOf(typeId);
  @override
  Map<String, Object?> toJson() => {
    'kind': 'union',
    'mode': mode.name,
    'typeIds': typeIds,
    'fields': fields.map((f) => f.toJson()).toList(),
  };
}

/// Calendar interval in the given [unit].
final class IntervalType extends DataType {
  const IntervalType(this.unit);
  final IntervalUnit unit;
  @override
  Map<String, Object?> toJson() => {'kind': 'interval', 'unit': unit.name};
}

/// Run-end encoded data. [runEndsField] must be a non-nullable int16, int32,
/// or int64 field.
final class RunEndEncodedType extends DataType {
  RunEndEncodedType(this.runEndsField, this.valuesField) {
    final type = runEndsField.type;
    if (type is! IntegerType ||
        !type.signed ||
        type.bitWidth < 16 ||
        type.bitWidth > 64 ||
        runEndsField.nullable) {
      throw ArgumentError.value(
        runEndsField,
        'runEndsField',
        'must be a non-nullable int16, int32, or int64 field',
      );
    }
  }
  final Field runEndsField;
  final Field valuesField;

  /// The run-end datatype, as PyArrow's `run_end_type`.
  DataType get runEndType => runEndsField.type;

  /// The values datatype, as PyArrow's `value_type`.
  DataType get valueType => valuesField.type;
  @override
  Map<String, Object?> toJson() => {
    'kind': 'runEndEncoded',
    'runEnds': runEndsField.toJson(),
    'values': valuesField.toJson(),
  };
}

bool _deepEquals(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && _deepEquals(a[k], b[k]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        List.generate(a.length, (i) => i).every((i) => _deepEquals(a[i], b[i]));
  }
  return a == b;
}

int _deepHash(Object? value) {
  if (value is Map) {
    return Object.hashAllUnordered(
      value.entries.map((e) => Object.hash(e.key, _deepHash(e.value))),
    );
  }
  if (value is List) return Object.hashAll(value.map(_deepHash));
  return value.hashCode;
}

Map<String, Object?> _stringObjectMap(Object? value, String path) {
  if (value is! Map) throw FormatException('$path must be an object');
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) {
      throw FormatException('$path keys must be strings');
    }
    result[entry.key as String] = entry.value;
  }
  return result;
}
