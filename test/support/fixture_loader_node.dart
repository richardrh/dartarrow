import 'dart:js_interop';

@JS('require')
external _Fs _require(String module);

extension type _Fs(JSObject _) implements JSObject {
  external String readFileSync(String path, String encoding);
}

/// Reads a package-relative fixture file under Node (`dart test -p node`).
String readFixture(String path) => _require('fs').readFileSync(path, 'utf8');
