// Differential test against tool/conformance/oracle_types.py (PyArrow 26):
// printing, type introspection, `pyarrow.types` predicates and extension
// types. Inputs are PyArrow-written IPC streams.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/types.dart' as types;
import 'package:test/test.dart';

import 'conformance/fixture_loader.dart';
import 'support/arrow_error_class.dart';

/// The oracle's parameterized `MyExt` extension type.
final class MyExt extends pa.ExtensionType {
  MyExt([this.param = 0, pa.DataType? storage])
    : super('my.ext', storage ?? pa.int64());
  final int param;

  @override
  Uint8List serialize() => utf8.encode('$param');

  @override
  pa.ExtensionType deserialize(pa.DataType storageType, Uint8List serialized) =>
      MyExt(int.parse(utf8.decode(serialized)), storageType);
}

/// Cases that differ from PyArrow by documented design.
const _knownDifferences = <String, String>{
  'value_predicates.true': 'a Dart bool is not an int, unlike Python',
  // PyArrow's str() raises below microseconds (Python datetime); a Dart
  // toString prints all nine digits instead (test/printing_contract_test).
  'scalar.time64ns[0]': _nanosecondText,
  'scalar.time64ns[1]': _nanosecondText,
  'scalar.time64ns[3]': _nanosecondText,
  'scalar.ts_ns[0]': _nanosecondText,
  'scalar.ts_ns[2]': _nanosecondText,
  'scalar.ts_ns[3]': _nanosecondText,
  'scalar.ts_ns_utc[1]': _nanosecondText,
};

const _nanosecondText =
    'sub-microsecond scalars print instead of raising like PyArrow';
final _predicates = <String, bool Function(pa.DataType)>{
  'is_binary': types.isBinary,
  'is_binary_view': types.isBinaryView,
  'is_boolean': types.isBoolean,
  'is_date': types.isDate,
  'is_date32': types.isDate32,
  'is_date64': types.isDate64,
  'is_decimal': types.isDecimal,
  'is_decimal128': types.isDecimal128,
  'is_decimal256': types.isDecimal256,
  'is_decimal32': types.isDecimal32,
  'is_decimal64': types.isDecimal64,
  'is_dictionary': types.isDictionary,
  'is_duration': types.isDuration,
  'is_fixed_size_binary': types.isFixedSizeBinary,
  'is_fixed_size_list': types.isFixedSizeList,
  'is_float16': types.isFloat16,
  'is_float32': types.isFloat32,
  'is_float64': types.isFloat64,
  'is_floating': types.isFloating,
  'is_int16': types.isInt16,
  'is_int32': types.isInt32,
  'is_int64': types.isInt64,
  'is_int8': types.isInt8,
  'is_integer': types.isInteger,
  'is_interval': types.isInterval,
  'is_large_binary': types.isLargeBinary,
  'is_large_list': types.isLargeList,
  'is_large_list_view': types.isLargeListView,
  'is_large_string': types.isLargeString,
  'is_large_unicode': types.isLargeUnicode,
  'is_list': types.isList,
  'is_list_view': types.isListView,
  'is_map': types.isMap,
  'is_nested': types.isNested,
  'is_null': types.isNull,
  'is_primitive': types.isPrimitive,
  'is_run_end_encoded': types.isRunEndEncoded,
  'is_signed_integer': types.isSignedInteger,
  'is_string': types.isString,
  'is_string_view': types.isStringView,
  'is_struct': types.isStruct,
  'is_temporal': types.isTemporal,
  'is_time': types.isTime,
  'is_time32': types.isTime32,
  'is_time64': types.isTime64,
  'is_timestamp': types.isTimestamp,
  'is_uint16': types.isUint16,
  'is_uint32': types.isUint32,
  'is_uint64': types.isUint64,
  'is_uint8': types.isUint8,
  'is_unicode': types.isUnicode,
  'is_union': types.isUnion,
  'is_unsigned_integer': types.isUnsignedInteger,
};

