// Replays tool/conformance/oracle_fs.py in a temporary directory.
import 'dart:convert';
import 'dart:io';

import 'package:dartarrow/arrow.dart' show ArrowInvalid;
import 'package:dartarrow/fs.dart' as fs;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';

void main() {
  test('local and subtree file systems do as PyArrow', () async {
    final fixture = jsonDecode(
      await loadFixture('test/conformance/fixtures/fs_pyarrow.json'),
    ) as Map<String, Object?>;
    final directory = Directory.systemTemp.createTempSync('dartarrow_fs');
    addTearDown(() => directory.deleteSync(recursive: true));
    final base = directory.path.replaceAll(r'\', '/');

    Map<String, Object?> info(fs.FileInfo i) => {
      'path': i.path.replaceFirst(base, r'$'),
      'type': i.type.name.toLowerCase(),
      'size': i.size,
      'baseName': i.baseName,
      'extension': i.extension,
      'isFile': i.isFile,
      'hasMtime': i.mtime != null,
    };
    void write(fs.OutputStream out, String text) => out
      ..add(utf8.encode(text))
      ..close();
    String read(fs.InputFile file, [int at = 0, int? count]) {
      final text = utf8.decode(file.readAt(at, count ?? file.length));
      file.close();
      return text;
    }

    Object? run(fs.FileSystem f, String op, List<Object?> args) {
      final p = args.first! as String;
      String second() => args[1]! as String;
      List<Object?> select(fs.FileSelector selector) =>
          (f.select(selector).map(info).toList()..sort(
            (a, b) => (a['path']! as String).compareTo(b['path']! as String),
          ));
      switch (op) {
        case 'write':
          write(f.openOutputStream(p), second());
        case 'append':
          write(f.openAppendStream(p), second());
        case 'read':
          return read(f.openInputFile(p));
        case 'readAt':
          return read(f.openInputFile(p), args[1]! as int, args[2]! as int);
        case 'info':
          return info(f.getFileInfo(p));
        case 'select':
          return select(fs.FileSelector(p));
        case 'selectRecursive':
          return select(fs.FileSelector(p, recursive: true));
        case 'selectOptional':
          return select(fs.FileSelector(p, allowNotFound: true));
        case 'createDir':
          f.createDir(p);
        case 'createDirFlat':
          f.createDir(p, recursive: false);
        case 'deleteDir':
          f.deleteDir(p);
        case 'deleteDirContents':
          f.deleteDirContents(p);
        case 'deleteDirContentsOptional':
          f.deleteDirContents(p, missingDirOk: true);
        case 'deleteFile':
          f.deleteFile(p);
        case 'copyFile':
          f.copyFile(p, second());
        case 'move':
          f.move(p, second());
        case 'copyFiles':
          fs.copyFiles(p, second(), sourceFilesystem: f);
        case 'fromUri':
          final (system, path) = fs.FileSystem.fromUri(p);
          return [system.typeName, path];
        default:
          fail(op);
      }
      return null;
    }

    for (final raw in fixture['cases']! as List) {
      final c = raw as Map<String, Object?>;
      final op = c['op']! as String;
      // These paths are not absolute on Windows.
      if (Platform.isWindows && op == 'fromUri') continue;
      final args = [
        for (final a in c['args']! as List)
          a is String ? a.replaceFirst(r'$', base) : a,
      ];
      final fs.FileSystem system = c['sub'] == null
          ? const fs.LocalFileSystem()
          : fs.SubTreeFileSystem(
              '$base${c['sub']}',
              const fs.LocalFileSystem(),
            );
      Object? actual;
      try {
        actual = {'value': run(system, op, args)};
      } on ArrowInvalid {
        actual = {'error': 'ValueError'};
      } on PathNotFoundException {
        actual = {'error': 'FileNotFoundError'};
      } on PathExistsException {
        actual = {'error': 'FileExistsError'};
      } on FileSystemException {
        actual = {'error': 'OSError'};
      }
      expect(actual, c['expected'], reason: '$op ${c['args']} ${c['sub']}');
    }
  });
}
