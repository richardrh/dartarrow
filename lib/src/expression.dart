part of 'core.dart';

// PyArrow's `pyarrow.compute.Expression`: a deferred compute call over the
// columns of a table or dataset, and what is known of its result from
// statistics.

/// A computation over the columns of a table or dataset, as PyArrow's
/// `compute.Expression`.
///
/// ```dart
/// import 'package:dartarrow/compute.dart' as pc;
///
/// table.filter((pc.field('price') > 10) & pc.field('city').isin(['Oslo']));
/// ```
///
/// Start from `pc.field` and combine with operators, the methods here, or any
/// element-wise function of `compute.dart`, which returns an expression when
/// given one. `==` compares identity as for any Dart object: use [equal] and
/// [notEqual] for the comparison per row.
sealed class Expression {
  const Expression._();

  /// The column [ref]: a name, an index, or a list of them that leads into
  /// struct columns.
  factory Expression.field(Object ref) {
    final path = ref is List<Object?> ? ref : [ref];
    if (path.isEmpty) {
      throw ArgumentError('nested field reference should be non-empty');
    }
    for (final part in path) {
      if (part is! String && part is! int) {
        throw ArrowTypeError(
          'field reference should be a name, an index or a list of them, '
          'not $part',
        );
      }
    }
    return _FieldExpression(List.unmodifiable(path.cast<Object>()));
  }

  /// The same [value] in every row.
  factory Expression.scalar(Object? value) =>
      _LiteralExpression(value is Scalar ? value : scalar(value));

  static Expression _of(Object? value) => switch (value) {
    Expression() => value,
    Array() || ChunkedArray() || Table() || RecordBatch() =>
      throw ArrowTypeError('only other expressions allowed as arguments'),
    _ => Expression.scalar(value),
  };

  static Expression _call(
    String name,
    List<Object?> args, [
    FunctionOptions? options,
  ]) {
    return _CallExpression(
      name,
      List.unmodifiable([for (final arg in args) _of(arg)]),
      options,
    );
  }

  Expression operator &(Object? other) => _call('and_kleene', [this, other]);
  Expression operator |(Object? other) => _call('or_kleene', [this, other]);
  Expression operator ~() => _call('invert', [this]);
  Expression operator +(Object? other) => _call('add_checked', [this, other]);
  Expression operator -(Object? other) =>
      _call('subtract_checked', [this, other]);
  Expression operator *(Object? other) =>
      _call('multiply_checked', [this, other]);
  Expression operator /(Object? other) =>
      _call('divide_checked', [this, other]);
  Expression operator <(Object? other) => _call('less', [this, other]);
  Expression operator <=(Object? other) => _call('less_equal', [this, other]);
  Expression operator >(Object? other) => _call('greater', [this, other]);
  Expression operator >=(Object? other) =>
      _call('greater_equal', [this, other]);

  /// Whether each value equals [other] (PyArrow's `==`).
  Expression equal(Object? other) => _call('equal', [this, other]);

  /// Whether each value differs from [other] (PyArrow's `!=`).
  Expression notEqual(Object? other) => _call('not_equal', [this, other]);

  /// Whether each value is null, counting NaN with [nanIsNull].
  Expression isNull({bool nanIsNull = false}) =>
      _call('is_null', [this], NullOptions(nanIsNull: nanIsNull));

  /// Whether each value is not null.
  Expression isValid() => _call('is_valid', [this]);

  /// Whether each value is NaN.
  Expression isNan() => _call('is_nan', [this]);

  /// Whether each value is one of [values], an array or list. A null among
  /// them matches nulls.
  Expression isin(Object values) => _call('is_in', [
    this,
  ], SetLookupOptions(values is Array ? values : array(values)));

  /// The values converted to [type]; see [Array.cast].
  Expression cast(DataType type, {bool safe = true}) => _call('cast', [
    this,
  ], safe ? CastOptions.safe(type) : CastOptions.unsafe(type));

  /// Whether [other] is the same computation.
  bool equals(Expression other);

  /// This expression over rows of [schema]: a Scalar if no column takes part.
  Object _evaluate(Schema schema, List<ChunkedArray> columns);

  Iterable<_FieldExpression> get _fields;

  /// Rewrites every part, leaves first.
  Expression _mapped(Expression Function(Expression) change);
}

