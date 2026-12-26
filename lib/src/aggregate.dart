part of 'core.dart';

// Aggregate functions, over whole columns and per group, and
// `Table.group_by`. A whole column is aggregated as a single group; the
// differences PyArrow makes between the two are marked `grouped`.

const _scalarAggregates = [
  'sum',
  'product',
  'mean',
  'min',
  'max',
  'min_max',
  'count',
  'count_distinct',
  'any',
  'all',
  'variance',
  'stddev',
  'first',
  'last',
];

const _groupedAggregates = [..._scalarAggregates, 'list', 'distinct', 'one'];

/// A one-row array: [name] over all of [data] (Array, ChunkedArray, Scalar).
Array _aggregateColumn(String name, Object data, FunctionOptions? options) {
  final chunks = switch (data) {
    Array() => [data],
    ChunkedArray(:final chunks) => chunks,
    _ => [
      _arrayOf([data], (data as Scalar).type),
    ],
  };
  final values = data is ChunkedArray ? _combine(data) : chunks.single;
  final type = values._storage;
  final result = _aggregate(
    name,
    values,
    Int32List(values.length),
    1,
    options,
    grouped: false,
  );
  final inDoubles = switch (name) {
    'sum' => type is FloatingType,
    'mean' => type is FloatingType || type is IntegerType,
    _ => false,
  };
  if (!inDoubles || !result._isValid(0)) return result;
  // Whole-column sums of doubles are pairwise within each chunk.
  var sum = 0.0;
  for (final chunk in chunks) {
    sum += _pairwiseSum(chunk);
  }
  final count = values.length - values.nullCount;
  return _fromFloat64s(
    float64(),
    Float64List.fromList([name == 'mean' ? sum / count : sum]),
    null,
  );
}

/// Floats, integers, booleans or decimals of [array] as doubles.
Float64List _doublesOf(Array array) {
  final type = array.type;
  if (type is FloatingType) return _float64s(array);
  if (type is DecimalType) {
    return Float64List.fromList([
      for (final value in _bigInts(array))
        _decimalToFloat(value, type.scale, 64),
    ]);
  }
  final numbers = _int64s(type is BooleanType ? array.cast(uint8()) : array);
  final signed = type is! IntegerType || type.signed;
  final out = Float64List(numbers.length);
  for (var i = 0; i < out.length; i++) {
    final value = numbers[i];
    out[i] = signed || value >= 0
        ? value.toDouble()
        : BigInt.from(value).toUnsigned(64).toDouble();
  }
  return out;
}

/// Arrow's `SumArray`: blocks of 16 values within each run of valid slots,
/// summed as a binary tree. Reproduced so that results match to the last bit.
double _pairwiseSum(Array array) {
  const blockSize = 16;
  final values = _doublesOf(array);
  final bits = array._physicalBuffers[0];
  final sums = Float64List(values.length.bitLength + 1);
  var mask = 0;
  var root = 0;
  void reduce(double block) {
    var level = 0;
    var levelMask = 1;
    sums[0] += block;
    mask ^= levelMask;
    while (mask & levelMask == 0) {
      final carried = sums[level];
      sums[level] = 0;
      level++;
      levelMask <<= 1;
      sums[level] += carried;
      mask ^= levelMask;
    }
    if (level > root) root = level;
  }

  bool valid(int i) => bits == null || _bitAt(bits, array.offset + i);
  var i = 0;
  while (i < values.length) {
    if (!valid(i)) {
      i++;
      continue;
    }
    var end = i;
    while (end < values.length && valid(end)) {
      end++;
    }
    while (i < end) {
      final stop = math.min(i + blockSize, end);
      var block = 0.0;
      for (; i < stop; i++) {
        block += values[i];
      }
      reduce(block);
    }
  }
  for (var level = 1; level <= root; level++) {
    sums[level] += sums[level - 1];
  }
  return sums[root];
}

/// Whether PyArrow has `min`, `max`, `list` and `one` kernels for [t].
bool _isOrderable(DataType t) =>
    t is NullType ||
    t is BooleanType ||
    _isInteger(t) ||
    _isWideFloat(t) ||
    _isWideDecimal(t) ||
    _isInstant(t) ||
    t is TimeType ||
    _isBytes(t) && !_isView(t);

