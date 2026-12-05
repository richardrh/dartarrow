// Replays tool/conformance/oracle_semantics.py cases (PyArrow 26 results) for
// construction coercions, inference, casts, time zones and error classes.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';

const _fixture = 'test/conformance/fixtures/semantics_pyarrow.json';

/// Deliberate extension: PyArrow has no integer to dictionary cast kernel.
final _integerToDictionary = RegExp(
  r'^(cast\.u?int\d+\.\d+\.dict\w+|castShape\.intToDict)$',
);

/// Unchecked (safe=false) casts whose PyArrow result is unspecified, so they
/// are not compared: out-of-range float to integer is undefined behaviour in
/// Arrow's C++ kernel (this package wraps modulo 2^bitWidth), out-of-range
/// float to decimal yields arbitrary digits (this package gives 0), and a
/// decimal narrowed beyond its precision keeps digits the type cannot hold
/// (this package raises ArrowInvalid).
final _unsafeUnspecified = RegExp(
  r'^cast\.(f(16|32|64)\.\d+\.(u?int\d+|dec\d+)|dec\d+\.\d+\.dec\d+)$',
);

/// Cases where this package deliberately differs from PyArrow 26.
final _deviations = <RegExp, String>{
  RegExp(r'^construct\.d64\.datetimePre1970$'):
      "PyArrow's date64 truncates a pre-1970 datetime toward the epoch day",
  RegExp(r'^construct\.t\w+\.(negInt|floatNeg|decimalNegFraction)$'):
      'PyArrow builds time values outside [0, 1 day) that fail validation',
  RegExp(r'^cast\.(int32\.0|int64\.[01])\.t(32|64)\w+$'):
      'PyArrow casts integers to time values outside [0, 1 day)',
  RegExp(r'^construct\.(list|struct)\.interval$'):
      'PyArrow reads MonthDayNano as a Python tuple',
  RegExp(r'^zoneLmt\.(Asia/Kathmandu|America/Sao_Paulo)$'):
      'package:timezone omits local mean time before the first transition',
};

/// Where `int` is a JavaScript number, whole doubles are ints, `DateTime`
/// keeps milliseconds and integers beyond 2^53 are BigInt: host inputs that
/// differ from Python's are not replayable there.
const _jsNumbers = identical(0, 0.0);

Future<void> main() async {
  final cases = jsonDecode(await loadFixture(_fixture)) as List<Object?>;
  final groups = <String, List<Map<String, Object?>>>{};
  for (final raw in cases) {
    final c = raw! as Map<String, Object?>;
    final id = c['id']! as String;
    (groups[id.substring(0, id.indexOf('.'))] ??= []).add(c);
  }
  for (final MapEntry(key: name, value: members) in groups.entries) {
    group(name, () {
      for (final c in members) {
        final input = c['input']! as Map<String, Object?>;
        final skip = _jsNumbers && !_webReplayable(input)
            ? 'host values differ under dart2js'
            : _deviations.entries
                  .where((e) => e.key.hasMatch(c['id']! as String))
                  .firstOrNull
                  ?.value;
        test(c['id']! as String, skip: skip, () {
          final expected = _canonical(c['expected']);
          if (_integerToDictionary.hasMatch(c['id']! as String)) {
            // Deliberate extension: PyArrow has no integer to dictionary
            // cast kernel; this package encodes the cast values.
            expect(expected, {'error': 'ArrowNotImplementedError'});
            expect(_run(() => _cast(input, true)), isNot(expected));
            return;
          }
          if (input['op'] == 'cast') {
            expect(_run(() => _cast(input, true)), expected, reason: 'safe');
            final unsafe = _canonical(c['unsafe']) ?? expected;
            if (!_unsafeUnspecified.hasMatch(c['id']! as String)) {
              expect(_run(() => _cast(input, false)), unsafe, reason: 'unsafe');
            }
          } else {
            expect(_run(() => _evaluate(input)), expected);
          }
        });
      }
    });
  }
}

