import 'dart:io';

/// The text of [path], relative to the package root.
Future<String> loadFixture(String path) => File(path).readAsString();
