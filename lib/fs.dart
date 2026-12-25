/// File systems, as PyArrow's `pyarrow.fs`: the local one, a directory of
/// another one, and [FileSystem] to extend for any other storage.
///
/// ```dart
/// import 'package:dartarrow/fs.dart' as fs;
///
/// final local = fs.LocalFileSystem();
/// for (final file in local.select(fs.FileSelector('sales'))) {
///   print('${file.path}: ${file.size} bytes');
/// }
/// ```
library dartarrow_fs;

export 'src/core.dart'
    show
        FileInfo,
        FileSelector,
        FileSystem,
        FileType,
        InputFile,
        LocalFileSystem,
        OutputStream,
        SubTreeFileSystem,
        copyFiles;
