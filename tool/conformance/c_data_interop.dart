// In-process check of package:dartarrow/arrow_c.dart against PyArrow.
//
// Run from the repository root:
//
//   dart run tool/conformance/c_data_interop.dart [iterations]
//
// The tool embeds the CPython of `$PYTHON` (default `.venv/bin/python`, then
// `python3`; it needs a shared libpython, as actions/setup-python installs)
// and exchanges C Data Interface struct addresses with PyArrow's
// `_export_to_c` / `_import_from_c` in both directions for every case of
// c_data_interop.py: values are compared on both sides against an Arrow IPC
// copy. It then proves that releases happen exactly once: PyArrow's
// allocations return to their baseline after Dart drops thousands of
// imports, and Dart's exports released by PyArrow, also on threads that
// never entered Dart, do not grow the process. Linux and macOS.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/arrow_c.dart';
import 'package:dartarrow/ipc.dart' as ipc;

@Native<Pointer<Void> Function(Size, Size)>(symbol: 'calloc')
external Pointer<Void> _calloc(int count, int size);

@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _free(Pointer<Void> pointer);

@Native<Pointer<Void> Function(Pointer<Utf8Char>, Int)>(symbol: 'dlopen')
external Pointer<Void> _dlopen(Pointer<Utf8Char> path, int mode);

@Native<Int Function(Pointer<Utf8Char>, Pointer<Utf8Char>, Int)>(
  symbol: 'setenv',
)
external int _setenv(
  Pointer<Utf8Char> name,
  Pointer<Utf8Char> value,
  int overwrite,
);

typedef Utf8Char = Uint8;

Pointer<Utf8Char> _cString(String value) {
  final bytes = utf8.encode(value);
  final p = _calloc(bytes.length + 1, 1).cast<Uint8>();
  p.asTypedList(bytes.length).setAll(0, bytes);
  return p;
}

/// The embedded interpreter.
final class _Python {
  _Python(String libraryPath, String home, List<Object?> path) {
    // Extension modules such as PyArrow's resolve libpython's symbols
    // globally, which DynamicLibrary.open (RTLD_LOCAL) does not offer.
    final global = Platform.isMacOS ? 0x8 : 0x100;
    if (_dlopen(_cString(libraryPath), 0x2 | global).address == 0) {
      throw StateError('Cannot load $libraryPath');
    }
    _setenv(_cString('PYTHONHOME'), _cString(home), 1);
    final lib = DynamicLibrary.open(libraryPath);
    lib.lookupFunction<Void Function(Int), void Function(int)>(
      'Py_InitializeEx',
    )(0);
    _run = lib
        .lookupFunction<
          Int Function(Pointer<Utf8Char>),
          int Function(Pointer<Utf8Char>)
        >('PyRun_SimpleString');
    final addModule = lib
        .lookupFunction<
          Pointer<Void> Function(Pointer<Utf8Char>),
          Pointer<Void> Function(Pointer<Utf8Char>)
        >('PyImport_AddModule');
    _globals = lib
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>)
        >('PyModule_GetDict')(addModule(_cString('__main__')));
    _getItem = lib
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>, Pointer<Utf8Char>),
          Pointer<Void> Function(Pointer<Void>, Pointer<Utf8Char>)
        >('PyDict_GetItemString');
    _asUtf8 = lib
        .lookupFunction<
          Pointer<Utf8Char> Function(Pointer<Void>),
          Pointer<Utf8Char> Function(Pointer<Void>)
        >('PyUnicode_AsUTF8');
    run('import sys; sys.path[:] = ${jsonEncode(path)}');
    run('sys.path.insert(0, "tool/conformance"); import c_data_interop as t');
    _out = _cString('_out');
  }

  late final int Function(Pointer<Utf8Char>) _run;
  late final Pointer<Void> _globals;
  late final Pointer<Void> Function(Pointer<Void>, Pointer<Utf8Char>) _getItem;
  late final Pointer<Utf8Char> Function(Pointer<Void>) _asUtf8;
  late final Pointer<Utf8Char> _out;

  void run(String code) {
    final source = _cString(code);
    final status = _run(source);
    _free(source.cast());
    if (status != 0) throw StateError('Python failed: $code');
  }

  /// Evaluates `t.<call>`, which returns a string.
  String call(String call) {
    run('_out = t.$call');
    final value = _asUtf8(_getItem(_globals, _out));
    var length = 0;
    while (value[length] != 0) {
      length++;
    }
    return utf8.decode(value.asTypedList(length));
  }
}