/// Expected datatype descriptors in this package's own JSON spelling.
Object? _canonical(Object? value) {
  if (value is List) return [for (final item in value) _canonical(item)];
  if (value is! Map) return value;
  return {
    for (final MapEntry(:key, value: item) in value.entries)
      key: key == 'type' && item is Map
          ? _type(item).toJson()
          : _canonical(item),
  };
}

Map<String, Object?> _run(Object? Function() body) {
  try {
    return {'ok': body()};
  } on pa.ArrowNotImplementedError {
    return {'error': 'ArrowNotImplementedError'};
  } on pa.ArrowInvalid {
    return {'error': 'ArrowInvalid'};
  } on pa.ArrowTypeError {
    return {'error': 'ArrowTypeError'};
  } on RangeError {
    return {'error': 'RangeError'};
  } on ArgumentError {
    return {'error': 'ArgumentError'};
  } on Object catch (error) {
    return {'error': '${error.runtimeType}: $error'};
  }
}

bool _webReplayable(Object? input) {
  if (input is List) return input.every(_webReplayable);
  if (input is! Map) return true;
  if (input.containsKey('float')) {
    final value = _host(input) as num;
    return !(value.isFinite && value == value.truncateToDouble());
  }
  if (input.containsKey('int')) return false;
  if (input.containsKey('datetime')) {
    return (input['datetime']! as String).contains(RegExp(r'\.\d{3}\d*[1-9]'))
        ? false
        : true;
  }
  if (input['op'] == 'error') {
    return true;
  }
  return input.values.every(_webReplayable);
}

pa.DataType _type(Object? json) =>
    pa.DataType.fromJson(json! as Map<String, Object?>);

Object? _host(Object? tagged) {
  if (tagged is List) return [for (final value in tagged) _host(value)];
  if (tagged is! Map) return tagged;
  if (tagged.containsKey('int')) {
    final value = BigInt.parse(tagged['int']! as String);
    return value.isValidInt ? value.toInt() : value;
  }
  if (tagged.containsKey('float')) {
    final hex = tagged['float']! as String;
    final data = ByteData(8);
    for (var i = 0; i < 8; i++) {
      data.setUint8(i, int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16));
    }
    return data.getFloat64(0);
  }
  if (tagged.containsKey('bytes')) return _bytes(tagged['bytes']! as String);
  if (tagged.containsKey('decimal')) {
    return pa.DecimalValue.parse(tagged['decimal']! as String);
  }
  if (tagged.containsKey('datetime')) {
    return DateTime.parse(tagged['datetime']! as String);
  }
  if (tagged.containsKey('duration')) {
    return Duration(microseconds: tagged['duration']! as int);
  }
  if (tagged.containsKey('interval')) {
    final [months, days, nanos] = tagged['interval']! as List<Object?>;
    return pa.IntervalValue.monthDayNano(
      months! as int,
      days! as int,
      _host(nanos)!,
    );
  }
  if (tagged.containsKey('pairs')) {
    return [
      for (final [key, value] in (tagged['pairs']! as List).cast<List>())
        (_host(key), _host(value)),
    ];
  }
  if (tagged.containsKey('struct')) {
    return {
      for (final [name, value] in (tagged['struct']! as List).cast<List>())
        name! as String: _host(value),
    };
  }
  if (tagged.containsKey('scalar')) {
    return pa.scalar(_host(tagged['scalar']), type: _type(tagged['type']));
  }
  throw StateError('Unknown tag $tagged');
}

