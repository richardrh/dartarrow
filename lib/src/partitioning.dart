part of 'core.dart';

// PyArrow's `pyarrow.dataset.Partitioning`: column values kept in the paths
// of a dataset's files.

const _hiveNull = '__HIVE_DEFAULT_PARTITION__';

/// How to find the partitioning of a dataset: a [Partitioning], or a
/// [PartitioningFactory] that infers the types from the paths.
sealed class PartitioningSource {
  const PartitioningSource._();

  Partitioning _resolve(Iterable<String> paths);
}

/// Column values kept in the paths of files, as PyArrow's `Partitioning`.
sealed class Partitioning extends PartitioningSource {
  Partitioning._(this.schema, Map<String, Array>? dictionaries, this._decodes)
    : dictionaries = List.unmodifiable([
        for (final field in schema.fields) dictionaries?[field.name],
      ]),
      super._();

  /// The fields kept in paths.
  final Schema schema;

  /// The known values of each field of [schema], if any. A dictionary field
  /// needs them.
  final List<Array?> dictionaries;

  final bool _decodes;

  @override
  Partitioning _resolve(Iterable<String> paths) => this;

  /// The name and text of each value in [path], null for a null value.
  Iterable<(String, String?)> _keys(String path);

  /// The directory and file name prefix for [values], one text per field.
  /// Fields without a value are absent.
  (String, String) _join(Map<int, String?> values);

  /// What [path] says about every row of its file, such as
  /// `((year == 2024) and (city == "Oslo"))`.
  Expression parse(String path) {
    Expression? out;
    for (final (name, text) in _keys(path)) {
      final matches = schema.getAllFieldIndices(name);
      if (matches.length != 1) continue;
      final field = Expression.field(name);
      final part = text == null
          ? field.isNull()
          : field.equal(_value(matches.single, text));
      out = out == null ? part : out & part;
    }
    return out ?? Expression.scalar(true);
  }

  Scalar _value(int index, String text) {
    final type = schema.fields[index].type;
    final values = dictionaries[index];
    final target = type is DictionaryType ? type.valueType : type;
    final Array parsed;
    try {
      parsed = array([text]).cast(target);
    } on ArrowInvalid {
      throw ArrowInvalid("error parsing '$text' as scalar of type $target");
    }
    if (type is! DictionaryType) return parsed[0];
    if (values == null) {
      throw ArrowInvalid(
        'No dictionary provided for dictionary field '
        '${schema.fields[index].name}: $type',
      );
    }
    final at = _indexOf(values, parsed[0], null, null).asDart()! as int;
    if (at < 0) {
      throw ArrowInvalid(
        'Dictionary supplied for field ${schema.fields[index].name}: $type '
        "does not contain '$text'",
      );
    }
    final code = array([at], type: type.indexType);
    return Array._(
      type,
      1,
      0,
      code._physicalBuffers,
      const [],
      values.cast(type.valueType),
    )[0];
  }

  /// The directory and file name prefix for the values that [expression]
  /// gives to fields.
  (String, String) format(Expression expression) {
    final known = _constantsOf(expression);
    final values = <int, Scalar>{};
    for (final (i, field) in schema.fields.indexed) {
      if (known[field.name] case final value?) values[i] = value;
    }
    return _formatValues(values);
  }

  (String, String) _formatValues(Map<int, Scalar> values) => _join({
    for (final MapEntry(key: i, :value) in values.entries)
      i: value.isValid ? _text(schema.fields[i], value) : null,
  });

  String _text(Field field, Scalar value) {
    var one = _arrayOf([value], value.type);
    if (one.type is DictionaryType) one = _dictionaryDecode(one);
    final type = field.type;
    final target = type is DictionaryType ? type.valueType : type;
    try {
      if (one.type != target) one = one.cast(target);
    } on Error {
      throw ArrowTypeError(
        'Error converting scalar $value (of type ${value.type}) to a '
        'partition key for $field',
      );
    }
    if (one.type is ListType ||
        one.type is FixedSizeListType ||
        one.type is StructType) {
      throw ArrowNotImplementedError('Keys of type ${one.type}');
    }
    return one.cast(const Utf8Type())[0].asDart()! as String;
  }

  String _segment(String segment) =>
      _decodes ? _percentDecoded(segment) : segment;

