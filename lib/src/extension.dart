part of 'core.dart';

/// Registered extension types by name, seeded with the canonical types
/// PyArrow 26 registers on import.
final Map<String, ExtensionType> _extensionRegistry = {
  'arrow.bool8': Bool8Type(),
  'arrow.json': JsonType(),
  'arrow.opaque': OpaqueType(const NullType(), '', ''),
  'arrow.uuid': UuidType(),
};

/// Registers [type] so IPC readers rebuild fields annotated with its
/// `extensionName` through [ExtensionType.deserialize], as PyArrow's
/// `register_extension_type`. A name that is already registered throws
/// [ArgumentError], as PyArrow's `ArrowKeyError`.
void registerExtensionType(ExtensionType type) {
  final name = type.extensionName;
  if (_extensionRegistry.containsKey(name)) {
    throw ArgumentError('A type extension with name $name already defined');
  }
  _extensionRegistry[name] = type;
}

/// Removes the registration for [name], as PyArrow's
/// `unregister_extension_type`. An unknown name throws [ArgumentError], as
/// PyArrow's `ArrowKeyError`.
void unregisterExtensionType(String name) {
  if (_extensionRegistry.remove(name) == null) {
    throw ArgumentError('No type extension with name $name found');
  }
}

/// The registered type for [name] rebuilt from [storage] and [serialized],
/// or null when [name] is not registered.
ExtensionType? _registeredExtension(
  String name,
  DataType storage,
  Uint8List serialized,
) => _extensionRegistry[name]?.deserialize(storage, serialized);

/// The registered type for [name], or a generic [ExtensionType].
ExtensionType _extensionFromParts(
  String name,
  DataType storage,
  List<int> serialized,
) {
  final bytes = Uint8List.fromList(serialized);
  return _registeredExtension(name, storage, bytes) ??
      ExtensionType(name, storage, metadata: bytes);
}

/// The `arrow.uuid` canonical extension type over `fixed_size_binary[16]`,
/// as PyArrow's `pa.uuid()`. Valid scalars convert to the lowercase
/// `8-4-4-4-12` hexadecimal UUID string.
final class UuidType extends ExtensionType {
  UuidType() : super('arrow.uuid', FixedSizeBinaryType(16));

  @override
  ExtensionType deserialize(DataType storageType, Uint8List serialized) {
    if (storageType != FixedSizeBinaryType(16)) {
      throw ArrowInvalid('Invalid storage type for UuidType: $storageType');
    }
    if (serialized.isNotEmpty) {
      throw ArrowInvalid(
        "Unexpected serialized metadata: '${_lossyUtf8(serialized)}'",
      );
    }
    return UuidType();
  }

  @override
  Object? scalarAsDart(Scalar storage) {
    final hex = [
      for (final byte in storage.asDart() as Uint8List)
        byte.toRadixString(16).padLeft(2, '0'),
    ].join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  @override
  String toString() => 'extension<arrow.uuid>';
}

/// The `arrow.json` canonical extension type over a string, large string
/// or string view, as PyArrow's `pa.json_()`.
final class JsonType extends ExtensionType {
  JsonType([DataType storageType = const Utf8Type()])
    : super('arrow.json', _checkJsonStorage(storageType));

  static DataType _checkJsonStorage(DataType storageType) {
    if (storageType is! Utf8Type) {
      throw ArrowInvalid(
        'Invalid storage type for JsonExtensionType: $storageType',
      );
    }
    return storageType;
  }

  @override
  ExtensionType deserialize(DataType storageType, Uint8List serialized) =>
      JsonType(storageType);

  @override
  String toString() => 'extension<arrow.json>';
}

/// The `arrow.bool8` canonical extension type: booleans stored as int8,
/// as PyArrow's `pa.bool8()`. Valid scalars convert to `value != 0`.
final class Bool8Type extends ExtensionType {
  Bool8Type() : super('arrow.bool8', IntegerType(8));

  @override
  ExtensionType deserialize(DataType storageType, Uint8List serialized) {
    if (storageType != IntegerType(8)) {
      throw ArrowInvalid('Expected INT8 storage type, got $storageType');
    }
    if (serialized.isNotEmpty) {
      throw ArrowInvalid(
        'Serialize data must be empty, got ${_lossyUtf8(serialized)}',
      );
    }
    return Bool8Type();
  }

  @override
  Object? scalarAsDart(Scalar storage) => storage.asDart() != 0;