Uint8List _bytes(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Object _source(Map<String, Object?> input) => switch (input['op']) {
  'array' => _array(input),
  'slice' => (_source(input['source']! as Map<String, Object?>) as pa.Array)
      .slice(input['offset']! as int, input['length'] as int?),
  'chunked' => pa.chunkedArray([
    for (final chunk in input['chunks']! as List<Object?>)
      _source(chunk! as Map<String, Object?>),
  ]),
  _ => throw StateError('Unknown source ${input['op']}'),
};

pa.Array _array(Map<String, Object?> input) => pa.array(
  _host(input['values'])! as List<Object?>,
  type: input['type'] == null ? null : _type(input['type']),
  safe: input['safe'] as bool? ?? true,
);

Object? _cast(Map<String, Object?> input, bool safe) {
  final source = _source(input['source']! as Map<String, Object?>);
  final type = _type(input['type']);
  return switch (source) {
    pa.Array() => _arrayOutput(source.cast(type, safe: safe)),
    pa.ChunkedArray() => _chunkedOutput(source.cast(type, safe: safe)),
    _ => throw StateError('Unknown cast source'),
  };
}

Object? _evaluate(Map<String, Object?> input) {
  switch (input['op']) {
    case 'array':
      return _arrayOutput(_array(input));
    case 'scalar':
      final scalar = pa.scalar(
        _host(input['value']),
        type: _type(input['type']),
      );
      return _arrayOutput(pa.array([scalar]));
    case 'infer':
      return {
        'type': pa
            .inferType(_host(input['values'])! as List<Object?>)
            .toJson(),
      };
    case 'fromList':
      final rows = [
        for (final row in _host(input['rows'])! as List<Object?>)
          row! as Map<String, Object?>,
      ];
      final schema = input['schema'] == null
          ? null
          : pa.schema([
              for (final [name, type] in (input['schema']! as List).cast<List>())
                pa.field(name! as String, _type(type)),
            ]);
      if (input['kind'] == 'table') {
        final table = pa.Table.fromDartList(rows, schema: schema);
        return {
          'columns': [
            for (var i = 0; i < table.numColumns; i++)
              [table.schema.fields[i].name, _chunkedOutput(table.column(i))],
          ],
          'numRows': table.numRows,
        };
      }
      final batch = pa.RecordBatch.fromDartList(rows, schema: schema);
      return {
        'columns': [
          for (var i = 0; i < batch.numColumns; i++)
            [batch.schema.fields[i].name, _arrayOutput(batch.column(i))],
        ],
        'numRows': batch.numRows,
      };
    case 'error':
      _errorProbes[input['name']]!();
      return null;
  }
  throw StateError('Unknown op ${input['op']}');
}

Map<String, Object?> _arrayOutput(pa.Array array) {
  final type = array.type;
  // Struct scalars expose a name-keyed map, which collapses duplicate field
  // names; read such (unsliced) structs through their child arrays.
  if (type is pa.StructType &&
      array.offset == 0 &&
      type.fields.map((f) => f.name).toSet().length < type.fields.length) {
    return {
      'type': type.toJson(),
      'values': [
        for (var i = 0; i < array.length; i++)
          array[i].isValid
              ? [
                  for (var j = 0; j < type.fields.length; j++)
                    [type.fields[j].name, _scalar(array.children[j][i])],
                ]
              : null,
      ],
    };
  }
  return {
    'type': type.toJson(),
    'values': [for (final scalar in array.scalars) _scalar(scalar)],
  };
}

Map<String, Object?> _chunkedOutput(pa.ChunkedArray array) {
  final values = [for (final scalar in array.scalars) _scalar(scalar)];
  return {
    'chunks': [for (final chunk in array.chunks) chunk.length],
    'type': array.type.toJson(),
    'values': values,
  };
}

Object? _scalar(pa.Scalar scalar) {
  if (!scalar.isValid) return null;
  if (scalar is pa.DictionaryScalar) return _scalar(scalar.value);
  return _normalize(scalar.value, scalar.type);
}

Object? _normalize(Object? value, pa.DataType type) {
  if (value == null) return null;
  if (value is pa.Scalar) return _scalar(value);
  switch (type) {
    case pa.DictionaryType(:final valueType):
      return _normalize(value, valueType);
    case pa.RunEndEncodedType(:final valuesField):
      return _normalize(value, valuesField.type);
    case pa.BooleanType():
      return value;
    case pa.IntegerType():
      return value.toString();
    case pa.FloatingType():
      final number = (value as num).toDouble();
      if (number.isNaN) return 'nan';
      final data = ByteData(8)..setFloat64(0, number);
      return _hex(data.buffer.asUint8List());
    case pa.DecimalType():
      return (value as pa.DecimalValue).unscaled.toString();
    case pa.Utf8Type():
      return value;
    case pa.BinaryType() || pa.FixedSizeBinaryType():
      return _hex(value as List<int>);
    case pa.DateType() ||
        pa.TimeType() ||
        pa.TimestampType() ||
        pa.DurationType():
      return value.toString();
    case pa.IntervalType():
      final interval = value as pa.IntervalValue;
      return [
        interval.months,
        interval.days,
        interval.nanoseconds.toString(),
      ];
    case pa.MapType(:final keyField, :final valueField):
      return [
        for (final (key, item) in value as List<(Object?, Object?)>)
          [_normalize(key, keyField.type), _normalize(item, valueField.type)],
      ];
    case pa.ListType(:final field) || pa.FixedSizeListType(:final field):
      return [
        for (final item in value as List<Object?>) _normalize(item, field.type),
      ];
    case pa.StructType(:final fields):
      final map = value as Map<String, Object?>;
      return [
        for (final field in fields)
          [field.name, _normalize(map[field.name], field.type)],
      ];
    default:
      throw StateError('Cannot normalize $type');
  }
}

pa.Table _table() => pa.table({
  'a': [1],
  'b': [2],
});

final _errorProbes = <String, void Function()>{
  'arrayIndexHigh': () => pa.array([1, 2, 3])[5],
  'arrayIndexLow': () => pa.array([1, 2, 3])[-4],
  'chunkedIndex': () => pa.chunkedArray([
    [1],
    [2],
  ])[5],
  'chunkIndex': () => pa.chunkedArray([
    [1],
    [2],
  ]).chunk(5),
  'tableColumnIndex': () => _table().column(5),
  'tableColumnName': () => _table().column('x'),
  'tableColumnDuplicate': () => pa.Table.fromArrays(
    [
      pa.array([1]),
      pa.array([2]),
    ],
    names: ['a', 'a'],
  ).column('a'),
  'batchColumnIndex': () => pa.recordBatch({
    'a': [1],
  }).column(5),
  'batchColumnName': () => pa.recordBatch({
    'a': [1],
  }).column('x'),
  'schemaFieldName': () => _table().schema.field('x'),
  'schemaFieldIndex': () => _table().schema.field(5),
  'sliceNegativeOffset': () => pa.array([1, 2, 3]).slice(-1),
  'sliceNegativeLength': () => pa.array([1, 2, 3]).slice(0, -1),
  'tableSelectName': () => _table().select(['x']),
  'tableSelectIndex': () => _table().select([5]),
  'castIntToStruct': () =>
      pa.array([1]).cast(pa.struct([pa.field('a', pa.int8())])),
  'castIntToBinary': () => pa.array([1]).cast(pa.binary()),
  'scalarIntToString': () => pa.scalar(1, type: pa.string()),
  'scalarOverflow': () => pa.scalar(300, type: pa.int8()),
  'scalarCastParse': () => pa.scalar('x').cast(pa.int8()),
  'scalarCastUnsupported': () => pa.scalar(1).cast(pa.binary()),
  'chunkedEmptyNoType': () => pa.chunkedArray([]),
  'concatMixed': () => pa.concatArrays([
    pa.array([1]),
    pa.array(['a']),
  ]),
  'tableUnequal': () => pa.table({
    'a': [1],
    'b': [1, 2],
  }),
  'fromBuffersBadUtf8': () => pa.Array.fromBuffers(pa.string(), 1, [
    null,
    pa.Buffer(Uint8List.fromList([0, 0, 0, 0, 1, 0, 0, 0])),
    pa.Buffer(Uint8List.fromList([0xff])),
  ]),
  'fromBuffersBadUtf8Large': () => pa.Array.fromBuffers(pa.largeString(), 1, [
    null,
    pa.Buffer(Uint8List.fromList([...List.filled(8, 0), 1, ...List.filled(7, 0)])),
    pa.Buffer(Uint8List.fromList([0xc3])),
  ]),
};