/// Functions whose result does not follow the rows of their arguments one by
/// one.
const _notElementwise = {
  ..._scalarAggregates,
  'approximate_median', 'count_all', 'first_last', 'index', 'kurtosis', //
  'pivot_wider', 'skew', 'tdigest',
  'array_filter', 'array_sort_indices', 'array_take', 'cumulative_max',
  'cumulative_mean', 'cumulative_min', 'cumulative_prod',
  'cumulative_prod_checked', 'cumulative_sum', 'cumulative_sum_checked',
  'dictionary_encode', 'fill_null_backward', 'fill_null_forward',
  'indices_nonzero', 'inverse_permutation', 'list_flatten', 'mode',
  'pairwise_diff', 'pairwise_diff_checked', 'partition_nth_indices',
  'quantile', 'replace_with_mask', 'run_end_decode', 'run_end_encode',
  'unique', 'value_counts', 'winsorize',
  'drop_null', 'filter', 'list_parent_indices', 'rank', 'rank_normal',
  'rank_quantile', 'scatter', 'search_sorted', 'select_k_unstable',
  'sort_indices', 'take',
};

final class _FieldExpression extends Expression {
  const _FieldExpression(this.path) : super._();
  final List<Object> path;

  static String _part(Object part) =>
      part is int ? 'FieldPath($part)' : 'Name($part)';

  /// The index of each part of [path] in the fields it selects from.
  List<int> _resolve(Schema schema) {
    var fields = schema.fields;
    final out = <int>[];
    for (final part in path) {
      final matches = part is int
          ? [if (part >= 0 && part < fields.length) part]
          : [
              for (var i = 0; i < fields.length; i++)
                if (fields[i].name == part) i,
            ];
      if (matches.length != 1) {
        final ref = path.length > 1
            ? 'Nested(${[for (final p in path) 'FieldRef.${_part(p)}'].join(' ')})'
            : _part(part);
        throw ArrowInvalid(
          '${matches.isEmpty ? 'No match' : 'Multiple matches'} for '
          'FieldRef.$ref in $schema',
        );
      }
      out.add(matches.single);
      final type = fields[matches.single].type;
      fields = type is StructType ? type.fields : const [];
    }
    return out;
  }

  /// This field in [schema], or null without a single match.
  Field? _find(Schema schema) {
    try {
      final indices = _resolve(schema);
      return indices.length == 1
          ? schema.fields[indices.single]
          : Field('', _typeIn(schema));
    } on ArrowInvalid {
      return null;
    }
  }

  /// The type of this field in [schema].
  DataType _typeIn(Schema schema) {
    final indices = _resolve(schema);
    var type = schema.fields[indices.first].type;
    for (final i in indices.skip(1)) {
      type = (type as StructType).fields[i].type;
    }
    return type;
  }

  @override
  Object _evaluate(Schema schema, List<ChunkedArray> columns) {
    final indices = _resolve(schema);
    var column = columns[indices.first];
    for (final i in indices.skip(1)) {
      column = ChunkedArray._(
        List.unmodifiable([
          for (final chunk in column.chunks)
            _maskStructChild(
              chunk,
              chunk.children[i].slice(chunk.offset, chunk.length),
            ),
        ]),
        (column.type as StructType).fields[i].type,
      );
    }
    return column;
  }

  @override
  bool equals(Expression other) =>
      other is _FieldExpression && _listEquals(path, other.path);

  @override
  Iterable<_FieldExpression> get _fields => [this];

  @override
  Expression _mapped(Expression Function(Expression) change) => change(this);

  @override
  String toString() => switch (path) {
    [final String name] => name,
    [final int index] => 'FieldPath($index)',
    _ =>
      'FieldRef.Nested(${[for (final p in path) 'FieldRef.${_part(p)}'].join(' ')})',
  };
}

final class _LiteralExpression extends Expression {
  const _LiteralExpression(this.value) : super._();
  final Scalar value;

  @override
  Object _evaluate(Schema schema, List<ChunkedArray> columns) => value;

  @override
  bool equals(Expression other) =>
      other is _LiteralExpression &&
      other.value.type == value.type &&
      other.value.equals(value);

  @override
  Iterable<_FieldExpression> get _fields => const [];

  @override
  Expression _mapped(Expression Function(Expression) change) => change(this);