Map<String, Object?> _accessors(pa.DataType t) => {
  if (t case pa.ListType(:final valueType, :final valueField)) ...{
    'value_type': '$valueType',
    'value_field': '$valueField',
  },
  if (t case pa.FixedSizeListType(
    :final valueType,
    :final valueField,
    :final listSize,
  )) ...{
    'value_type': '$valueType',
    'value_field': '$valueField',
    'list_size': listSize,
  },
  if (t case pa.StructType(:final names)) 'names': names,
  if (t case pa.MapType()) ...{
    'key_type': '${t.keyType}',
    'key_field': '${t.keyField}',
    'item_type': '${t.itemType}',
    'item_field': '${t.itemField}',
    'keys_sorted': t.keysSorted,
  },
  if (t case pa.DictionaryType()) ...{
    'value_type': '${t.valueType}',
    'index_type': '${t.indexType}',
    'ordered': t.ordered,
  },
  if (t case pa.UnionType()) ...{
    'mode': t.mode.name,
    'type_codes': t.typeCodes,
  },
  if (t case pa.RunEndEncodedType()) ...{
    'value_type': '${t.valueType}',
    'run_end_type': '${t.runEndType}',
  },
  if (t case pa.TimestampType()) ...{
    'unit': t.unit.shortName,
    'tz': t.timeZone,
  },
  if (t case pa.TimeType()) 'unit': t.unit.shortName,
  if (t case pa.DurationType()) 'unit': t.unit.shortName,
  if (t case pa.DecimalType()) ...{'precision': t.precision, 'scale': t.scale},
  if (t case pa.ExtensionType()) ...{
    'extension_name': t.extensionName,
    'storage_type': '${t.storageType}',
  },
  if (t case pa.OpaqueType()) ...{
    'type_name': t.typeName,
    'vendor_name': t.vendorName,
  },
};

/// Python `str()` of a host value from `asDart()`.
String _pyStr(Object? value) => value is String ? value : _pyRepr(value);
String _pyRepr(Object? value) => switch (value) {
  null => 'None',
  bool() => value ? 'True' : 'False',
  String() => "'$value'",
  Map() =>
    '{${value.entries.map((e) => '${_pyRepr(e.key)}: ${_pyRepr(e.value)}').join(', ')}}',
  List() => '[${value.map(_pyRepr).join(', ')}]',
  _ => '$value',
};

Map<String, Object?> _fieldSummary(pa.Field f) => {
  'field': '$f',
  'metadata': [
    for (final e
        in f.metadata?.entries ?? const <MapEntry<Uint8List, Uint8List>>[])
      [utf8.decode(e.key), utf8.decode(e.value)],
  ]..sort((a, b) => a[0].compareTo(b[0])),
};

