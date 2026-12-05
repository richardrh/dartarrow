import 'dart:io';

/// Reads a package-relative fixture file on the VM.
String readFixture(String path) => File(path).readAsStringSync();