  @override
  bool operator ==(Object other) =>
      other is Partitioning &&
      other.runtimeType == runtimeType &&
      other.schema == schema &&
      other._decodes == _decodes &&
      [
        for (var i = 0; i < dictionaries.length; i++)
          dictionaries[i] == null
              ? other.dictionaries[i] == null
              : other.dictionaries[i] != null &&
                    dictionaries[i]!.equals(other.dictionaries[i]!),
      ].every((same) => same);
  @override
  int get hashCode => Object.hash(runtimeType, schema, _decodes);
}

bool _segmentsAreUris(String segmentEncoding) => switch (segmentEncoding) {
  'uri' => true,
  'none' => false,
  _ => throw ArgumentError('Unknown segment encoding: $segmentEncoding'),
};

/// Replaces `%xx` by the byte it stands for, leaving other `%` as they are.
String _percentDecoded(String text) {
  if (!text.contains('%')) return text;
  final bytes = utf8.encode(text);
  final out = BytesBuilder();
  int digit(int at) => at < bytes.length
      ? int.tryParse(String.fromCharCode(bytes[at]), radix: 16) ?? -1
      : -1;
  for (var i = 0; i < bytes.length; i++) {
    final (high, low) = (digit(i + 1), digit(i + 2));
    if (bytes[i] == 0x25 && high >= 0 && low >= 0) {
      out.addByte(high << 4 | low);
      i += 2;
    } else {
      out.addByte(bytes[i]);
    }
  }
  try {
    return utf8.decode(out.takeBytes());
  } on FormatException {
    throw ArrowInvalid('Partition segment was not valid UTF-8: $text');
  }
}

String _percentEncoded(String text) => Uri.encodeComponent(text)
    .replaceAllMapped(
      RegExp(r"[!*'()]"),
      (m) => '%${m[0]!.codeUnitAt(0).toRadixString(16).toUpperCase()}',
    );

/// The directories of [path], without the file name.
List<String> _directories(String path) => [
  for (final part in _fsSplit(path).$1.split('/'))
    if (part.isNotEmpty) part,
];

/// A value per directory level: `2024/Oslo/data.parquet` for the fields
/// `year` and `city`.
final class DirectoryPartitioning extends Partitioning {
  /// [dictionaries] are the values of dictionary fields by name. With
  /// [segmentEncoding] `'uri'`, `%20` in a path reads as a space; `'none'`
  /// keeps it.
  DirectoryPartitioning(
    Schema schema, {
    Map<String, Array>? dictionaries,
    String segmentEncoding = 'uri',
  }) : super._(schema, dictionaries, _segmentsAreUris(segmentEncoding));

  /// Infers the types of [fieldNames]: int32 if all values are, or string.
  static PartitioningFactory discover({
    List<String>? fieldNames,
    bool inferDictionary = false,
    Schema? schema,
    String segmentEncoding = 'uri',
  }) {
    if (fieldNames == null && schema == null) {
      throw ArrowTypeError('Neither fieldNames nor schema was given');
    }
    return PartitioningFactory._(
      'directory',
      fieldNames ?? schema!.names,
      inferDictionary,
      schema,
      segmentEncoding,
    );
  }

  @override
  Iterable<(String, String?)> _keys(String path) sync* {
    final parts = _directories(path);
    for (var i = 0; i < parts.length && i < this.schema.length; i++) {
      yield (this.schema.fields[i].name, _segment(parts[i]));
    }
  }

  @override
  (String, String) _join(Map<int, String?> values) =>
      (_withoutGaps(this.schema, values).join('/'), '');
}

/// The texts of [values], which must start with the first field and leave
/// out none; a null value counts as absent.
List<String> _withoutGaps(Schema schema, Map<int, String?> values) {
  final out = <String>[];
  int? missing;
  for (var i = 0; i < schema.length; i++) {
    final text = values[i];
    if (text == null) {
      missing ??= i;
    } else if (missing != null) {
      throw ArrowInvalid(
        'No partition key for ${schema.fields[missing].name} but a key was '
        'provided subsequently for ${schema.fields[i].name}.',
      );
    } else {
      out.add(text);
    }
  }
  return out;
}

