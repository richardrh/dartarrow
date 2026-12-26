/// Reading line-delimited JSON, as PyArrow's `pyarrow.json`. Import with a
/// prefix:
///
/// ```dart
/// import 'package:dartarrow/ndjson.dart' as json;
///
/// final table = json.readJson('events.jsonl');
/// ```
///
/// Each line holds one JSON object; its fields become columns whose types
/// are inferred (nested objects as structs, arrays as lists) or given by
/// [ParseOptions.explicitSchema]. Reading is single-threaded and
/// synchronous. Sources are a path, `File`, `Uint8List` or `Buffer`; paths
/// ending in `.gz`, `.lz4` or `.zst` are decompressed. Malformed JSON and
/// values that do not convert raise `ArrowInvalid`.
///
/// `package:dartarrow/json.dart` is this package's own lossless codec and
/// unrelated.
library dartarrow_ndjson;

import 'src/core.dart';

export 'src/core.dart' show JsonStreamingReader, openJson, readJson;

/// Options for reading, as `json.ReadOptions`.
typedef ReadOptions = JsonReadOptions;

/// Options for parsing, as `json.ParseOptions`.
typedef ParseOptions = JsonParseOptions;