bool _isDistinguishable(DataType t, {required bool grouped}) {
  if (t is ExtensionType || t is RunEndEncodedType) return false;
  if (_childFields(t).isNotEmpty) return false;
  return grouped || t is! NullType && t is! DictionaryType && !_isView(t);
}

bool _hasAggregateKernel(String name, DataType t, {required bool grouped}) =>
    switch (name) {
      'count' => true,
      'count_distinct' => _isDistinguishable(t, grouped: grouped),
      'distinct' => _isDistinguishable(t, grouped: true) && !_isView(t),
      'any' || 'all' => t is BooleanType,
      'variance' ||
      'stddev' => _isInteger(t) || _isWideFloat(t) || t is DecimalType,
      'sum' || 'product' || 'mean' =>
        t is NullType ||
            t is BooleanType ||
            _isInteger(t) ||
            _isWideFloat(t) ||
            _isWideDecimal(t),
      'first' ||
      'last' => _isOrderable(t) && t is! NullType && t is! DecimalType,
      _ => _isOrderable(t),
    };

/// One row per group: aggregate [name] over the slots of [values] whose
/// entry in [groups] is that group, of [count] groups.
Array _aggregate(
  String name,
  Array values,
  Int32List groups,
  int count,
  FunctionOptions? options, {
  required bool grouped,
}) {
  final type = values.type;
  if (!_hasAggregateKernel(name, type, grouped: grouped)) {
    throw _noKernel(grouped ? 'hash_$name' : name, [type]);
  }
  switch (name) {
    case 'count' || 'count_distinct' || 'distinct':
      final mode = _countMode(name, options);
      return name == 'count'
          ? _countRows(values, groups, count, mode)
          : _distinctPerGroup(name, values, groups, count, mode);
    case 'list':
      return _listPerGroup(values, groups, count, null);
  }
  final (skipNulls, minCount, ddof) = switch (options) {
    null => (true, name == 'variance' || name == 'stddev' ? 0 : 1, 0),
    ScalarAggregateOptions(:final skipNulls, :final minCount) => (
      skipNulls,
      minCount,
      0,
    ),
    VarianceOptions(:final skipNulls, :final minCount, :final ddof)
        when name == 'variance' || name == 'stddev' =>
      (skipNulls, minCount, ddof),
    _ => throw _wrongOptions(name, options),
  };

  final valid = Int64List(count);
  final hasNull = Uint8List(count);
  for (var i = 0; i < groups.length; i++) {
    if (values._isValid(i)) {
      valid[groups[i]]++;
    } else {
      hasNull[groups[i]] = 1;
    }
  }
  bool missing(int g) => valid[g] < minCount || !skipNulls && hasNull[g] == 1;
  Uint8List? validity(bool Function(int) isMissing) {
    final out = Uint8List((count + 7) ~/ 8);
    var nulls = false;
    for (var g = 0; g < count; g++) {
      if (isMissing(g)) {
        nulls = true;
      } else {
        out[g >> 3] |= 1 << (g & 7);
      }
    }
    return nulls ? out : null;
  }

  switch (name) {
    case 'any' || 'all':
      // One decisive value settles the result, even beside nulls.
      final decisive = name == 'any';
      final settled = Uint8List(count);
      for (var i = 0; i < groups.length; i++) {
        final value = (values._rawValue(i) as _BooleanValue?)?.value;
        if (value == decisive) settled[groups[i]] = 1;
      }
      return _booleans(
        count,
        validity(
          (g) =>
              valid[g] < minCount ||
              !skipNulls && hasNull[g] == 1 && settled[g] == 0,
        ),
        (g) => (settled[g] == 1) == decisive,
      );
    case 'variance' || 'stddev':
      return _fromFloat64s(
        float64(),
        _variances(values, groups, valid, ddof, name == 'stddev'),
        validity((g) => missing(g) || valid[g] <= ddof),
      );
    case 'sum' || 'product' || 'mean':
      return _totals(name, values, groups, valid, validity(missing));
    case 'min_max':
      Array side(String name) =>
          _aggregate(name, values, groups, count, options, grouped: grouped);
      return Array.fromStructArrays(
        [side('min'), side('max')],
        names: ['min', 'max'],
      );
  }

  // The rest selects one row per group.
  final rows = List<int?>.filled(count, null);
  switch (name) {
    case 'one':
      for (var i = 0; i < groups.length; i++) {
        if (values._isValid(i)) rows[groups[i]] ??= i;
      }
      return _takeArray(values, rows);
    case 'first' || 'last':
      for (var k = 0; k < groups.length; k++) {
        final i = name == 'first' ? k : groups.length - 1 - k;
        if (skipNulls && !values._isValid(i)) continue;
        rows[groups[i]] ??= i;
      }
    default:
      final key = _sortKeys(values).single;
      final sign = name == 'min' ? 1 : -1;
      for (var i = 0; i < groups.length; i++) {
        if (key.classes[i] == 2) continue;
        final best = rows[groups[i]];
        // NaN only wins when there is nothing else.
        if (best == null ||
            key.classes[i] < key.classes[best] ||
            key.classes[i] == 0 &&
                key.classes[best] == 0 &&
                sign * key.compare(i, best) < 0) {
          rows[groups[i]] = i;
        }
      }
      if (!skipNulls) {
        for (var g = 0; g < count; g++) {
          if (hasNull[g] == 1) rows[g] = null;
        }
      }
  }
  if (!grouped) {
    for (var g = 0; g < count; g++) {
      if (valid[g] < minCount) rows[g] = null;
    }
  }
  return _takeArray(values, rows);
}

