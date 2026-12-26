part of 'core.dart';

// Hooks for package:dartarrow/arrow_c.dart. That library lives outside this
// one so that only programs using the C Data Interface load dart:ffi; none of
// these names is exported by a public library.

/// [array]'s own buffers in its physical layout, without children.
List<Uint8List?> cDataBuffers(Array array) => array._physicalBuffers;

/// An array over [buffers] in physical layout, unvalidated, as Arrow C++
/// imports C Data arrays.
Array cDataArray(
  DataType type,
  int length,
  int offset,
  List<Uint8List?> buffers,
  List<Array> children,
  Array? dictionary,
) => Array._(
  type,
  length,
  offset,
  List.unmodifiable(buffers),
  List.unmodifiable(children),
  dictionary,
);

/// [type] without extension wrappers.
DataType cDataStorage(DataType type) => _physicalType(type);

/// The byte width of one value of fixed-width storage [type].
int cDataByteWidth(DataType type) => _byteWidth(type);

/// The registered extension type [name] rebuilt over [storage], or null.
ExtensionType? cDataExtension(
  String name,
  DataType storage,
  Uint8List serialized,
) => _registeredExtension(name, storage, serialized);

/// The physical child fields of storage [type], in Arrow child order.
List<Field> cDataChildFields(DataType type) => _childFields(type);

/// A batch of [numRows] rows, which zero columns cannot carry otherwise.
RecordBatch cDataBatch(Schema schema, List<Array> columns, int numRows) =>
    RecordBatch._(schema, columns, numRows);
