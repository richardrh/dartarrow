import 'dart:js_interop';

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external JSPromise<JSString> text();
}

@JS('process')
external _Process? get _process;

extension type _Process._(JSObject _) implements JSObject {
  external _Fs getBuiltinModule(JSString name);
}

extension type _Fs._(JSObject _) implements JSObject {
  external JSString readFileSync(JSString path, JSString encoding);
}

/// The text of [path], relative to the package root: read from disk under
/// Node.js (the test runner's working directory), otherwise fetched from the
/// browser test server, which serves the package root.
Future<String> loadFixture(String path) async {
  final process = _process;
  if (process != null) {
    return process
        .getBuiltinModule('fs'.toJS)
        .readFileSync(path.toJS, 'utf8'.toJS)
        .toDart;
  }
  final response = await _fetch('/$path'.toJS).toDart;
  if (!response.ok) throw StateError('Cannot fetch fixture $path');
  return (await response.text().toDart).toDart;
}