ArrowTypeError _wrongOptions(String name, FunctionOptions? options) =>
    ArrowTypeError("Function '$name' does not take ${options.runtimeType}");

/// Whether valid and null slots count.
(bool, bool) _countMode(String name, FunctionOptions? options) {
  if (options != null && options is! CountOptions) {
    throw _wrongOptions(name, options);
  }
  final mode = options is CountOptions ? options.mode : 'only_valid';
  return switch (mode) {
    'only_valid' => (true, false),
    'only_null' => (false, true),
    'all' => (true, true),
    _ => throw ArgumentError('"$mode" is not a valid count mode'),
  };
}

Array _countRows(Array values, Int32List groups, int count, (bool, bool) mode) {
  final (countValid, countNull) = mode;
  final counts = Int64List(count);
  for (var i = 0; i < groups.length; i++) {
    if (values._isValid(i) ? countValid : countNull) counts[groups[i]]++;
  }
  return _fromInt64s(int64(), counts, null);
}

/// `distinct` lists, or their lengths for `count_distinct`, with values in
/// order of first occurrence.
Array _distinctPerGroup(
  String name,
  Array values,
  Int32List groups,
  int count,
  (bool, bool) mode,
) {
  final (keepValid, keepNull) = mode;
  final keyAt = _hashKeys(values);
  final ids = <Object, int>{};
  final seen = <int>{};
  final rows = <int>[];
  for (var i = 0; i < groups.length; i++) {
    final key = keyAt(i);
    if (identical(key, _nullKey) ? !keepNull : !keepValid) continue;
    final id = ids[key] ??= ids.length;
    if (seen.add(id * count + groups[i])) rows.add(i);
  }
  if (name == 'distinct') return _listPerGroup(values, groups, count, rows);
  final counts = Int64List(count);
  for (final i in rows) {
    counts[groups[i]]++;
  }
  return _fromInt64s(int64(), counts, null);
}

/// The values of each group (only those at [rows] if given) as a list.
Array _listPerGroup(
  Array values,
  Int32List groups,
  int count,
  List<int>? rows,
) {
  final total = rows?.length ?? groups.length;
  int rowAt(int k) => rows == null ? k : rows[k];
  final offsets = List.filled(count + 1, 0);
  for (var k = 0; k < total; k++) {
    offsets[groups[rowAt(k)] + 1]++;
  }
  for (var g = 0; g < count; g++) {
    offsets[g + 1] += offsets[g];
  }
  final next = offsets.toList();
  final order = List.filled(total, 0);
  for (var k = 0; k < total; k++) {
    order[next[groups[rowAt(k)]]++] = rowAt(k);
  }
  return _owned(
    ListType(Field('item', values.type)),
    count,
    [null, _offsetsBytes(offsets, 4)],
    [_takeArray(values, order)],
  );
}