_Python _startPython() {
  final python =
      Platform.environment['PYTHON'] ??
      (File('.venv/bin/python').existsSync() ? '.venv/bin/python' : 'python3');
  final probe = Process.runSync(python, [
    '-c',
    'import json, os, sys, sysconfig\n'
        'libdir = sysconfig.get_config_var("LIBDIR")\n'
        'names = [sysconfig.get_config_var(n) for n in ("INSTSONAME", "LDLIBRARY")]\n'
        'libs = [os.path.join(libdir, n) for n in names if n]\n'
        'libs = [p for p in libs if os.path.exists(p)]\n'
        'print(json.dumps({"lib": libs[0] if libs else None,'
        ' "home": sys.base_prefix, "path": sys.path[1:]}))',
  ]);
  if (probe.exitCode != 0) throw StateError('${probe.stderr}');
  final info = jsonDecode(probe.stdout as String) as Map<String, Object?>;
  final lib = info['lib'] as String?;
  if (lib == null) throw StateError('$python has no shared libpython');
  return _Python(lib, info['home']! as String, info['path']! as List<Object?>);
}

final _failures = <String>[];
var _checks = 0;

void _expect(bool ok, String what) {
  _checks++;
  if (!ok) _failures.add(what);
}

void _expectOk(String result, String what) =>
    _expect(result == 'ok', '$what: $result');

pa.Table _table(String base64) =>
    ipc.openStream(base64Decode(base64)).readAll();

Pointer<CArrowArray> _array() => _calloc(1, 80).cast();
Pointer<CArrowSchema> _schema() => _calloc(1, 72).cast();
Pointer<CArrowArrayStream> _stream() => _calloc(1, 40).cast();

String _arrayValues(pa.Array array) => '${array.type} ${array.toDartList()}';

void _checkCase(_Python py, String name) {
  final a = _array();
  final s = _schema();
  final expected = _table(
    py.call("export_array('$name', ${a.address}, ${s.address})"),
  ).column(0).combineChunks();
  final got = importArray(a, s);
  _expect(
    a.ref.release.address == 0 && s.ref.release.address == 0,
    '$name: import left the structs unreleased',
  );
  try {
    got.validate(full: true);
    _expect(
      got.type.equals(expected.type) && got.equals(expected),
      '$name: Dart import ${_arrayValues(got)} != ${_arrayValues(expected)}',
    );
  } on Object catch (error) {
    _expect(false, '$name: Dart import invalid: $error');
  }
  for (final (label, value) in [('IPC copy', expected), ('import', got)]) {
    exportArray(value, a, s);
    _expectOk(
      py.call("check_array('$name', ${a.address}, ${s.address})"),
      '$name: PyArrow import of the $label',
    );
  }

  final fieldExpected = _table(py.call("export_field('$name', ${s.address})"))
      .schema
      .field(0);
  final field = importField(s);
  _expect(
    field.equals(fieldExpected, checkMetadata: true),
    '$name: field $field != $fieldExpected',
  );
  exportField(fieldExpected, s);
  _expectOk(py.call("check_field('$name', ${s.address})"), '$name: field');

  py.call("export_type('$name', ${s.address})");
  final type = importType(s);
  _expect(type.equals(expected.type), '$name: type $type != ${expected.type}');
  exportType(type, s);
  _expectOk(py.call("check_type('$name', ${s.address})"), '$name: type');
  for (final p in [a.cast<Void>(), s.cast<Void>()]) {
    _free(p);
  }
}

