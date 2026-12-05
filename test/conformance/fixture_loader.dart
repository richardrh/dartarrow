/// Reads a fixture file relative to the package root on the VM, or fetches
/// it from the test server in a browser.
library;

export 'fixture_loader_vm.dart'
    if (dart.library.js_interop) 'fixture_loader_web.dart';