/// `sum`, `product` and `mean`: int64, uint64 (also for booleans) or double
/// totals, and decimals of the input scale.
Array _totals(
  String name,
  Array values,
  Int32List groups,
  Int64List valid,
  Uint8List? validity,
) {
  final type = values.type;
  final count = valid.length;
  final product = name == 'product';
  final mean = name == 'mean';
  if (type is NullType) {
    if (mean) {
      final nans = Float64List(count)..fillRange(0, count, double.nan);
      return _fromFloat64s(float64(), nans, validity);
    }
    final units = Int64List(count)..fillRange(0, count, product ? 1 : 0);
    return _fromInt64s(int64(), units, validity);
  }
  if (type is DecimalType) {
    final totals = List.filled(count, product ? BigInt.one : BigInt.zero);
    final unit = BigInt.from(10).pow(type.scale.abs());
    if (product) {
      // The first factor needs no rescaling, nor does the empty product 1.
      totals.fillRange(0, count, type.scale > 0 ? unit : BigInt.one);
    }
    final numbers = _bigInts(values);
    for (var i = 0; i < groups.length; i++) {
      if (!values._isValid(i)) continue;
      final g = groups[i];
      if (!product) {
        totals[g] += numbers[i];
      } else if (type.scale >= 0) {
        totals[g] = _divideRounded(totals[g] * numbers[i], unit);
      } else {
        totals[g] = totals[g] * numbers[i] * unit;
      }
    }
    if (mean) {
      for (var g = 0; g < count; g++) {
        if (valid[g] > 0) {
          totals[g] = _divideRounded(totals[g], BigInt.from(valid[g]));
        }
      }
    }
    return _fromBigInts(
      name == 'sum'
          ? DecimalType(
              type.bitWidth == 256 ? 76 : 38,
              type.scale,
              bitWidth: type.bitWidth,
            )
          : type,
      totals,
      validity,
    );
  }
  if (type is FloatingType || mean) {
    final totals = Float64List(count);
    if (product) totals.fillRange(0, count, 1);
    final numbers = _doublesOf(values);
    for (var i = 0; i < groups.length; i++) {
      if (!values._isValid(i)) continue;
      if (product) {
        totals[groups[i]] *= numbers[i];
      } else {
        totals[groups[i]] += numbers[i];
      }
    }
    if (mean) {
      for (var g = 0; g < count; g++) {
        totals[g] /= valid[g];
      }
    }
    return _fromFloat64s(float64(), totals, validity);
  }
  final numbers = _int64s(type is BooleanType ? values.cast(uint8()) : values);
  final totals = Int64List(count);
  if (product) totals.fillRange(0, count, 1);
  for (var i = 0; i < groups.length; i++) {
    if (!values._isValid(i)) continue;
    if (product) {
      totals[groups[i]] *= numbers[i];
    } else {
      totals[groups[i]] += numbers[i];
    }
  }
  final signed = type is IntegerType && type.signed;
  return _fromInt64s(signed ? int64() : uint64(), totals, validity);
}

/// Division rounding halves away from zero.
BigInt _divideRounded(BigInt value, BigInt divisor) {
  final quotient = value ~/ divisor;
  final rest = value.remainder(divisor).abs();
  if (rest * BigInt.two < divisor) return quotient;
  return quotient + BigInt.from(value.sign);
}

Float64List _variances(
  Array values,
  Int32List groups,
  Int64List valid,
  int ddof,
  bool root,
) {
  final numbers = _doublesOf(values);
  final means = Float64List(valid.length);
  for (var i = 0; i < groups.length; i++) {
    if (values._isValid(i)) means[groups[i]] += numbers[i];
  }
  for (var g = 0; g < means.length; g++) {
    means[g] /= valid[g];
  }
  final squares = Float64List(valid.length);
  for (var i = 0; i < groups.length; i++) {
    if (!values._isValid(i)) continue;
    final deviation = numbers[i] - means[groups[i]];
    squares[groups[i]] += deviation * deviation;
  }
  for (var g = 0; g < squares.length; g++) {
    final variance = squares[g] / (valid[g] - ddof);
    squares[g] = root ? math.sqrt(variance) : variance;
  }
  return squares;
}

// ---------------------------------------------------------- group_by --

/// Rows of a table grouped by key columns, as PyArrow's `TableGroupBy`;
/// created by [Table.groupBy].
final class TableGroupBy {
  TableGroupBy._(this._table, this.keys);

  final Table _table;

  /// The names of the key columns.
  final List<String> keys;

