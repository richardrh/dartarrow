part of 'core.dart';

// PyArrow's `pyarrow.fs`: files by path with `/` separators on every
// platform, synchronous like the readers built on them.

/// What a path refers to.
enum FileType { notFound, unknown, file, directory }

/// A path and what was found there, as PyArrow's `fs.FileInfo`.
final class FileInfo {
  const FileInfo(
    this.path, {
    this.type = FileType.unknown,
    this.size,
    this.mtime,
  });

  final String path;
  final FileType type;

  /// Bytes of a file; null for anything else.
  final int? size;

  /// When it was last changed, in UTC.
  final DateTime? mtime;

  bool get isFile => type == FileType.file;

  /// The part of [path] after its last `/`.
  String get baseName => _fsSplit(path).$2;

  /// The part of [baseName] after its last dot, or `''`.
  String get extension => _fsExtension(path);

  @override
  String toString() =>
      "FileInfo('$path', ${type.name}${size == null ? '' : ', $size bytes'})";
}

/// Selects the entries of directory [baseDir], as PyArrow's
/// `fs.FileSelector`; a missing directory raises unless [allowNotFound].
final class FileSelector {
  const FileSelector(
    this.baseDir, {
    this.allowNotFound = false,
    this.recursive = false,
  });
  final String baseDir;
  final bool allowNotFound;
  final bool recursive;
}

/// An open file that can be read at any position.
abstract interface class InputFile {
  int get length;

  /// Exactly [count] bytes from [position]; both lie within the file.
  Uint8List readAt(int position, int count);

  /// Closes the file; closing it again does nothing.
  void close();
}

/// An open file being written.
abstract interface class OutputStream implements Sink<List<int>> {}

/// Files by path, as PyArrow's `fs.FileSystem`.
///
/// Extend it to read and write datasets elsewhere, such as in an archive or
/// behind a cache; PyArrow does that with `PyFileSystem` and a handler. A
/// missing file raises [PathNotFoundException], and other failures another
/// [FileSystemException].
abstract class FileSystem {
  const FileSystem();

  /// A local file system and path from a `file:` URI or absolute path.
  static (FileSystem, String) fromUri(String uri) {
    if (_fsIsAbsolute(uri)) return (const LocalFileSystem(), _fsSlashes(uri));
    final Uri parsed;
    try {
      parsed = Uri.parse(uri);
    } on FormatException {
      throw ArrowInvalid("Cannot parse URI: '$uri'");
    }
    if (parsed.scheme.isEmpty) {
      throw ArrowInvalid("URI has empty scheme: '$uri'");
    }
    if (parsed.scheme != 'file') {
      throw ArrowInvalid('Unrecognized filesystem type in URI: $uri');
    }
    if (parsed.host.isNotEmpty && parsed.host != 'localhost') {
      throw ArrowInvalid("Unsupported hostname in non-Windows URI: '$uri'");
    }
    return (
      const LocalFileSystem(),
      _fsSlashes(parsed.replace(host: '').toFilePath()),
    );
  }

  /// PyArrow's name for the kind, such as `local`.
  String get typeName;

  /// What is at [path]; a missing one gives [FileType.notFound].
  FileInfo getFileInfo(String path);

  /// The entries [selector] finds, without the directory itself.
  List<FileInfo> select(FileSelector selector);

  /// Creates a directory, with its parents if [recursive]; an existing one is
  /// left as it is.
  void createDir(String path, {bool recursive = true});

  /// Deletes a directory with everything in it.
  void deleteDir(String path);

  /// Empties a directory; the root is refused.
  void deleteDirContents(String path, {bool missingDirOk = false});

  void deleteFile(String path);

  /// Copies a file over [destination].
  void copyFile(String source, String destination);

  /// Renames a file or directory, replacing a file at [destination].
  void move(String source, String destination);

  InputFile openInputFile(String path);

  /// Creates a file, or replaces it.
  OutputStream openOutputStream(String path);

  /// Opens a file to write after its end, creating it if missing.
  OutputStream openAppendStream(String path);
}