void _checkTabular(_Python py) {
  final a = _array();
  final s = _schema();
  final st = _stream();

  final batchTable = _table(
    py.call('export_batch(${a.address}, ${s.address})'),
  );
  final batch = importRecordBatch(a, s);
  _expect(
    pa.Table.fromBatches([batch]).equals(batchTable, checkMetadata: true),
    'record batch: Dart import differs',
  );
  for (final value in [batchTable.toBatches().single, batch]) {
    exportRecordBatch(value, a, s);
    _expectOk(
      py.call('check_batch(${a.address}, ${s.address})'),
      'record batch',
    );
  }

  final streamTable = _table(py.call('export_stream(${st.address})'));
  final reader = importRecordBatchStream(st);
  final batches = reader.toList();
  reader.close();
  _expect(batches.length == 3, 'stream: ${batches.length} batches');
  _expect(
    pa.Table.fromBatches(
      batches,
      schema: reader.schema,
    ).equals(streamTable, checkMetadata: true),
    'stream: Dart import differs',
  );
  for (final thread in ['0', '1']) {
    exportRecordBatchStream(batches, st, schema: reader.schema);
    _expectOk(
      py.call("check_stream(${st.address}, '$thread')"),
      'stream (thread $thread)',
    );
  }

  final chunkedExpected = _table(py.call('export_chunked(${st.address})'))
      .column(0);
  final chunked = importChunkedArray(st);
  _expect(
    chunked.equals(chunkedExpected) && chunked.chunks.length == 3,
    'chunked: Dart import differs',
  );
  exportChunkedArray(chunked, st);
  _expectOk(py.call('check_chunked(${st.address})'), 'chunked');

  // Released structs: both sides raise ArrowInvalid.
  for (final (what, call) in <(String, void Function())>[
    ('array', () => importArray(a, pa.int64())),
    ('schema', () => importType(s)),
    ('stream', () => importRecordBatchStream(st)),
  ]) {
    try {
      call();
      _expect(false, 'released $what: no error');
    } on pa.ArrowInvalid catch (error) {
      _expect(
        error.message.toString().startsWith('Cannot import released'),
        'released $what: ${error.message}',
      );
    }
  }
  final errors = py.call(
    'released_errors(${a.address}, ${s.address}, ${st.address})',
  );
  _expect(
    errors
        .split('\n')
        .every((e) => e.startsWith('ArrowInvalid: Cannot import released')),
    'PyArrow on released structs: $errors',
  );
  for (final p in [a.cast<Void>(), s.cast<Void>(), st.cast<Void>()]) {
    _free(p);
  }
}

/// Allocates garbage until [done] holds, so that finalizers run.
Future<bool> _collect(bool Function() done) async {
  final stop = DateTime.now().add(const Duration(seconds: 60));
  while (!done()) {
    if (DateTime.now().isAfter(stop)) return false;
    List.generate(200000, (i) => [i]);
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  return true;
}

/// Imports [iterations] PyArrow arrays and drops them; a sync function so
/// that no async frame keeps the last one.
void _importMany(
  _Python py,
  Pointer<CArrowArray> a,
  Pointer<CArrowSchema> s,
  int iterations,
) {
  var sum = 0;
  for (var i = 0; i < iterations; i++) {
    py.call('export_big(${a.address}, ${s.address})');
    sum += importArray(a, s).slice(i % 1000).length;
  }
  _expect(sum > 0, 'imports');
}

Future<void> _checkReleases(_Python py, int iterations) async {
  final a = _array();
  final s = _schema();
  // Imports of the earlier checks may still be waiting for collection.
  var rounds = 0;
  await _collect(() => ++rounds > 200);
  final baseline = int.parse(py.call('allocated()'));
  int allocated() => int.parse(py.call('allocated()'));
  _importMany(py, a, s, iterations);
  final released = await _collect(() => allocated() <= baseline);
  _expect(
    released,
    'PyArrow allocations stay at ${allocated()} after '
    '$iterations dropped imports, baseline $baseline',
  );

  // Each export copies 1 MB into native memory: a missed release would
  // grow the process by iterations MB.
  final big = pa.array(List.generate(1 << 17, (i) => i), type: pa.int64());
  exportArray(big, a, s);
  py.call('import_and_drop(${a.address}, ${s.address})');
  final rss = ProcessInfo.currentRss;
  for (var i = 0; i < iterations; i++) {
    exportArray(big, a, s);
    final call = i.isEven ? 'drop_in_thread' : 'import_and_drop';
    _expect(
      py.call('$call(${a.address}, ${s.address})') == '${1 << 17}',
      '$call length',
    );
  }
  final growth = (ProcessInfo.currentRss - rss) >> 20;
  _expect(growth < 64, 'RSS grew $growth MB over $iterations exports');
  _free(a.cast());
  _free(s.cast());
}

Future<void> main(List<String> arguments) async {
  final iterations = arguments.isEmpty ? 2000 : int.parse(arguments.single);
  final py = _startPython();
  final names = py.call('case_names()').split(',');
  for (final name in names) {
    try {
      _checkCase(py, name);
    } on Object catch (error) {
      _expect(false, '$name: $error');
    }
  }
  _checkTabular(py);
  await _checkReleases(py, iterations);
  stdout.writeln(
    '${names.length} cases, $_checks checks, ${_failures.length} failures',
  );
  for (final failure in _failures) {
    stdout.writeln('FAIL $failure');
  }
  exit(_failures.isEmpty ? 0 : 1);
}