  @override
  String toString() => _literalText(value);
}

/// A scalar as Arrow C++ prints it.
String _literalText(Scalar value) {
  final type = value.type;
  if (!value.isValid) return 'null[$type]';
  final one = _arrayOf([value], type);
  switch (type) {
    case StructType(:final fields):
      return '{${[for (final (i, field) in fields.indexed) '${field.name}:${field.type} = ${_literalText(one.children[i][one.offset])}'].join(', ')}}';
    case ListType() || FixedSizeListType() || MapType():
      final items = _listElement(one, 0).toArrowString(skipNewLines: true);
      return '$type$items';
    case DictionaryType():
      final index = _dictionaryIndex(one._rawValue(0)!);
      return '${one.dictionary!.toArrowString()}[$index]';
    case Utf8Type():
      final escaped = (value.asDart()! as String)
          .replaceAll(r'\', r'\\')
          .replaceAll('"', r'\"');
      return '"$escaped"';
    default:
      final text = one.toArrowString(skipNewLines: true);
      final inner = text.substring(1, text.length - 1);
      return type is BinaryType || type is FixedSizeBinaryType
          ? '"$inner"'
          : inner;
  }
}

final class _CallExpression extends Expression {
  const _CallExpression(this.name, this.args, this.options) : super._();
  final String name;
  final List<Expression> args;
  final FunctionOptions? options;

  @override
  Object _evaluate(Schema schema, List<ChunkedArray> columns) {
    if (_notElementwise.contains(name)) {
      throw ArrowInvalid(
        'ExecuteScalarExpression cannot Execute non-scalar expression $this',
      );
    }
    return callFunction(name, [
      for (final arg in args) arg._evaluate(schema, columns),
    ], options);
  }

  @override
  bool equals(Expression other) =>
      other is _CallExpression &&
      name == other.name &&
      args.length == other.args.length &&
      _sameOptions(options, other.options) &&
      [for (var i = 0; i < args.length; i++) args[i].equals(other.args[i])]
          .every((same) => same);

  @override
  Iterable<_FieldExpression> get _fields => args.expand((arg) => arg._fields);

  @override
  Expression _mapped(Expression Function(Expression) change) => change(
    _CallExpression(
      name,
      List.unmodifiable([for (final arg in args) arg._mapped(change)]),
      options,
    ),
  );

  static const _infix = {
    'equal': '==',
    'not_equal': '!=',
    'less': '<',
    'less_equal': '<=',
    'greater': '>',
    'greater_equal': '>=',
    'and_kleene': 'and',
    'or_kleene': 'or',
  };

  @override
  String toString() {
    if (_infix[name] case final operator?) {
      return '(${args[0]} $operator ${args[1]})';
    }
    if (options case MakeStructOptions(:final fieldNames)
        when fieldNames.isNotEmpty) {
      return '{${[for (final (i, arg) in args.indexed) '${fieldNames[i]}=$arg'].join(', ')}}';
    }
    return '$name(${[...args, if (options != null) _describeOptions(options!)].join(', ')})';
  }
}

// ---------------------------------------------------------- evaluation --

/// The value of [expression] for each of [rows] rows.
ChunkedArray _evaluateColumn(
  Expression expression,
  Schema schema,
  List<ChunkedArray> columns,
  int rows,
) => switch (expression._evaluate(schema, columns)) {
  final Scalar value => ChunkedArray._(
    List.unmodifiable([if (rows > 0) repeat(value, rows)]),
    value.type,
  ),
  final Array value => ChunkedArray._(List.unmodifiable([value]), value.type),
  final value => value as ChunkedArray,
};

/// [filter] as a mask of [rows] rows.
ChunkedArray _evaluateFilter(
  Expression filter,
  Schema schema,
  List<ChunkedArray> columns,
  int rows,
) {
  final mask = _evaluateColumn(filter, schema, columns, rows);
  if (mask.type is! BooleanType) {
    throw ArrowTypeError(
      'Filter expression must evaluate to bool, but $filter evaluates to '
      '${mask.type}',
    );
  }
  return mask;
}

// -------------------------------------------------------------- pruning --

/// What is known of a field in some set of rows.
final class _Known {
  const _Known({this.min, this.max, this.nulls = true, this.values = true})
    : constant = null;

  /// Every row holds [value], which may be null.
  _Known.constant(Scalar this.constant)
    : min = constant.isValid ? constant : null,
      max = constant.isValid ? constant : null,
      nulls = !constant.isValid,
      values = constant.isValid;

  final Scalar? constant;

  /// Bounds of the valid values other than NaN, if known.
  final Scalar? min;
  final Scalar? max;

  /// Whether some row may be null, and whether some may be valid.
  final bool nulls;
  final bool values;
}

const _mayBeTrue = 1;
const _mayBeFalse = 2;
const _mayBeNull = 4;
const _mayBeAnything = 7;

/// Whether [filter] may be true for a row about which [known] holds; false
/// only if it cannot.
bool _mayMatch(Expression filter, _Known? Function(_FieldExpression) known) =>
    _outcomes(filter, known) & _mayBeTrue != 0;

/// The results [filter] may have, as a set of `_mayBe` bits.
int _outcomes(Expression filter, _Known? Function(_FieldExpression) known) {
  int bit(Object? value) => switch (value) {
    true => _mayBeTrue,
    false => _mayBeFalse,
    _ => _mayBeNull,
  };
  // With every field constant the filter has one value.
  final constants = {for (final field in filter._fields) field: known(field)};
  if (constants.values.every((k) => k?.constant != null)) {
    try {
      final result = filter
          ._mapped(
            (part) => part is _FieldExpression
                ? _LiteralExpression(known(part)!.constant!)
                : part,
          )
          ._evaluate(Schema(const []), const []);
      if (result is Scalar && result.type is BooleanType) {
        return bit(result.asDart());
      }
    } on Error {
      // The scan reports it.
    }
  }
  if (filter is _LiteralExpression) {
    return filter.value.type is BooleanType || !filter.value.isValid
        ? bit(filter.value.asDart())
        : _mayBeAnything;
  }
  if (filter is! _CallExpression) return _mayBeAnything;
  final args = filter.args;
  int combine(bool? Function(bool?, bool?) apply) {
    final left = _outcomes(args[0], known);
    final right = _outcomes(args[1], known);
    var out = 0;
    for (final x in [true, false, null]) {
      for (final y in [true, false, null]) {
        if (left & bit(x) != 0 && right & bit(y) != 0) out |= bit(apply(x, y));
      }
    }
    return out;
  }

  switch (filter.name) {
    case 'and_kleene':
      return combine(_Logic.andKleene.apply);
    case 'or_kleene':
      return combine(_Logic.orKleene.apply);
    case 'and':
      return combine(_Logic.and.apply);
    case 'or':
      return combine(_Logic.or.apply);
    case 'invert':
      final inner = _outcomes(args[0], known);
      return inner & _mayBeNull |
          (inner & _mayBeTrue) << 1 |
          (inner & _mayBeFalse) >> 1;
  }
  final flipped = args.length == 2 && args[0] is _LiteralExpression;
  final subject = args.isEmpty ? null : args[flipped ? 1 : 0];
  if (subject is! _FieldExpression) return _mayBeAnything;
  final k = known(subject);
  if (k == null) return _mayBeAnything;
  switch (filter.name) {
    case 'is_valid':
      return (k.values ? _mayBeTrue : 0) | (k.nulls ? _mayBeFalse : 0);
    case 'is_null':
      final nan = (filter.options as NullOptions?)?.nanIsNull ?? false;
      return (k.nulls || nan && k.values ? _mayBeTrue : 0) |
          (k.values ? _mayBeFalse : 0);
    case 'is_in':
      final options = filter.options! as SetLookupOptions;
      final set = _datum(options.valueSet);
      final values = set is ChunkedArray ? _combine(set) : set as Array;
      final valid = values.dropNull();
      var out = _mayBeFalse;
      if (k.nulls && !options.skipNulls && valid.length < values.length) {
        out |= _mayBeTrue;
      }
      if (k.values && valid.length <= 1000) {
        for (var i = 0; i < valid.length; i++) {
          out |= _compareKnown(_Comparison.equal, k, valid[i]) & _mayBeTrue;
        }
      } else if (k.values) {
        out |= _mayBeTrue;
      }
      return out;
  }
  if (args.length != 2) return _mayBeAnything;
  final literal = args[flipped ? 0 : 1];
  final op = _Comparison.values
      .where((op) => op.function == filter.name)
      .firstOrNull;
  if (op == null || literal is! _LiteralExpression) return _mayBeAnything;
  if (!literal.value.isValid) return _mayBeNull;
  return _compareKnown(
    !flipped
        ? op
        : switch (op) {
            _Comparison.less => _Comparison.greater,
            _Comparison.lessEqual => _Comparison.greaterEqual,
            _Comparison.greater => _Comparison.less,
            _Comparison.greaterEqual => _Comparison.lessEqual,
            _ => op,
          },
    k,
    literal.value,
  );
}

/// The results of comparing a field with the valid scalar [other].
int _compareKnown(_Comparison op, _Known known, Scalar other) {
  final nulls = known.nulls ? _mayBeNull : 0;
  if (!known.values) return nulls;
  const either = _mayBeTrue | _mayBeFalse;
  final (min, max) = (known.min, known.max);
  if (min == null || max == null) return nulls | either;
  // The order of a bound and [other], or null if one is NaN.
  int? order(Scalar bound) {
    if (callFunction('less', [bound, other]).asBool) return -1;
    if (callFunction('greater', [bound, other]).asBool) return 1;
    return callFunction('equal', [bound, other]).asBool ? 0 : null;
  }

  final int? low;
  final int? high;
  try {
    low = order(min);
    high = order(max);
  } on Error {
    // Types without a comparison: the scan reports that.
    return nulls | either;
  }
  if (low == null || high == null) return nulls | either;
  final single = low == 0 && high == 0;
  final (yes, no) = switch (op) {
    _Comparison.equal => (low <= 0 && high >= 0, !single),
    _Comparison.notEqual => (!single, low <= 0 && high >= 0),
    _Comparison.less => (low < 0, high >= 0),
    _Comparison.lessEqual => (low <= 0, high > 0),
    _Comparison.greater => (high > 0, low <= 0),
    _Comparison.greaterEqual => (high >= 0, low < 0),
  };
  // Bounds leave out NaN, which differs from everything.
  final nan = min.type is FloatingType && known.constant == null;
  return nulls |
      (yes || nan && op == _Comparison.notEqual ? _mayBeTrue : 0) |
      (no || nan && op != _Comparison.notEqual ? _mayBeFalse : 0);
}

extension on Object {
  bool get asBool => (this as Scalar).asDart() == true;
}

/// [options] as Arrow C++ prints it. Two options are the same if they print
/// the same, which holds the text of every value.
String _describeOptions(FunctionOptions options) {
  String quoted(String text) => '"$text"';
  String constant(String text) => text.toUpperCase();
  String typed(Object? value) {
    final one = value is Scalar ? value : scalar(value);
    return '${one.type}:${one.type is Utf8Type ? one.asDart() : _literalText(one)}';
  }

  String values(Object set) => switch (_datum(set)) {
    final Array a => '${a.type}:${a.toArrowString()}',
    final ChunkedArray a => '${a.type}:${a.toArrowString()}',
    final other => '$other',
  };
  final parts = switch (options) {
    NullOptions(:final nanIsNull) => {'nan_is_null': nanIsNull},
    RoundOptions(:final ndigits, :final roundMode) => {
      'ndigits': ndigits,
      'round_mode': constant(roundMode),
    },
    RoundToMultipleOptions(:final multiple, :final roundMode) => {
      'multiple': typed(multiple),
      'round_mode': constant(roundMode),
    },
    RoundBinaryOptions(:final roundMode) => {'round_mode': constant(roundMode)},
    ElementWiseAggregateOptions(:final skipNulls) => {'skip_nulls': skipNulls},
    SetLookupOptions(:final valueSet, :final skipNulls) => {
      'value_set': values(valueSet),
      'null_matching_behavior': skipNulls ? 'SKIP' : 'MATCH',
    },
    CastOptions() => {
      'to_type': options.targetType,
      'allow_int_overflow': options.allowIntOverflow,
      'allow_time_truncate': options.allowTimeTruncate,
      'allow_time_overflow': options.allowTimeOverflow,
      'allow_decimal_truncate': options.allowDecimalTruncate,
      'allow_float_truncate': options.allowFloatTruncate,
      'allow_invalid_utf8': options.allowInvalidUtf8,
    },
    ListSliceOptions() => {
      'start': options.start,
      'stop': options.stop ?? 'nullopt',
      'step': options.step,
      'return_fixed_size_list': switch (options.returnFixedSizeList) {
        null => 'nullopt',
        true => 1,
        false => 0,
      },
    },
    StructFieldOptions(:final indices) => {
      'field_ref':
          'FieldRef.${switch (indices) {
            [final String name] => 'Name($name)',
            _ when indices.every((i) => i is int) => 'FieldPath(${indices.join(' ')})',
            _ => 'Nested(${[for (final i in indices) 'FieldRef.${_FieldExpression._part(i)}'].join(' ')})',
          }}',
    },
    MapLookupOptions(:final queryKey, :final occurrence) => {
      'occurrence': constant(occurrence),
      'query_key': typed(queryKey),
    },
    PadOptions(:final width, :final padding, :final leanLeftOnOddPadding) => {
      'width': width,
      'padding': quoted(padding),
      'lean_left_on_odd_padding': leanLeftOnOddPadding,
    },
    TrimOptions(:final characters) => {'characters': quoted(characters)},
    SliceOptions(:final start, :final stop, :final step) => {
      'start': start,
      'stop': stop ?? _maxInt64,
      'step': step,
    },
    ReplaceSliceOptions(:final start, :final stop, :final replacement) => {
      'start': start,
      'stop': stop,
      'replacement': quoted(replacement),
    },
    MatchSubstringOptions(:final pattern, :final ignoreCase) => {
      'pattern': quoted(pattern),
      'ignore_case': ignoreCase,
    },
    ReplaceSubstringOptions() => {
      'pattern': quoted(options.pattern),
      'replacement': quoted(options.replacement),
      'max_replacements': options.maxReplacements ?? -1,
    },
    SplitOptions(:final maxSplits, :final reverse) => {
      'max_splits': maxSplits ?? -1,
      'reverse': reverse,
    },
    SplitPatternOptions(:final pattern, :final maxSplits, :final reverse) => {
      'pattern': quoted(pattern),
      'max_splits': maxSplits ?? -1,
      'reverse': reverse,
    },
    ExtractRegexOptions(:final pattern) ||
    ExtractRegexSpanOptions(:final pattern) => {'pattern': quoted(pattern)},
    Utf8NormalizeOptions(:final form) => {'form': form},
    ZeroFillOptions(:final width, :final padding) => {
      'width': width,
      'padding': quoted(padding),
    },
    JoinOptions(:final nullHandling, :final nullReplacement) => {
      'null_handling': constant(nullHandling),
      'null_replacement': quoted(nullReplacement),
    },
    DayOfWeekOptions(:final countFromZero, :final weekStart) => {
      'count_from_zero': countFromZero,
      'week_start': weekStart,
    },
    WeekOptions() => {
      'week_starts_monday': options.weekStartsMonday,
      'count_from_zero': options.countFromZero,
      'first_week_is_fully_in_year': options.firstWeekIsFullyInYear,
    },
    AssumeTimezoneOptions() => {
      'timezone': quoted(options.timezone),
      'ambiguous': 'AMBIGUOUS_${constant(options.ambiguous)}',
      'nonexistent': 'NONEXISTENT_${constant(options.nonexistent)}',
    },
    StrftimeOptions(:final format, :final locale) => {
      'format': quoted(format),
      'locale': quoted(locale),
    },
    StrptimeOptions(:final format, :final unit, :final errorIsNull) => {
      'format': quoted(format),
      'unit': unit == TimeUnit.second
          ? 'SECOND'
          : constant(unit.name).replaceFirst('SECOND', ''),
      'error_is_null': errorIsNull,
    },
    RoundTemporalOptions() => {
      'multiple': options.multiple,
      'unit': constant(options.unit),
      'week_starts_monday': options.weekStartsMonday,
      'ceil_is_strictly_greater': options.ceilIsStrictlyGreater,
      'calendar_based_origin': options.calendarBasedOrigin,
    },
    // Only functions that cannot be in an expression take the others.
    _ => {'options': options.runtimeType},
  };
  return '{${[for (final MapEntry(:key, :value) in parts.entries) '$key=$value'].join(', ')}}';
}

bool _sameOptions(FunctionOptions? a, FunctionOptions? b) =>
    a.runtimeType == b.runtimeType &&
    (a == null || _describeOptions(a) == _describeOptions(b!));