  @override
  String toString() => 'extension<arrow.bool8>';
}

/// The `arrow.opaque` canonical extension type: storage of an
/// unsupported external type named by [typeName] and [vendorName], as
/// PyArrow's `pa.opaque(storage_type, type_name, vendor_name)`.
final class OpaqueType extends ExtensionType {
  OpaqueType(DataType storageType, this.typeName, this.vendorName)
    : super('arrow.opaque', storageType);

  /// The external type's name, as PyArrow's `type_name`.
  final String typeName;

  /// The external system's name, as PyArrow's `vendor_name`.
  final String vendorName;

  @override
  Uint8List serialize() => utf8.encode(
    jsonEncode({'type_name': typeName, 'vendor_name': vendorName}),
  );

  @override
  ExtensionType deserialize(DataType storageType, Uint8List serialized) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(serialized));
    } on FormatException catch (error) {
      throw ArrowInvalid('JSON parse error: ${error.message}');
    }
    if (decoded is! Map) throw ArrowInvalid('Opaque metadata is not an object');
    final json = decoded;
    String key(String name) {
      if (!json.containsKey(name)) {
        throw ArgumentError("Key '$name' does not exist");
      }
      final value = json[name];
      if (value is! String) {
        throw ArrowTypeError("Key '$name' is not a string");
      }
      return value;
    }

    return OpaqueType(storageType, key('type_name'), key('vendor_name'));
  }

  @override
  bool extensionEquals(ExtensionType other) =>
      other is OpaqueType &&
      typeName == other.typeName &&
      vendorName == other.vendorName;

  @override
  String toString() =>
      'extension<arrow.opaque[storage_type=$storageType, '
      'type_name=$typeName, vendor_name=$vendorName]>';
}

/// A scalar of an [ExtensionType], as PyArrow's `ExtensionScalar`.
final class ExtensionScalar extends Scalar {
  ExtensionScalar._(
    ExtensionType super.type,
    super.raw, [
    super.dictionary,
    super.source,
    super.index,
  ]) : super._();

  /// A scalar of [type] holding [value]: a [Scalar] of the storage type or
  /// a host value converted to it, as PyArrow's
  /// `ExtensionScalar.from_storage`.
  factory ExtensionScalar.fromStorage(ExtensionType type, Object? value) {
    final storage = value is Scalar
        ? value
        : scalar(value, type: type.storageType);
    if (storage.type != type.storageType) {
      throw ArrowTypeError(
        'Incompatible storage type ${storage.type} '
        'for extension type $type',
      );
    }
    final raw = storage.isValid ? storage._rawValue : null;
    return ExtensionScalar._(
      type,
      raw == null ? null : _ExtensionValue(raw),
      storage is DictionaryScalar ? storage.dictionary : storage._dictionary,
    );
  }

  /// The storage scalar, or null when this scalar is null, as PyArrow's
  /// `ExtensionScalar.value`.
  @override
  Scalar? get value => isValid ? _storage : null;

  Scalar get _storage => Scalar._fromRaw(
    (type as ExtensionType).storageType,
    (_rawValue as _ExtensionValue?)?.storage,
    dictionary: _dictionary,
    source: _source,
    index: _index,
  );

  /// The extension type's host value; see [ExtensionType.scalarAsDart].
  @override
  Object? asDart() =>
      isValid ? (type as ExtensionType).scalarAsDart(_storage) : null;
}

Array _extensionStorage(Array array) {
  final type = array.type;
  if (type is! ExtensionType) {
    throw ArrowTypeError('Array of type $type is not an extension array');
  }
  return Array._(
    type.storageType,
    array.length,
    array.offset,
    array._physicalBuffers,
    array.children,
    array.dictionary,
    array._owner ?? array,
  );
}

Array _extensionFromStorage(ExtensionType type, Array storage) {
  if (storage.type != type.storageType) {
    throw ArrowTypeError(
      'Incompatible storage type ${storage.type} for extension type $type',
    );
  }
  return Array._(
    type,
    storage.length,
    storage.offset,
    storage._physicalBuffers,
    storage.children,
    storage.dictionary,
    storage._owner ?? storage,
  );
}

String _lossyUtf8(List<int> bytes) => utf8.decode(bytes, allowMalformed: true);

/// Carries an [ExtensionType.deserialize] failure through the IPC reader's
/// error translation, so it surfaces as PyArrow's error class would.
final class _IpcExtensionError {
  const _IpcExtensionError(this.error, this.stackTrace);
  final Object error;
  final StackTrace stackTrace;
}

ExtensionType? _ipcDeserializeExtension(
  String name,
  DataType storage,
  Uint8List serialized,
) {
  try {
    return _registeredExtension(name, storage, serialized);
  } catch (error, stackTrace) {
    throw _IpcExtensionError(error, stackTrace);
  }
}