/// Values at the start of the file name: `2024_Oslo_data.parquet`.
final class FilenamePartitioning extends Partitioning {
  /// See [DirectoryPartitioning].
  FilenamePartitioning(
    Schema schema, {
    Map<String, Array>? dictionaries,
    String segmentEncoding = 'uri',
  }) : super._(schema, dictionaries, _segmentsAreUris(segmentEncoding));

  /// See [DirectoryPartitioning.discover].
  static PartitioningFactory discover({
    List<String>? fieldNames,
    bool inferDictionary = false,
    Schema? schema,
    String segmentEncoding = 'uri',
  }) {
    if (fieldNames == null && schema == null) {
      throw ArrowTypeError('Neither fieldNames nor schema was given');
    }
    return PartitioningFactory._(
      'filename',
      fieldNames ?? schema!.names,
      inferDictionary,
      schema,
      segmentEncoding,
    );
  }

  @override
  Iterable<(String, String?)> _keys(String path) sync* {
    final parts = path.substring(path.lastIndexOf('/') + 1).split('_');
    // What follows the last `_` is the file's own name.
    for (var i = 0; i < parts.length - 1 && i < this.schema.length; i++) {
      yield (this.schema.fields[i].name, _segment(parts[i]));
    }
  }

  @override
  (String, String) _join(Map<int, String?> values) {
    final parts = _withoutGaps(this.schema, values);
    return ('', parts.isEmpty ? '_' : '${parts.join('_')}_');
  }
}

/// A `name=value` directory per field, as Apache Hive and Spark write:
/// `year=2024/city=Oslo/data.parquet`.
final class HivePartitioning extends Partitioning {
  /// [nullFallback] is the value that stands for null. See
  /// [DirectoryPartitioning] for the rest.
  HivePartitioning(
    Schema schema, {
    Map<String, Array>? dictionaries,
    this.nullFallback = _hiveNull,
    String segmentEncoding = 'uri',
  }) : super._(schema, dictionaries, _segmentsAreUris(segmentEncoding));

  /// Finds the fields in the paths, with their types: int32 if all values
  /// are, or string.
  static PartitioningFactory discover({
    bool inferDictionary = false,
    String nullFallback = _hiveNull,
    Schema? schema,
    String segmentEncoding = 'uri',
  }) => PartitioningFactory._(
    'hive',
    null,
    inferDictionary,
    schema,
    segmentEncoding,
    nullFallback,
  );

  final String nullFallback;

  @override
  Iterable<(String, String?)> _keys(String path) sync* {
    for (final part in _directories(path)) {
      final at = part.indexOf('=');
      if (at < 0) continue;
      final value = _segment(part.substring(at + 1));
      yield (
        _segment(part.substring(0, at)),
        value == nullFallback ? null : value,
      );
    }
  }

  String _encoded(String text) => _decodes ? _percentEncoded(text) : text;

  @override
  (String, String) _join(Map<int, String?> values) => (
    [
      for (var i = 0; i < this.schema.length; i++)
        if (values.containsKey(i))
          '${_encoded(this.schema.fields[i].name)}='
              '${values[i] == null ? nullFallback : _encoded(values[i]!)}',
    ].join('/'),
    '',
  );

  @override
  bool operator ==(Object other) =>
      super == other &&
      (other as HivePartitioning).nullFallback == nullFallback;
  @override
  int get hashCode => Object.hash(super.hashCode, nullFallback);
}

/// A partitioning whose field types are found from the paths of a dataset;
/// made by [partitioning] or the `discover` methods.
final class PartitioningFactory extends PartitioningSource {
  const PartitioningFactory._(
    this._flavor,
    this._names,
    this._inferDictionary,
    this._schema,
    this._segmentEncoding, [
    this._nullFallback = _hiveNull,
  ]) : super._();

  final String _flavor;
  final List<String>? _names;
  final bool _inferDictionary;
  final Schema? _schema;
  final String _segmentEncoding;
  final String _nullFallback;

  Partitioning _make(Schema schema, [Map<String, Array>? dictionaries]) =>
      switch (_flavor) {
        'hive' => HivePartitioning(
          schema,
          dictionaries: dictionaries,
          nullFallback: _nullFallback,
          segmentEncoding: _segmentEncoding,
        ),
        'filename' => FilenamePartitioning(
          schema,
          dictionaries: dictionaries,
          segmentEncoding: _segmentEncoding,
        ),
        _ => DirectoryPartitioning(
          schema,
          dictionaries: dictionaries,
          segmentEncoding: _segmentEncoding,
        ),
      };

