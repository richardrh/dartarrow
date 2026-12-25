import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;

/// The types that expression trees name.
final expressionTypes = <String, pa.DataType>{
  'int8': pa.int8(),
  'int16': pa.int16(),
  'int32': pa.int32(),
  'int64': pa.int64(),
  'float64': pa.float64(),
  'string': pa.string(),
  'date32': pa.date32(),
  'bool': pa.boolType(),
  'dict': pa.dictionary(pa.int32(), pa.string()),
  'timestamp': pa.timestamp('ms'),
};

/// The expression that `E` of tool/conformance/expressions.py makes of [tree].
pc.Expression expression(Object? tree) {
  final [op, ...args] = tree! as List<Object?>;
  pc.Expression at(int i) => expression(args[i]);
  return switch (op) {
    'field' => pc.field(args.length == 1 ? args.single! : args),
    'scalar' => pc.scalar(
      args.length == 1
          ? args.single
          : args.last == 'dict'
          ? pa.array([args.first], type: expressionTypes['dict'])[0]
          : args.last == 'timestamp' || args.last == 'date32'
          ? pa
                .array([
                  args.first,
                ], type: args.last == 'date32' ? pa.int32() : pa.int64())
                .cast(expressionTypes[args.last]!)[0]
          : pa.scalar(args.first, type: expressionTypes[args.last]),
    ),
    'isin' => at(0).isin(args[1]! as List),
    'is_null' => at(0).isNull(nanIsNull: args[1]! as bool),
    'is_valid' => at(0).isValid(),
    'is_nan' => at(0).isNan(),
    'cast' => at(0).cast(expressionTypes[args[1]]!, safe: args[2]! as bool),
    'call' => pc.callFunction(args.first! as String, [
      for (final arg in args.skip(1)) expression(arg),
    ]) as pc.Expression,
    '~' => ~at(0),
    '==' => at(0).equal(at(1)),
    '!=' => at(0).notEqual(at(1)),
    '<' => at(0) < at(1),
    '<=' => at(0) <= at(1),
    '>' => at(0) > at(1),
    '>=' => at(0) >= at(1),
    '&' => at(0) & at(1),
    '|' => at(0) | at(1),
    '+' => at(0) + at(1),
    '-' => at(0) - at(1),
    '*' => at(0) * at(1),
    '/' => at(0) / at(1),
    _ => throw StateError('$op'),
  };
}