String _fsSlashes(String path) =>
    Platform.isWindows ? path.replaceAll(r'\', '/') : path;

bool _fsIsAbsolute(String path) =>
    path.startsWith('/') ||
    Platform.isWindows && RegExp(r'^([A-Za-z]:)?[\\/]').hasMatch(path);

/// The parent and last part of [path].
(String, String) _fsSplit(String path) {
  final end = path.endsWith('/') ? path.length - 1 : path.length;
  final at = end <= 0 ? -1 : path.lastIndexOf('/', end - 1);
  return at < 0
      ? ('', path.substring(0, end))
      : (path.substring(0, at), path.substring(at + 1, end));
}

String _fsExtension(String path) {
  final name = _fsSplit(path).$2;
  final dot = name.lastIndexOf('.');
  return dot < 0 ? '' : name.substring(dot + 1);
}

String _fsJoin(String base, String path) => base.isEmpty
    ? path
    : path.isEmpty
    ? base
    : base.endsWith('/')
    ? '$base$path'
    : '$base/$path';

/// The files of this machine, as PyArrow's `fs.LocalFileSystem`.
final class LocalFileSystem extends FileSystem {
  const LocalFileSystem();

  @override
  String get typeName => 'local';

  FileInfo _info(String path, FileStat stat) => switch (stat.type) {
    FileSystemEntityType.notFound => FileInfo(path, type: FileType.notFound),
    FileSystemEntityType.file => FileInfo(
      path,
      type: FileType.file,
      size: stat.size,
      mtime: stat.modified.toUtc(),
    ),
    final type => FileInfo(
      path,
      type: type == FileSystemEntityType.directory
          ? FileType.directory
          : FileType.unknown,
      mtime: stat.modified.toUtc(),
    ),
  };

  @override
  FileInfo getFileInfo(String path) =>
      _info(_fsSlashes(path), FileStat.statSync(path));

  @override
  List<FileInfo> select(FileSelector selector) {
    final base = _fsSlashes(selector.baseDir);
    switch (FileStat.statSync(base).type) {
      case FileSystemEntityType.directory:
        break;
      case FileSystemEntityType.notFound:
        if (selector.allowNotFound) return [];
        throw PathNotFoundException(
          base,
          const OSError('No such file or directory', 2),
          'Cannot list directory',
        );
      default:
        throw FileSystemException('Cannot list, not a directory', base);
    }
    final found = <FileInfo>[];
    void visit(String directory) {
      for (final entry in Directory(directory).listSync()) {
        final path = _fsJoin(directory, _fsSplit(_fsSlashes(entry.path)).$2);
        final info = _info(path, FileStat.statSync(path));
        found.add(info);
        if (selector.recursive && info.type == FileType.directory) visit(path);
      }
    }

    visit(base);
    return found;
  }

  @override
  void createDir(String path, {bool recursive = true}) {
    final type = FileStat.statSync(path).type;
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.directory) {
      throw PathExistsException(
        path,
        const OSError('File exists', 17),
        'Cannot create directory: non-directory entry exists',
      );
    }
    Directory(path).createSync(recursive: recursive);
  }

  void _needDirectory(String path, String message) {
    switch (FileStat.statSync(path).type) {
      case FileSystemEntityType.directory:
        return;
      case FileSystemEntityType.notFound:
        throw PathNotFoundException(
          path,
          const OSError('No such file or directory', 2),
          message,
        );
      default:
        throw FileSystemException('$message: not a directory', path);
    }
  }

  @override
  void deleteDir(String path) {
    _needDirectory(path, 'Cannot delete directory');
    Directory(path).deleteSync(recursive: true);
  }

  @override
  void deleteDirContents(String path, {bool missingDirOk = false}) {
    if (_fsSplit(_fsSlashes(path)).$2.isEmpty) {
      throw ArrowInvalid("deleteDirContents called on invalid path '$path'");
    }
    if (missingDirOk &&
        FileStat.statSync(path).type == FileSystemEntityType.notFound) {
      return;
    }
    _needDirectory(path, 'Cannot delete directory contents');
    for (final entry in Directory(path).listSync(followLinks: false)) {
      entry.deleteSync(recursive: true);
    }
  }

  @override
  void deleteFile(String path) {
    if (FileSystemEntity.isDirectorySync(path)) {
      throw FileSystemException('Cannot delete file: is a directory', path);
    }
    File(path).deleteSync();
  }

  @override
  void copyFile(String source, String destination) =>
      File(source).copySync(destination);

  @override
  void move(String source, String destination) =>
      FileSystemEntity.isDirectorySync(source)
      ? Directory(source).renameSync(destination)
      : File(source).renameSync(destination);

  @override
  InputFile openInputFile(String path) => _LocalInput(File(path).openSync());

  @override
  OutputStream openOutputStream(String path) =>
      _LocalOutput(File(path).openSync(mode: FileMode.writeOnly));

  @override
  OutputStream openAppendStream(String path) =>
      _LocalOutput(File(path).openSync(mode: FileMode.writeOnlyAppend));

  @override
  bool operator ==(Object other) => other is LocalFileSystem;
  @override
  int get hashCode => (LocalFileSystem).hashCode;
}

final class _LocalInput implements InputFile {
  _LocalInput(this._file) : length = _file.lengthSync();
  final RandomAccessFile _file;

  bool _closed = false;

  @override
  final int length;

