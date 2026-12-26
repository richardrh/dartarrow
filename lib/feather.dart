/// Feather files, shaped like PyArrow's `pyarrow.feather` module. Feather V2
/// is the Arrow IPC file format; Feather V1 files are read only. Import with
/// a prefix:
///
/// ```dart
/// import 'package:dartarrow/feather.dart' as feather;
///
/// feather.writeFeather(table, 'data.feather');
/// final table = feather.readTable('data.feather');
/// ```
library dartarrow_feather;

import 'src/core.dart';

export 'src/core.dart' show readFeather, writeFeather;

/// Reads a Feather file as a [Table], as PyArrow's `feather.read_table`;
/// the same as [readFeather].
Table readTable(Object source, {List<Object>? columns}) =>
    readFeather(source, columns: columns);
