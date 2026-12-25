/// The Arrow C Data Interface and C Stream Interface, as PyArrow's
/// `_export_to_c` and `_import_from_c` methods: exchange types, schemas,
/// arrays, record batches and streams with native libraries in the same
/// process through the standard `ArrowSchema`, `ArrowArray` and
/// `ArrowArrayStream` structs.
///
/// ```dart
/// final array = pa.array([1, 2, null]);
/// final out = malloc<CArrowArray>(); // or any memory the consumer owns
/// exportArray(array, out, schemaOut);
/// ```
///
/// Import is zero-copy: buffers are views over the producer's memory and
/// the producer's release callback runs once no Dart view of them is
/// reachable, after a garbage collection, on the isolate's event loop.
/// Buffers not aligned to their value width are copied. Imports still alive
/// when the isolate exits are not released.
///
/// Export copies the Dart heap buffers into native memory once (Dart cannot
/// pin its heap). Release and stream callbacks touch only native memory,
/// so a consumer may call them from any thread, also while no Dart isolate
/// is entered, as long as the exporting isolate group is alive. They use
/// `NativeCallable.isolateGroupBound`, which the Dart SDK marks
/// experimental. Streams are exported eagerly: every batch is copied when
/// the stream is exported.
///
/// This library uses `dart:ffi`; `package:dartarrow/arrow.dart` does not
/// import it.
library dartarrow_c;

export 'src/arrow_c_ffi.dart';
export 'src/c_data.dart';