  @override
  Uint8List readAt(int position, int count) {
    _file.setPositionSync(position);
    final bytes = _file.readSync(count);
    if (bytes.length != count) {
      throw FormatException('Unexpected end of file ${_file.path}');
    }
    return bytes;
  }

  @override
  void close() {
    if (!_closed) _file.closeSync();
    _closed = true;
  }
}

final class _LocalOutput implements OutputStream {
  _LocalOutput(this._file);
  final RandomAccessFile _file;

  @override
  void add(List<int> data) => _file.writeFromSync(data);

  @override
  void close() => _file.closeSync();
}

/// The directory [basePath] of [baseFs] as a file system of its own, as
/// PyArrow's `fs.SubTreeFileSystem`. Paths are relative to it.
final class SubTreeFileSystem extends FileSystem {
  SubTreeFileSystem(String basePath, this.baseFs)
    : basePath = basePath.isEmpty || basePath.endsWith('/')
          ? basePath
          : '$basePath/';

  final String basePath;
  final FileSystem baseFs;

  @override
  String get typeName => 'subtree';

  static String _relative(String path) {
    var start = 0;
    while (start < path.length && path[start] == '/') {
      start++;
    }
    return path.substring(start);
  }

  String _full(String path) {
    final relative = _relative(path);
    return relative.isEmpty ? basePath : '$basePath$relative';
  }

  FileInfo _strip(FileInfo info) => FileInfo(
    info.path.startsWith(basePath)
        ? info.path.substring(basePath.length)
        : info.path,
    type: info.type,
    size: info.size,
    mtime: info.mtime,
  );

  @override
  FileInfo getFileInfo(String path) => _strip(baseFs.getFileInfo(_full(path)));

  @override
  List<FileInfo> select(FileSelector selector) => [
    for (final info in baseFs.select(
      FileSelector(
        _full(selector.baseDir),
        allowNotFound: selector.allowNotFound,
        recursive: selector.recursive,
      ),
    ))
      _strip(info),
  ];

  @override
  void createDir(String path, {bool recursive = true}) =>
      baseFs.createDir(_full(path), recursive: recursive);

  @override
  void deleteDir(String path) => baseFs.deleteDir(_full(path));

  @override
  void deleteDirContents(String path, {bool missingDirOk = false}) {
    if (_relative(path).isEmpty) {
      throw ArrowInvalid("deleteDirContents called on invalid path '$path'");
    }
    baseFs.deleteDirContents(_full(path), missingDirOk: missingDirOk);
  }

  @override
  void deleteFile(String path) => baseFs.deleteFile(_full(path));

  @override
  void copyFile(String source, String destination) =>
      baseFs.copyFile(_full(source), _full(destination));

  @override
  void move(String source, String destination) =>
      baseFs.move(_full(source), _full(destination));

  @override
  InputFile openInputFile(String path) => baseFs.openInputFile(_full(path));

  @override
  OutputStream openOutputStream(String path) =>
      baseFs.openOutputStream(_full(path));

  @override
  OutputStream openAppendStream(String path) =>
      baseFs.openAppendStream(_full(path));

  @override
  bool operator ==(Object other) =>
      other is SubTreeFileSystem &&
      other.basePath == basePath &&
      other.baseFs == baseFs;
  @override
  int get hashCode => Object.hash(basePath, baseFs);
}

/// Copies a file, or a directory with everything in it, possibly between
/// file systems, as PyArrow's `fs.copy_files`.
void copyFiles(
  String source,
  String destination, {
  FileSystem sourceFilesystem = const LocalFileSystem(),
  FileSystem destinationFilesystem = const LocalFileSystem(),
  int chunkSize = 1 << 20,
}) {
  if (chunkSize <= 0) throw ArrowInvalid('chunkSize must be positive');
  void copy(String from, String to) {
    if (sourceFilesystem == destinationFilesystem) {
      return sourceFilesystem.copyFile(from, to);
    }
    final input = sourceFilesystem.openInputFile(from);
    try {
      final output = destinationFilesystem.openOutputStream(to);
      try {
        for (var at = 0; at < input.length; at += chunkSize) {
          output.add(input.readAt(at, math.min(chunkSize, input.length - at)));
        }
      } finally {
        output.close();
      }
    } finally {
      input.close();
    }
  }

  final info = sourceFilesystem.getFileInfo(source);
  if (info.type != FileType.directory) return copy(source, destination);
  final base = source.endsWith('/') ? source : '$source/';
  final entries = sourceFilesystem.select(FileSelector(base, recursive: true));
  destinationFilesystem.createDir(destination);
  for (final entry in entries) {
    final target = _fsJoin(destination, entry.path.substring(base.length));
    if (entry.type == FileType.directory) {
      destinationFilesystem.createDir(target);
    } else {
      copy(entry.path, target);
    }
  }
}
