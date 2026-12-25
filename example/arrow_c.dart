import 'dart:ffi';

import 'package:dartarrow/arrow.dart';
import 'package:dartarrow/arrow_c.dart';

@Native<Pointer<Void> Function(Size, Size)>(symbol: 'calloc')
external Pointer<Void> _calloc(int count, int size);

@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _free(Pointer<Void> pointer);

/// Hands an array to a native consumer through the Arrow C Data Interface
/// and takes it back. Here Dart is both sides; a C library, DuckDB or
/// PyArrow would receive `out.address` and `schema.address`.
void main() {
  final out = _calloc(1, sizeOf<CArrowArray>()).cast<CArrowArray>();
  final schema = _calloc(1, sizeOf<CArrowSchema>()).cast<CArrowSchema>();

  exportArray(array(['Ada', null, 'Grace']), out, schema);
  // The consumer now owns both structs and must call their release.
  final imported = importArray(out, schema); // zero-copy; releases later
  print(imported.toDartList());

  _free(out.cast());
  _free(schema.cast());
}