Future<void> main() async {
  final doc = jsonDecode(
    await loadFixture('test/conformance/fixtures/types_pyarrow.json'),
  ) as Map<String, Object?>;
  final inputs = (doc['inputs']! as Map).cast<String, String>();
  final cases = (doc['cases']! as List).cast<Map<String, Object?>>();
  Uint8List bytes(String ref) => base64Decode(inputs[ref]!);
  pa.Table table(String ref) => ipc.openStream(bytes(ref)).readAll();
  pa.Schema schemaOf(String ref) => ipc.openStream(bytes(ref)).schema;

  bool myExtRegistered = false;
  void setMyExt(bool on) {
    if (on == myExtRegistered) return;
    on
        ? pa.registerExtensionType(MyExt())
        : pa.unregisterExtensionType('my.ext');
    myExtRegistered = on;
  }

  setUpAll(() => setMyExt(true));
  tearDownAll(() => setMyExt(false));

  pa.Array arrayOf(Map<String, Object?> input) {
    var a = table(input['data']! as String).columns.single.chunks.single;
    final slice = input['slice'] as List?;
    if (slice != null) a = a.slice(slice[0] as int, slice[1] as int);
    return a;
  }

  Object? run(Map<String, Object?> input) {
    final kw = (input['kwargs'] as Map?)?.cast<String, Object?>() ?? {};
    T arg<T>(String name, T fallback) => (kw[name] as T?) ?? fallback;
    switch (input['op']) {
      case 'type':
        final t = schemaOf(input['data']! as String).field(0).type;
        return switch (input['attr']) {
          null => '$t',
          'bit_width' => t.bitWidth,
          'byte_width' => t.byteWidth,
          'num_fields' => t.numFields,
          'num_buffers' => t.numBuffers,
          'has_variadic_buffers' => t.hasVariadicBuffers,
          'field' => '${t.field(input['index']! as int)}',
          'accessors' => _accessors(t),
          'predicates' => {
            for (final e in _predicates.entries) e.key: e.value(t),
          },
          'field_str' => '${pa.field('v', t)}',
          'field_by_name' => '${t.field(input['name']! as String)}',
          'indices' => [
            (t as pa.StructType).getFieldIndex(input['name']! as String),
            t.getAllFieldIndices(input['name']! as String),
          ],
          final attr => throw StateError('attr $attr'),
        };
      case 'value_predicates':
        final value = const {
          'true': true,
          'int': 1,
          'float': 1.5,
          'null': null,
          'string': 'x',
        }[input['value']];
        return {
          'is_boolean_value': types.isBooleanValue(value),
          'is_integer_value': types.isIntegerValue(value),
          'is_float_value': types.isFloatValue(value),
        };
      case 'field':
        final f = schemaOf(input['data']! as String).field(0);
        return input['attr'] == 'flatten'
            ? [for (final x in f.flatten()) '$x']
            : '$f';
      case 'schema':
        final s = schemaOf(input['data']! as String);
        return input['kwargs'] == null
            ? '$s'
            : s.toArrowString(
                truncateMetadata: arg('truncate_metadata', true),
                showFieldMetadata: arg('show_field_metadata', true),
                showSchemaMetadata: arg('show_schema_metadata', true),
                elementSizeLimit: arg('element_size_limit', 100),
              );
      case 'array':
        final a = arrayOf(input);
        if (input['index'] case final int i) return '${a[i]}';
        return input['kwargs'] == null
            ? '$a'
            : a.toArrowString(
                indent: arg('indent', 2),
                topLevelIndent: arg('top_level_indent', 0),
                window: arg('window', 10),
                containerWindow: arg('container_window', 2),
                skipNewLines: arg('skip_new_lines', false),
                elementSizeLimit: arg('element_size_limit', 100),
              );
      case 'chunked':
        final c = table(input['data']! as String).columns.single;
        return input['kwargs'] == null
            ? '$c'
            : c.toArrowString(
                indent: arg('indent', 0),
                window: arg('window', 5),
                containerWindow: arg('container_window', 2),
                skipNewLines: arg('skip_new_lines', false),
                elementSizeLimit: arg('element_size_limit', 100),
              );
      case 'table' || 'table_chunked' || 'batch':
        final data = input['data']! as String;
        final String Function({bool showMetadata, int previewCols}) render;
        final Object object;
        if (input['op'] == 'batch') {
          final b = ipc.openStream(bytes(data)).toList().single;
          object = b;
          render = b.toArrowString;
        } else {
          final t = table(data);
          object = t;
          render = t.toArrowString;
        }
        return input['kwargs'] == null
            ? '$object'
            : render(
                showMetadata: arg('show_metadata', false),
                previewCols: arg('preview_cols', 0),
              );
      case 'registry':
        setMyExt(false);
        final results = <String>[];
        for (final step in (input['steps']! as List).cast<List>()) {
          try {
            if (step[0] == 'register') {
              pa.registerExtensionType(
                step[1] == 'my.ext' ? MyExt() : pa.uuid(),
              );
            } else {
              pa.unregisterExtensionType(step[1] as String);
            }
            results.add('ok');
          } catch (e) {
            results.add(arrowErrorClass(e));
          }
        }
        setMyExt(true);
        return results;
      case 'ipc_field':
        setMyExt(input['register']! as bool);
        try {
          return _fieldSummary(schemaOf(input['data']! as String).field(0));
        } finally {
          setMyExt(true);
        }
      case 'from_storage':
        final storage = arrayOf({'data': input['storage']});
        return '${pa.Array.fromExtensionStorage(MyExt(input['param']! as int), storage).type}';
      case 'storage':
        final s = arrayOf(input).storage;
        return ['${s.type}', '$s'];
      case 'ext_scalar':
        final s = arrayOf(input)[input['index']! as int] as pa.ExtensionScalar;
        final value = s.value;
        final host = s.asDart();
        return {
          'value': value?.toString(),
          'value_type': value?.type.toString(),
          'as_py': host == null ? null : _pyStr(host),
          'valid': s.isValid,
        };
      case 'construct':
        return switch (input['name']) {
          'json_int8' => '${pa.jsonType(pa.int8())}',
          'json_view' => '${pa.jsonType(pa.stringView())}',
          'opaque_empty' => '${pa.opaque(pa.int8(), '', '')}',
          'eq_uuid' => pa.uuid() == pa.uuid(),
          'eq_json_storage' => pa.jsonType() == pa.jsonType(pa.largeString()),
          'eq_bool8' => pa.bool8() == pa.bool8(),
          'eq_opaque_names' =>
            pa.opaque(pa.int8(), 'a', 'b') == pa.opaque(pa.int8(), 'a', 'c'),
          'eq_opaque_storage' =>
            pa.opaque(pa.int8(), 'a', 'b') == pa.opaque(pa.int16(), 'a', 'b'),
          'eq_my_params' => MyExt(3) == MyExt(4),
          'eq_my_storage' => MyExt(3) == MyExt(3, pa.int32()),
          'eq_my_storage_type' => MyExt(3).equals(pa.int64()),
          'opaque_names' => [
            pa.opaque(pa.int8(), 't', 'v').typeName,
            pa.opaque(pa.int8(), 't', 'v').vendorName,
          ],
          final name => throw StateError('construct $name'),
        };
      default:
        throw StateError('op ${input['op']}');
    }
  }

  for (final c in cases) {
    final id = c['id']! as String;
    test(id, () {
      Object? actual;
      try {
        actual = {'ok': run((c['input']! as Map).cast<String, Object?>())};
      } catch (e) {
        actual = {'error': arrowErrorClass(e)};
      }
      expect(actual, c['expected']);
    }, skip: _knownDifferences[id]);
  }
}
