#!/usr/bin/env python3
"""PyArrow 26 oracle for pyarrow.fs.

One sequence of operations on a temporary directory, with the result of each.
`$` stands for the directory; the Dart side replays the sequence in its own.

    .venv/bin/python tool/conformance/oracle_fs.py
"""
import json
import tempfile
from pathlib import Path

import pyarrow as pa
import pyarrow.fs as fs

OUT = Path('test/conformance/fixtures/fs_pyarrow.json')
BASE = tempfile.mkdtemp()
CASES = []


def error(e):
    for kind in (FileNotFoundError, FileExistsError, OSError, ValueError):
        if isinstance(e, kind):
            return kind.__name__
    raise e


def info(i):
    return {'path': i.path.replace(BASE, '$'), 'type': i.type.name.lower(),
            'size': i.size, 'baseName': i.base_name, 'extension': i.extension,
            'isFile': i.is_file, 'hasMtime': i.mtime is not None}


def write(f, path, text, append=False):
    with (f.open_append_stream if append else f.open_output_stream)(path, compression=None) as s:
        s.write(text.encode())


def select(f, path, **options):
    return sorted((info(i) for i in f.get_file_info(fs.FileSelector(path, **options))),
                  key=lambda i: i['path'])


OPS = {
    'write': write,
    'append': lambda f, p, t: write(f, p, t, True),
    'read': lambda f, p: f.open_input_file(p).read().decode(),
    'readAt': lambda f, p, at, n: f.open_input_file(p).read_at(n, at).decode(),
    'info': lambda f, p: info(f.get_file_info(p)),
    'select': lambda f, p: select(f, p),
    'selectRecursive': lambda f, p: select(f, p, recursive=True),
    'selectOptional': lambda f, p: select(f, p, allow_not_found=True),
    'createDir': lambda f, p: f.create_dir(p),
    'createDirFlat': lambda f, p: f.create_dir(p, recursive=False),
    'deleteDir': lambda f, p: f.delete_dir(p),
    'deleteDirContents': lambda f, p: f.delete_dir_contents(p),
    'deleteDirContentsOptional': lambda f, p: f.delete_dir_contents(p, missing_dir_ok=True),
    'deleteFile': lambda f, p: f.delete_file(p),
    'copyFile': lambda f, a, b: f.copy_file(a, b),
    'move': lambda f, a, b: f.move(a, b),
    'copyFiles': lambda f, a, b: fs.copy_files(a, b, source_filesystem=f, destination_filesystem=f),
    'fromUri': lambda f, u: [fs.FileSystem.from_uri(u)[0].type_name, fs.FileSystem.from_uri(u)[1]],
}
LOCAL = fs.LocalFileSystem()


def op(name, *args, sub=None):
    system = LOCAL if sub is None else fs.SubTreeFileSystem(f'{BASE}{sub}', LOCAL)
    try:
        expected = {'value': OPS[name](system, *[
            a.replace('$', BASE) if isinstance(a, str) else a for a in args])}
    except (OSError, pa.ArrowInvalid) as e:
        expected = {'error': error(e)}
    CASES.append({'op': name, 'args': args, 'sub': sub, 'expected': expected})


op('createDir', '$/a/b')
op('createDir', '$/a/b')
op('createDirFlat', '$/no/such')
op('createDirFlat', '$/flat')
op('write', '$/a/x.txt', 'hello')
op('write', '$/a/b/y.tar.gz', 'yy')
op('write', '$/none', '')
op('write', '$/no/x', 'x')
op('write', '$/a', 'x')
op('append', '$/a/x.txt', ' world')
op('append', '$/new', 'new')
op('read', '$/a/x.txt')
op('read', '$/missing')
op('readAt', '$/a/x.txt', 6, 5)
for path in ('$/a/x.txt', '$/a/b/y.tar.gz', '$/a', '$/none', '$/missing', '$/a/missing.csv'):
    op('info', path)
for name in ('select', 'selectRecursive', 'selectOptional'):
    for path in ('$', '$/a', '$/flat', '$/missing', '$/none'):
        op(name, path)
op('createDir', '$/none')
op('copyFile', '$/a/x.txt', '$/copy')
op('copyFile', '$/a/x.txt', '$/new')
op('read', '$/new')
op('copyFile', '$/missing', '$/copy2')
op('move', '$/copy', '$/moved')
op('info', '$/copy')
op('move', '$/moved', '$/new')
op('move', '$/missing', '$/x')
op('move', '$/a', '$/renamed')
op('selectRecursive', '$/renamed')
op('copyFiles', '$/renamed', '$/tree')
op('copyFiles', '$/new', '$/new2')
op('selectRecursive', '$/tree')
op('deleteFile', '$/new2')
op('deleteFile', '$/missing')
op('deleteFile', '$/tree')
op('deleteDir', '$/missing')
op('deleteDir', '$/new')
op('deleteDirContents', '$/tree')
op('info', '$/tree')
op('select', '$/tree')
op('deleteDirContents', '$/missing')
op('deleteDirContentsOptional', '$/missing')
op('deleteDirContents', '$/new')
op('deleteDirContents', '')
op('deleteDirContents', '/')
op('deleteDir', '$/tree')
for sub in ('/renamed', '/renamed/'):
    op('info', 'x.txt', sub=sub)
    op('info', '/x.txt', sub=sub)
    op('info', 'missing', sub=sub)
    op('selectRecursive', '', sub=sub)
    op('select', 'b', sub=sub)
op('write', 'n.txt', 'sub', sub='/renamed')
op('createDir', 'c/d', sub='/renamed')
op('move', 'n.txt', 'c/n.txt', sub='/renamed')
op('copyFile', 'c/n.txt', 'c/d/n.txt', sub='/renamed')
op('read', 'c/d/n.txt', sub='/renamed')
op('deleteDirContents', '', sub='/renamed')
op('deleteDirContents', 'c', sub='/renamed')
op('deleteDir', 'c', sub='/renamed')
op('deleteFile', 'x.txt', sub='/renamed')
op('selectRecursive', '$')
for uri in ('file:///tmp/x', 'file:/tmp/a%20b', 'tmp/x', 'zzz://a/b', 'file://other/x', '/tmp/a%20b'):
    op('fromUri', uri)

if __name__ == '__main__':
    OUT.write_text('{"pyarrow": "%s",\n"cases": [\n%s\n]}\n' % (
        pa.__version__, ',\n'.join(map(json.dumps, CASES))))
    LOCAL.delete_dir(BASE)
    print(len(CASES), 'cases')
