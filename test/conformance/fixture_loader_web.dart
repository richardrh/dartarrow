import 'dart:js_interop';

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external JSPromise<JSString> text();
}

/// The text of [path], relative to the package root, served by the browser
/// test runner. Test pages live under `test/`, so the path is resolved from
/// the package root URL.
Future<String> loadFixture(String path) async {
  final response = await _fetch('/$path'.toJS).toDart;
  if (!response.ok) throw StateError('Cannot fetch fixture $path');
  return (await response.text().toDart).toDart;
}
