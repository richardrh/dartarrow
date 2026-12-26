// ByteMetadata looks String keys up by their UTF-8 bytes.
// ignore_for_file: collection_methods_unrelated_type

import 'dart:convert';

import 'package:dartarrow/ipc.dart' as ipc;
import 'package:test/test.dart';

// Generated independently with PyArrow 26, IpcWriteOptions(compression='lz4').
const _stream =
    '/////7AAAAAQAAAAAAAKAA4ABgAFAAgACgAAAAABBAAQAAAAAAAKAAwAAAAEAAgACgAAAEAAAAAEAAAAAQAAAAwAAAAIAAwABAAIAAgAAAAYAAAABAAAAAkAAABweWFycm93MjYAAAAGAAAAc291cmNlAAABAAAAFAAAABAAFAAIAAYABwAMAAAAEAAQAAAAAAABBRAAAAAcAAAABAAAAAAAAAAEAAAAdGV4dAAAAAAEAAQABAAAAP////+oAAAAFAAAAAAAAAAMABgABgAFAAgADAAMAAAAAAMEABwAAABoAAAAAAAAAAAAAAAMABwAEAAEAAgADAAMAAAAWAAAABwAAAAUAAAAAwAAAAAAAAAAAAAABAAEAAQAAAADAAAAAAAAAAAAAAAYAAAAAAAAABgAAAAAAAAAJwAAAAAAAABAAAAAAAAAACEAAAAAAAAAAAAAAAEAAAADAAAAAAAAAAEAAAAAAAAAAQAAAAAAAAAEIk0YYECCAQAAgAUAAAAAEAAAAAAAAAAEIk0YYECCEAAAgAAAAAAHAAAABwAAAAoAAAAAAAAAAAoAAAAAAAAABCJNGGBAggoAAIBHcsO8w59lQWRhAAAAAAAAAAAAAAD/////AAAAAA==';

void main() {
  test('public reader decodes independent PyArrow LZ4 stream', () {
    final table = ipc.openStream(base64Decode(_stream)).readAll();
    expect(table.numRows, 3);
    expect(utf8.decode(table.schema.metadata!['source']!), 'pyarrow26');
    expect(table.column(0).toDartList(), ['Grüße', null, 'Ada']);
  });
}