  /// One row per distinct key, in order of first occurrence: the key columns
  /// followed by one column per aggregation, as PyArrow's `aggregate`.
  ///
  /// An aggregation is a `(column, function)` or
  /// `(column, function, options)` record, such as `('price', 'sum')` or
  /// `('price', 'count', CountOptions(mode: 'all'))`, and names its result
  /// `price_sum`. The functions are `sum`, `product`, `mean`, `min`, `max`,
  /// `min_max`, `count`, `count_distinct`, `any`, `all`, `variance`,
  /// `stddev`, `first`, `last`, `list`, `distinct` and `one`; `count_all`
  /// takes the column `[]`. Null keys form a group.
  Table aggregate(List<Object> aggregations) {
    final requests = [
      for (final aggregation in aggregations)
        switch (aggregation) {
          (final Object column, final String function) => (
            column,
            function,
            null,
          ),
          (
            final Object column,
            final String function,
            final FunctionOptions? options,
          ) =>
            (column, function, options),
          _ => throw ArgumentError(
            'Aggregations must be (column, function) or (column, function, '
            'options) records, got $aggregation',
          ),
        },
    ];
    for (final (_, function, _) in requests) {
      if (function != 'count_all' && !_groupedAggregates.contains(function)) {
        throw ArgumentError('No function registered with name: hash_$function');
      }
    }
    final keyColumns = [for (final key in keys) _combine(_column(key))];
    final (groups, firstRows) = _groupRows(keyColumns, _table.numRows);
    final fields = <Field>[];
    final arrays = <Array>[];
    for (var k = 0; k < keys.length; k++) {
      fields.add(Field(keys[k], keyColumns[k].type));
      arrays.add(_takeArray(keyColumns[k], firstRows));
    }
    for (final (column, function, options) in requests) {
      final Array result;
      if (function == 'count_all') {
        if (column is! List || column.isNotEmpty) {
          throw ArgumentError("'count_all' takes no column: use []");
        }
        final counts = Int64List(firstRows.length);
        for (final group in groups) {
          counts[group]++;
        }
        result = _fromInt64s(int64(), counts, null);
        fields.add(Field(function, result.type));
      } else {
        final name = switch (column) {
          final String name => name,
          [final String name] => name,
          _ => throw ArgumentError(
            "'$function' takes one column name, got $column",
          ),
        };
        final values = _column(name);
        result = keys.isEmpty
            ? _aggregateColumn(function, values, options)
            : _aggregate(
                function,
                _combine(values),
                groups,
                firstRows.length,
                options,
                grouped: true,
              );
        fields.add(Field('${name}_$function', result.type));
      }
      arrays.add(result);
    }
    final rows = firstRows.length;
    return Table._(Schema(fields), [
      for (final array in arrays)
        ChunkedArray._(List.unmodifiable([if (rows > 0) array]), array.type),
    ], rows);
  }

  ChunkedArray _column(String name) {
    final matches = _table.schema.getAllFieldIndices(name);
    if (matches.length != 1) {
      throw ArrowInvalid(
        '${matches.isEmpty ? 'No match' : 'Multiple matches'} for '
        'FieldRef.Name($name) in ${_table.schema}',
      );
    }
    return _table.columns[matches.single];
  }
}

/// The group of every row, numbered by first occurrence, and each group's
/// first row. Without [keys] all rows form one group, even if there are none.
(Int32List, List<int>) _groupRows(List<Array> keys, int rows) {
  final groups = Int32List(rows);
  if (keys.isEmpty) return (groups, [0]);
  var firstRows = <int>[];
  for (var k = 0; k < keys.length; k++) {
    final key = keys[k];
    if (!_isDistinguishable(key.type, grouped: true)) {
      throw ArrowNotImplementedError('Keys of type ${key.type}');
    }
    final byteIds = _byteValueIds(key)?.$1;
    final keyAt = byteIds == null ? _hashKeys(key) : null;
    final ids = <Object, int>{};
    final previous = firstRows.length;
    // Refine the groups of the keys so far by this key's value ids.
    final refined = <int, int>{};
    firstRows = <int>[];
    for (var i = 0; i < rows; i++) {
      final id = byteIds?[i] ?? (ids[keyAt!(i)] ??= ids.length);
      // The first key's ids already count from 0 by first occurrence.
      final group = k == 0
          ? id
          : refined[id * previous + groups[i]] ??= refined.length;
      if (group == firstRows.length) firstRows.add(i);
      groups[i] = group;
    }
  }
  return (groups, firstRows);
}