  @override
  Partitioning _resolve(Iterable<String> paths) {
    final reader = _make(
      Schema([
        for (final name in _names ?? const <String>[])
          Field(name, const Utf8Type()),
      ]),
    );
    final found = <String, Set<String>>{
      for (final name in _names ?? const <String>[]) name: {},
    };
    for (final path in paths) {
      for (final (name, text) in reader._keys(path)) {
        final values = found[name] ??= {};
        if (text != null) values.add(text);
      }
    }
    final dictionaries = <String, Array>{};
    final fields = <Field>[];
    for (final MapEntry(key: name, value: values) in found.entries) {
      final given = _schema?.getAllFieldIndices(name);
      if (given != null && given.length == 1) {
        final field = _schema!.fields[given.single];
        final type = field.type;
        if (values.isNotEmpty) {
          dictionaries[name] = array(values.toList())
              .cast(type is DictionaryType ? type.valueType : type);
        }
        continue;
      }
      if (values.isEmpty) {
        throw ArrowInvalid(
          "No non-null segments were available for field '$name'; couldn't "
          'infer type',
        );
      }
      var known = array(values.toList());
      try {
        known = known.cast(int32());
      } on ArrowInvalid {
        // Not all are integers.
      }
      dictionaries[name] = known;
      fields.add(
        Field(
          name,
          _inferDictionary ? DictionaryType(int32(), known.type) : known.type,
        ),
      );
    }
    return _make(_schema ?? Schema(fields), dictionaries);
  }
}

/// How files are partitioned, as `pyarrow.dataset.partitioning`.
///
/// [flavor] is null for directories (`2024/Oslo/`), `'hive'`
/// (`year=2024/city=Oslo/`) or `'filename'` (`2024_Oslo_`). [schema] gives
/// the fields with their types; with [fieldNames], or neither for Hive, the
/// types are found from the paths. [dictionaries] are the values of
/// dictionary fields by name.
PartitioningSource partitioning({
  Schema? schema,
  List<String>? fieldNames,
  String? flavor,
  Map<String, Array>? dictionaries,
}) {
  if (schema != null && fieldNames != null) {
    throw ArgumentError("Cannot specify both 'schema' and 'fieldNames'");
  }
  switch (flavor) {
    case null || 'filename':
      if (schema == null && fieldNames == null) {
        throw ArgumentError(
          'For the ${flavor ?? 'default directory'} flavor, need to specify a '
          'Schema or a list of field names',
        );
      }
      if (schema == null) {
        return flavor == null
            ? DirectoryPartitioning.discover(fieldNames: fieldNames)
            : FilenamePartitioning.discover(fieldNames: fieldNames);
      }
      return flavor == null
          ? DirectoryPartitioning(schema, dictionaries: dictionaries)
          : FilenamePartitioning(schema, dictionaries: dictionaries);
    case 'hive':
      if (fieldNames != null) {
        throw ArgumentError("Cannot specify 'fieldNames' for flavor 'hive'");
      }
      return schema == null
          ? HivePartitioning.discover()
          : HivePartitioning(schema, dictionaries: dictionaries);
    default:
      throw ArgumentError('Unsupported flavor');
  }
}

Partitioning _schemaPartitioning(Schema schema, String? flavor) =>
    partitioning(schema: schema, flavor: flavor) as Partitioning;

/// The fields that [expression] fixes to one value, by name.
Map<String, Scalar> _constantsOf(Expression expression) {
  final out = <String, Scalar>{};
  void visit(Expression part) {
    if (part is! _CallExpression) return;
    switch ((part.name, part.args)) {
      case ('and_kleene', _):
        part.args.forEach(visit);
      case (
        'equal',
        [
          _FieldExpression(path: [final String name]),
          final _LiteralExpression value,
        ],
      ):
        out.putIfAbsent(name, () => value.value);
      case ('is_null', [_FieldExpression(path: [final String name])]):
        out.putIfAbsent(name, () => scalar(null));
    }
  }

  visit(expression);
  return out;
}
