part of 'core.dart';

// Vector compute functions: selection (take, filter, drop_null), sorting
// and ranking, hashing (unique, value_counts, dictionary_encode), run-end
// encoding, cumulative sums, pairwise differences, permutations,
// winsorize and search_sorted.

/// PyArrow's `TakeOptions`.
final class TakeOptions extends FunctionOptions {
  const TakeOptions({this.boundscheck = true});
  final bool boundscheck;
}

/// PyArrow's `FilterOptions`: [nullSelectionBehavior] is `'drop'` or
/// `'emit_null'`.
final class FilterOptions extends FunctionOptions {
  FilterOptions({this.nullSelectionBehavior = 'drop'}) {
    _emitNulls(nullSelectionBehavior);
  }
  final String nullSelectionBehavior;
}

/// PyArrow's `ArraySortOptions`.
final class ArraySortOptions extends FunctionOptions {
  ArraySortOptions({this.order = 'ascending', this.nullPlacement = 'at_end'}) {
    _descendingOrder(order);
    _nullsFirst(nullPlacement);
  }
  final String order;
  final String nullPlacement;
}

/// PyArrow's `SortOptions`: [sortKeys] are (column name, order) or
/// (column name, order, null placement) records; an array has one key
/// whose name is ignored.
final class SortOptions extends FunctionOptions {
  SortOptions({this.sortKeys = const [], this.nullPlacement}) {
    _parseSortKeys(sortKeys, nullPlacement);
  }
  final List<Record> sortKeys;
  final String? nullPlacement;
}

/// PyArrow's `PartitionNthOptions`.
final class PartitionNthOptions extends FunctionOptions {
  PartitionNthOptions(this.pivot, {this.nullPlacement = 'at_end'}) {
    _nullsFirst(nullPlacement);
  }
  final int pivot;
  final String nullPlacement;
}

/// PyArrow's `SelectKOptions`: the [k] first rows by [sortKeys].
final class SelectKOptions extends FunctionOptions {
  SelectKOptions(this.k, this.sortKeys) {
    _parseSortKeys(sortKeys, null);
  }
  final int k;
  final List<Record> sortKeys;
}

/// PyArrow's `RankOptions`: [sortKeys] is `'ascending'`, `'descending'`
/// or (column name, order) pairs; [tiebreaker] is `'min'`, `'max'`,
/// `'first'` or `'dense'`.
final class RankOptions extends FunctionOptions {
  RankOptions({
    this.sortKeys = 'ascending',
    this.nullPlacement,
    this.tiebreaker = 'first',
  }) {
    _parseSortKeys(sortKeys, nullPlacement);
    if (!const ['min', 'max', 'first', 'dense'].contains(tiebreaker)) {
      throw ArgumentError('"$tiebreaker" is not a valid tiebreaker');
    }
  }
  final Object sortKeys;
  final String? nullPlacement;
  final String tiebreaker;
}

/// PyArrow's `RankQuantileOptions` of `rank_quantile` and `rank_normal`.
final class RankQuantileOptions extends FunctionOptions {
  RankQuantileOptions({this.sortKeys = 'ascending', this.nullPlacement}) {
    _parseSortKeys(sortKeys, nullPlacement);
  }
  final Object sortKeys;
  final String? nullPlacement;
}

/// PyArrow's `DictionaryEncodeOptions`: [nullEncoding] is `'mask'` or
/// `'encode'`.
final class DictionaryEncodeOptions extends FunctionOptions {
  DictionaryEncodeOptions({this.nullEncoding = 'mask'}) {
    _nullEncodingFlag(nullEncoding);
  }
  final String nullEncoding;
}

/// PyArrow's `RunEndEncodeOptions`.
final class RunEndEncodeOptions extends FunctionOptions {
  const RunEndEncodeOptions({DataType? runEndType}) : _runEndType = runEndType;
  final DataType? _runEndType;

  /// The type of the run ends, int32 by default.
  DataType get runEndType => _runEndType ?? int32();
}

/// PyArrow's `CumulativeOptions`: an optional [start] value, and with
/// [skipNulls] nulls do not end the accumulation.
final class CumulativeOptions extends FunctionOptions {
  const CumulativeOptions({this.start, this.skipNulls = false});
  final Object? start;
  final bool skipNulls;
}

/// PyArrow's `PairwiseOptions`.
final class PairwiseOptions extends FunctionOptions {
  const PairwiseOptions({this.period = 1});
  final int period;
}

/// PyArrow's `InversePermutationOptions`.
final class InversePermutationOptions extends FunctionOptions {
  const InversePermutationOptions({this.maxIndex = -1, this.outputType});
  final int maxIndex;
  final DataType? outputType;
}

/// PyArrow's `ScatterOptions`.
final class ScatterOptions extends FunctionOptions {
  const ScatterOptions({this.maxIndex = -1});
  final int maxIndex;
}

/// PyArrow's `WinsorizeOptions`: clamp to the [lowerLimit] and
/// [upperLimit] quantiles.
final class WinsorizeOptions extends FunctionOptions {
  const WinsorizeOptions(this.lowerLimit, this.upperLimit);
  final double lowerLimit;
  final double upperLimit;
}

/// PyArrow's `SearchSortedOptions`: [side] is `'left'` or `'right'`.
final class SearchSortedOptions extends FunctionOptions {
  SearchSortedOptions({this.side = 'left'}) {
    if (side != 'left' && side != 'right') {
      throw ArgumentError('"$side" is not a valid side');
    }
  }
  final String side;
}

/// One sort key: a column (empty for an array), its order and whether
/// its nulls come first.
typedef _Key = ({String name, bool descending, bool nullsFirst});

/// [sortKeys] as keys: an order alone (for an array), or records of a
/// name, an order and an optional null placement, which defaults to
/// [nullPlacement] or `'at_end'`.
List<_Key> _parseSortKeys(Object sortKeys, String? nullPlacement) {
  final fallback = _nullsFirst(nullPlacement ?? 'at_end');
  _Key key(String name, String order, String? placement) => (
    name: name,
    descending: _descendingOrder(order),
    nullsFirst: placement == null ? fallback : _nullsFirst(placement),
  );
  return switch (sortKeys) {
    final String order => [key('', order, null)],
    final List<Object?> keys => [
      for (final k in keys)
        switch (k) {
          (final String name, final String order) => key(name, order, null),
          (final String name, final String order, final String placement) =>
            key(name, order, placement),
          _ => throw ArrowTypeError('Invalid sort key $k'),
        },
    ],
    _ => throw ArrowTypeError('sort_keys must be an order or a list of keys'),
  };
}

// ------------------------------------------------------------ datums --

DataType _datumType(Object d) => switch (d) {
  Array(:final type) ||
  ChunkedArray(:final type) ||
  Scalar(:final type) => type,
  _ => throw ArrowTypeError('Expected an array, got ${d.runtimeType}'),
};

/// [d] as one array: chunks combined, a scalar as one row.
Array _wholeArray(Object d) => switch (d) {
  final Array a => a,
  final ChunkedArray c => _combine(c),
  final Scalar s => _arrayOf([s], s.type),
  _ => throw ArrowTypeError('Expected an array, got ${d.runtimeType}'),
};

/// The columns of a Table or RecordBatch [d], or null for other data.
(List<String>, List<Array>)? _tabular(Object? d) => switch (d) {
  final Table t => (t.columnNames, [for (final c in t.columns) _combine(c)]),
  final RecordBatch b => (b.columnNames, b.columns),
  _ => null,
};

/// [d] (an argument of a vector function) as an Array, ChunkedArray,
/// Scalar, Table or RecordBatch.
Object _vectorDatum(Object? d) =>
    d is Table || d is RecordBatch ? d! : _datum(d);

Array _indicesArray(List<int> positions) =>
    _fromInt64s(uint64(), Int64List.fromList(positions), null);

// --------------------------------------------------------- selection --

bool _isSelectable(DataType t) => !_isView(t) && t is! RunEndEncodedType;

Object _take(
  List<Object?> args,
  FunctionOptions? options, {
  bool arrayOnly = false,
}) {
  _checkArity('take', args, 2);
  if (options != null && options is! TakeOptions) {
    throw _wrongOptions('take', options);
  }
  final values = _vectorDatum(args[0]);
  final indices = _datum(args[1]);
  final indexType = _datumType(indices);
  if (!_isInteger(indexType)) {
    throw _noKernel('array_take', [
      values is Table || values is RecordBatch
          ? const NullType()
          : _datumType(values),
      indexType,
    ]);
  }
  if (values is Table) {
    return values.take(indices is Scalar ? _wholeArray(indices) : indices);
  }
  if (values is RecordBatch) {
    return values.take(indices is Scalar ? _wholeArray(indices) : indices);
  }
  final type = _datumType(values);
  if (!_isSelectable(type) || indices is Scalar || values is Scalar) {
    throw _noKernel('array_take', [type, indexType]);
  }
  if (arrayOnly && (values is ChunkedArray || indices is ChunkedArray)) {
    throw ArrowInvalid(
      'array_take: chunked arguments need the meta function take',
    );
  }
  final data = _wholeArray(values);
  List<int?> positions(Array a) {
    final list = indexType is NullType
        ? List<int?>.filled(a.length, null)
        : _indexList(a, type);
    for (final i in list) {
      if (i != null && (i < 0 || i >= data.length)) {
        throw RangeError('Index $i out of bounds');
      }
    }
    return list;
  }

  return switch (indices) {
    final ChunkedArray c => ChunkedArray._(
      List.unmodifiable([
        for (final chunk in c.chunks) _takeArray(data, positions(chunk)),
      ]),
      type,
    ),
    _ when values is ChunkedArray => ChunkedArray._(
      List.unmodifiable([_takeArray(data, positions(indices as Array))]),
      type,
    ),
    _ => _takeArray(data, positions(indices as Array)),
  };
}

Object _filter(List<Object?> args, FunctionOptions? options) {
  _checkArity('filter', args, 2);
  if (options != null && options is! FilterOptions) {
    throw _wrongOptions('filter', options);
  }
  final behavior = options is FilterOptions
      ? options.nullSelectionBehavior
      : 'drop';
  final emit = _emitNulls(behavior);
  final values = _vectorDatum(args[0]);
  final mask = _datum(args[1]);
  final maskType = _datumType(mask);
  if (maskType is! BooleanType) {
    throw _noKernel('array_filter', [
      values is Table || values is RecordBatch
          ? const NullType()
          : _datumType(values),
      maskType,
    ]);
  }
  final length = switch (values) {
    final Table t => t.numRows,
    final RecordBatch b => b.numRows,
    final Array a => a.length,
    final ChunkedArray c => c.length,
    _ => 1,
  };
  if (mask is Scalar) {
    throw ArrowTypeError('filter: the selection filter must be an array');
  }
  final bits = [for (final c in _chunksOf(mask)) ..._maskList(c, maskType)];
  if (bits.length != length) _lengthMismatch();
  if (values is Table) {
    return values.filter(
      _arrayOf(bits, boolType()),
      nullSelectionBehavior: behavior,
    );
  }
  if (values is RecordBatch) {
    return values.filter(
      _arrayOf(bits, boolType()),
      nullSelectionBehavior: behavior,
    );
  }
  final type = _datumType(values);
  if (!_isSelectable(type)) throw _noKernel('array_filter', [type, maskType]);
  final rows = _filterPositions(bits, 0, length, emit);
  return switch (values) {
    final Array a when mask is ChunkedArray => _filterChunked(
      ChunkedArray._(
        List.unmodifiable(_sliceLike(a, mask.chunks).chunks),
        type,
      ),
      mask,
      nullSelectionBehavior: behavior,
    ),
    final Array a => _takeArray(a, rows),
    final ChunkedArray c => _filterChunked(
      c,
      _arrayOf(bits, boolType()),
      nullSelectionBehavior: behavior,
    ),
    final Scalar s => _takeArray(_wholeArray(s), rows),
    _ => throw StateError('unreachable'),
  };
}

List<Array> _chunksOf(Object d) => switch (d) {
  final ChunkedArray c => c.chunks,
  final Array a => [a],
  final Scalar s => [_wholeArray(s)],
  _ => throw StateError('unreachable'),
};

Object _dropNull(List<Object?> args, FunctionOptions? _) {
  _checkArity('drop_null', args, 1);
  return switch (_vectorDatum(args[0])) {
    final Table t => t.dropNull(),
    final RecordBatch b => b.dropNull(),
    final ChunkedArray c => _dropNullChunked(c),
    final Array a => _dropNullArray(a),
    final Scalar s => throw _noKernel('drop_null', [s.type]),
    _ => throw StateError('unreachable'),
  };
}

// ----------------------------------------------------------- sorting --

/// Throws unless `array_sort_indices` has a kernel for [type].
void _checkSortable(String name, DataType type, [DataType? reported]) {
  final t = type is DictionaryType ? type.valueType : type;
  final ok = switch (t) {
    StructType(:final fields) => fields.every((f) {
      _checkSortable(name, f.type, reported ?? type);
      return true;
    }),
    FloatingType(:final bitWidth) => bitWidth > 16,
    DecimalType() => _isWideDecimal(t),
    NullType() ||
    BooleanType() ||
    IntegerType() ||
    DateType() ||
    TimeType() ||
    TimestampType() ||
    DurationType() ||
    FixedSizeBinaryType() => true,
    Utf8Type() || BinaryType() => !_isView(t),
    _ => false,
  };
  if (!ok) throw _noKernel(name, [reported ?? type]);
}

/// Stable order of the rows of [columns] by [keys], one per column.
List<int> _orderBy(List<Array> columns, List<_Key> keys) {
  final sortKeys = <_SortKey>[];
  final desc = <bool>[];
  final first = <bool>[];
  for (var c = 0; c < columns.length; c++) {
    for (final key in _sortKeys(columns[c])) {
      sortKeys.add(key);
      desc.add(keys[c].descending);
      first.add(keys[c].nullsFirst);
    }
  }
  final length = columns.isEmpty ? 0 : columns.first.length;
  return _sortOrder(length, sortKeys, desc, first);
}

/// The sort columns of [input] for [keys]: the array itself, the named
/// struct fields, or the named table columns.
List<Array> _sortColumns(String name, Object input, List<_Key> keys) {
  final tabular = _tabular(input);
  if (tabular != null) {
    final (names, columns) = tabular;
    if (keys.isEmpty) {
      throw ArrowInvalid('Must specify one or more sort keys');
    }
    return [
      for (final key in keys)
        switch (names.indexOf(key.name)) {
          -1 => throw ArrowInvalid(
            'No match for FieldRef.Name(${key.name}) in ${names.join(', ')}',
          ),
          final i => () {
            _checkSortable(name, columns[i].type);
            return columns[i];
          }(),
        },
    ];
  }
  final array = _wholeArray(input);
  final type = array.type;
  if (type is StructType && keys.any((k) => k.name.isNotEmpty)) {
    final fields = _withStructNulls(array);
    return [for (final key in keys) _fieldOf(fields, key.name)];
  }
  if (type is StructType && name == 'sort_indices') {
    throw ArrowInvalid(
      'Sort key FieldRef.Name() does not refer to a struct field',
    );
  }
  _checkSortable(name == 'sort_indices' ? 'array_sort_indices' : name, type);
  // Every key of an array names the array itself.
  return List.filled(math.max(keys.length, 1), array);
}

/// [array] (a struct) with its nulls pushed into its fields.
Array _withStructNulls(Array array) => Array.fromStructArrays(
  _flattenStruct(array),
  fields: (array.type as StructType).fields,
);

Object _arraySortIndices(List<Object?> args, FunctionOptions? options) {
  _checkArity('array_sort_indices', args, 1);
  if (options != null && options is! ArraySortOptions) {
    throw _wrongOptions('array_sort_indices', options);
  }
  final order = options is ArraySortOptions ? options.order : 'ascending';
  final placement = options is ArraySortOptions
      ? options.nullPlacement
      : 'at_end';
  final input = _datum(args[0]);
  final array = _wholeArray(input);
  _checkSortable('array_sort_indices', array.type);
  final result = _indicesArray(
    _orderBy([array], _parseSortKeys(order, placement)),
  );
  return input is ChunkedArray
      ? ChunkedArray._(List.unmodifiable([result]), uint64())
      : result;
}

Object _sortIndices(List<Object?> args, FunctionOptions? options) {
  _checkArity('sort_indices', args, 1);
  if (options != null && options is! SortOptions) {
    throw _wrongOptions('sort_indices', options);
  }
  var keys = options is SortOptions
      ? _parseSortKeys(options.sortKeys, options.nullPlacement)
      : <_Key>[];
  final input = _vectorDatum(args[0]);
  final columns = _sortColumns('sort_indices', input, keys);
  if (keys.isEmpty) keys = _parseSortKeys('ascending', null);
  return _indicesArray(_orderBy(columns, keys));
}

Object _partitionNth(List<Object?> args, FunctionOptions? options) {
  _checkArity('partition_nth_indices', args, 1);
  if (options is! PartitionNthOptions) {
    throw ArrowInvalid(
      'Attempted to initialize KernelState from null FunctionOptions',
    );
  }
  final array = _wholeArray(_datum(args[0]));
  final type = array.type;
  if (type is DictionaryType || type is StructType) {
    throw _noKernel('partition_nth_indices', [type]);
  }
  _checkSortable('partition_nth_indices', type);
  final pivot = options.pivot;
  if (pivot > array.length) {
    throw RangeError('pivot > input length: $pivot > ${array.length}');
  }
  // A full sort is one valid partition.
  final result = _indicesArray(
    _orderBy([array], _parseSortKeys('ascending', options.nullPlacement)),
  );
  return args[0] is ChunkedArray
      ? ChunkedArray._(List.unmodifiable([result]), uint64())
      : result;
}

Object _selectK(List<Object?> args, FunctionOptions? options) {
  _checkArity('select_k_unstable', args, 1);
  if (options is! SelectKOptions) {
    throw ArrowInvalid(
      'Attempted to initialize KernelState from null FunctionOptions',
    );
  }
  if (options.k < 0) {
    throw ArrowInvalid(
      'select_k_unstable requires a nonnegative `k`, got ${options.k}',
    );
  }
  final keys = _parseSortKeys(options.sortKeys, null);
  if (keys.isEmpty) {
    throw ArrowInvalid('select_k_unstable requires a non-empty `sort_keys`');
  }
  final input = _vectorDatum(args[0]);
  final tabular = input is Table || input is RecordBatch;
  if (!tabular) {
    final type = _datumType(input);
    if (type is DictionaryType || type is StructType || type is NullType) {
      throw _noKernel('select_k_unstable', [type]);
    }
  }
  final used = tabular ? keys : [keys.first];
  final order = _orderBy(_sortColumns('select_k_unstable', input, used), used);
  return _indicesArray(order.sublist(0, math.min(options.k, order.length)));
}

// ----------------------------------------------------------- ranking --

/// Rows of [input] in rank order, and for each a tie group number that
/// changes exactly where the keys change.
(List<int>, Int64List) _rankOrder(
  String name,
  Object input,
  Object sortKeys,
  String? nullPlacement,
) {
  var keys = _parseSortKeys(sortKeys, nullPlacement);
  final tabular = _tabular(input);
  if (tabular != null) throw _noKernel(name, [const NullType()]);
  if (tabular == null) {
    final type = _datumType(input);
    if (type is DictionaryType || type is StructType || type is NullType) {
      throw _noKernel(name, [type]);
    }
    keys = [keys.first];
  } else if (keys.first.name.isEmpty) {
    keys = [
      for (final n in tabular.$1)
        (
          name: n,
          descending: keys.first.descending,
          nullsFirst: keys.first.nullsFirst,
        ),
    ];
  }
  final columns = _sortColumns(name, input, keys);
  final sortKeysOf = [for (final c in columns) ..._sortKeys(c)];
  final order = _orderBy(columns, keys);
  final groups = Int64List(order.length);
  var group = 0;
  for (var k = 1; k < order.length; k++) {
    final x = order[k - 1];
    final y = order[k];
    final same = sortKeysOf.every(
      (key) =>
          key.classes[x] == key.classes[y] &&
          (key.classes[x] != 0 || key.compare(x, y) == 0),
    );
    if (!same) group++;
    groups[k] = group;
  }
  return (order, groups);
}

Object _rank(List<Object?> args, FunctionOptions? options) {
  _checkArity('rank', args, 1);
  if (options != null && options is! RankOptions) {
    throw _wrongOptions('rank', options);
  }
  final o = options is RankOptions ? options : RankOptions();
  final input = _vectorDatum(args[0]);
  final (order, groups) = _rankOrder(
    'rank',
    input,
    o.sortKeys,
    o.nullPlacement,
  );
  final n = order.length;
  final ranks = Int64List(n);
  var start = 0;
  while (start < n) {
    var end = start;
    while (end < n && groups[end] == groups[start]) {
      end++;
    }
    for (var k = start; k < end; k++) {
      ranks[order[k]] = switch (o.tiebreaker) {
        'min' => start + 1,
        'max' => end,
        'dense' => groups[start] + 1,
        _ => k + 1,
      };
    }
    start = end;
  }
  return _fromInt64s(uint64(), ranks, null);
}

/// (rows below + half the equal rows) / n per row.
Float64List _rankQuantiles(
  Object input,
  FunctionOptions? options,
  String name,
) {
  if (options != null && options is! RankQuantileOptions) {
    throw _wrongOptions(name, options);
  }
  final o = options is RankQuantileOptions ? options : RankQuantileOptions();
  final (order, groups) = _rankOrder(name, input, o.sortKeys, o.nullPlacement);
  final n = order.length;
  final out = Float64List(n);
  var start = 0;
  while (start < n) {
    var end = start;
    while (end < n && groups[end] == groups[start]) {
      end++;
    }
    final q = (start + (end - start) / 2) / n;
    for (var k = start; k < end; k++) {
      out[order[k]] = q;
    }
    start = end;
  }
  return out;
}

/// The standard normal quantile function: Wichura's algorithm AS 241.
double _normalPpf(double p) {
  if (p <= 0) return p == 0 ? double.negativeInfinity : double.nan;
  if (p >= 1) return p == 1 ? double.infinity : double.nan;
  final q = p - 0.5;
  if (q.abs() <= 0.425) {
    final r = 0.180625 - q * q;
    return q *
        (((((((r * 2509.0809287301226727 + 33430.575583588128105) * r +
                                                    67265.770927008700853) *
                                                r +
                                            45921.953931549871457) *
                                        r +
                                    13731.693765509461125) *
                                r +
                            1971.5909503065514427) *
                        r +
                    133.14166789178437745) *
                r +
            3.387132872796366608) /
        (((((((r * 5226.495278852545925 + 28729.085735721942674) * r +
                                                    39307.89580009271061) *
                                                r +
                                            21213.794301586595867) *
                                        r +
                                    5394.1960214247511077) *
                                r +
                            687.1870074920579083) *
                        r +
                    42.313330701600911252) *
                r +
            1);
  }
  var r = q < 0 ? p : 1 - p;
  r = math.sqrt(-math.log(r));
  double value;
  if (r <= 5) {
    r -= 1.6;
    value =
        (((((((r * 7.7454501427834140764e-4 + 0.0227238449892691845833) * r +
                                                    0.24178072517745061177) *
                                                r +
                                            1.27045825245236838258) *
                                        r +
                                    3.64784832476320460504) *
                                r +
                            5.7694972214606914055) *
                        r +
                    4.6303378461565452959) *
                r +
            1.42343711074968357734) /
        (((((((r * 1.05075007164441684324e-9 + 5.475938084995344946e-4) * r +
                                                    0.0151986665636164571966) *
                                                r +
                                            0.14810397642748007459) *
                                        r +
                                    0.68976733498510000455) *
                                r +
                            1.6763848301838038494) *
                        r +
                    2.05319162663775882187) *
                r +
            1);
  } else {
    r -= 5;
    value =
        (((((((r * 2.01033439929228813265e-7 + 2.71155556874348757815e-5) * r +
                                                    0.0012426609473880784386) *
                                                r +
                                            0.026532189526576123093) *
                                        r +
                                    0.29656057182850489123) *
                                r +
                            1.7848265399172913358) *
                        r +
                    5.4637849111641143699) *
                r +
            6.6579046435011037772) /
        (((((((r * 2.04426310338993978564e-15 + 1.4215117583164458887e-7) * r +
                                                    1.8463183175100546818e-5) *
                                                r +
                                            7.868691311456132591e-4) *
                                        r +
                                    0.0148753612908506148525) *
                                r +
                            0.13692988092273580531) *
                        r +
                    0.59983220655588793769) *
                r +
            1);
  }
  return q < 0 ? -value : value;
}

// ----------------------------------------------------------- hashing --

/// Throws unless the hash kernels (unique, value_counts,
/// dictionary_encode) handle [type].
void _checkHashable(String name, DataType type) {
  final t = type is DictionaryType ? type.valueType : type;
  if (t is DecimalType && !_isWideDecimal(t) ||
      _childFields(t).isNotEmpty ||
      t is ExtensionType ||
      t is RunEndEncodedType) {
    throw _noKernel(name, [type]);
  }
}

Object _hashFunction(
  String name,
  List<Object?> args,
  FunctionOptions? options,
) {
  _checkArity(name, args, 1);
  final input = _datum(args[0]);
  final type = _datumType(input);
  _checkHashable(name, type);
  switch (name) {
    case 'unique':
      return _uniqueArray(_wholeArray(input));
    case 'value_counts':
      return _valueCounts(_wholeArray(input));
  }
  if (options != null && options is! DictionaryEncodeOptions) {
    throw _wrongOptions(name, options);
  }
  final encoding = options is DictionaryEncodeOptions
      ? options.nullEncoding
      : 'mask';
  return switch (input) {
    final ChunkedArray c => _dictionaryEncodeChunked(c, encoding),
    final Scalar s => _dictionaryEncode(_wholeArray(s), encoding)[0],
    _ =>
      type is DictionaryType
          ? input
          : _dictionaryEncode(input as Array, encoding),
  };
}

Object _dictionaryDecodeFunction(List<Object?> args, FunctionOptions? _) {
  _checkArity('dictionary_decode', args, 1);
  final input = _datum(args[0]);
  if (_datumType(input) is! DictionaryType) return input;
  return switch (input) {
    final ChunkedArray c => ChunkedArray._(
      List.unmodifiable([
        for (final chunk in c.chunks) _dictionaryDecode(chunk),
      ]),
      (c.type as DictionaryType).valueType,
    ),
    final Scalar s => _dictionaryDecode(_wholeArray(s))[0],
    _ => _dictionaryDecode(input as Array),
  };
}

// --------------------------------------------------- run-end encoding --

Array _runEndEncode(Array array, IntegerType runEndType) {
  final n = array.length;
  final limit = (1 << (runEndType.bitWidth - 1)) - 1;
  if (n > limit) {
    throw ArrowInvalid(
      'Cannot run-end encode Arrays with more elements than the run end '
      'type can hold: $limit',
    );
  }
  final ends = <int>[];
  final starts = <int>[];
  for (var i = 0; i < n; i++) {
    if (i == 0 || !_rowsEqual(array, i - 1, i)) {
      if (i > 0) ends.add(i);
      starts.add(i);
    }
  }
  if (n > 0) ends.add(n);
  final values = _takeArray(array, starts);
  return Array._(
    runEndEncoded(runEndType, array.type),
    n,
    0,
    const [null],
    List.unmodifiable([_arrayOf(ends, runEndType), values]),
    null,
  );
}

/// Whether rows [i] and [j] of [array] hold the same value (or both null).
bool _rowsEqual(Array array, int i, int j) {
  final a = array._isValid(i);
  final b = array._isValid(j);
  if (!a || !b) return a == b;
  // Bitwise: -0.0 and 0.0 are different runs, equal NaNs one run.
  return array._rawValue(i) == array._rawValue(j);
}

Object _runEndEncodeFunction(List<Object?> args, FunctionOptions? options) {
  _checkArity('run_end_encode', args, 1);
  if (options != null && options is! RunEndEncodeOptions) {
    throw _wrongOptions('run_end_encode', options);
  }
  final runEndType = options is RunEndEncodeOptions
      ? options.runEndType
      : int32();
  if (runEndType is! IntegerType ||
      !runEndType.signed ||
      runEndType.bitWidth < 16) {
    throw ArrowInvalid(
      'Invalid run end type: $runEndType. Must be int16, int32 or int64',
    );
  }
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (type is RunEndEncodedType ||
      _isView(type) ||
      type is ExtensionType ||
      type is DictionaryType) {
    throw _noKernel('run_end_encode', [type]);
  }
  return switch (input) {
    final ChunkedArray c => ChunkedArray._(
      List.unmodifiable([
        for (final chunk in c.chunks) _runEndEncode(chunk, runEndType),
      ]),
      runEndEncoded(runEndType, type),
    ),
    final Scalar s => _runEndEncode(_wholeArray(s), runEndType),
    _ => _runEndEncode(input as Array, runEndType),
  };
}

/// The logical values of a run-end encoded [array].
Array _runEndDecode(Array array) {
  final ends = _int64s(array.children[0]);
  final values = array.children[1];
  final positions = <int>[];
  var run = 0;
  for (var i = array.offset; i < array.offset + array.length; i++) {
    while (ends[run] <= i) {
      run++;
    }
    positions.add(run);
  }
  return _takeArray(values, positions);
}

Object _runEndDecodeFunction(List<Object?> args, FunctionOptions? _) {
  _checkArity('run_end_decode', args, 1);
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (type is! RunEndEncodedType) throw _noKernel('run_end_decode', [type]);
  return switch (input) {
    final ChunkedArray c => ChunkedArray._(
      List.unmodifiable([for (final chunk in c.chunks) _runEndDecode(chunk)]),
      type.valueType,
    ),
    final Scalar s => _runEndDecode(_wholeArray(s))[0],
    _ => _runEndDecode(input as Array),
  };
}

// ------------------------------------------------------- cumulative --

Object _cumulative(String name, List<Object?> args, FunctionOptions? options) {
  _checkArity(name, args, 1);
  if (options != null && options is! CumulativeOptions) {
    throw _wrongOptions(name, options);
  }
  final skipNulls = options is CumulativeOptions && options.skipNulls;
  final start = options is CumulativeOptions ? options.start : null;
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!_isInteger(type) && !_isWideFloat(type)) throw _noKernel(name, [type]);
  final op = name.replaceFirst('cumulative_', '').replaceFirst('_checked', '');
  final checked = name.endsWith('_checked');
  final outType = op == 'mean' ? float64() : type;
  Scalar? startValue;
  if (start != null) {
    startValue = _castScalar(start is Scalar ? start : scalar(start), type);
    // Arrow reads a null start as the zero beneath it.
    if (!startValue.isValid) startValue = _castScalar(scalar(0), type);
  }
  // cumulative_mean checks the start but ignores it.
  if (op == 'mean') startValue = null;
  final whole = _wholeArray(input);
  final n = whole.length;
  final validity = Uint8List((n + 7) ~/ 8);
  var nulls = false;
  var broken = false;
  void setValid(int i) => validity[i >> 3] |= 1 << (i & 7);
  Array result;
  if (type is IntegerType && op != 'mean') {
    final values = _int64s(whole);
    final add = _intFunction(
      op == 'prod' ? _Arithmetic.multiply : _Arithmetic.add,
      checked,
      type.bitWidth,
      type.signed,
    );
    final unsigned64 = !type.signed && type.bitWidth == 64;
    int compare(int a, int b) =>
        unsigned64 ? (a ^ _int64Min).compareTo(b ^ _int64Min) : a.compareTo(b);
    int? acc = startValue == null || !startValue.isValid
        ? null
        : _int64s(_wholeArray(startValue))[0];
    final out = Int64List(n);
    for (var i = 0; i < n; i++) {
      if (broken || !whole._isValid(i)) {
        nulls = true;
        if (!skipNulls) broken = true;
        continue;
      }
      final x = values[i];
      acc = acc == null
          ? x
          : switch (op) {
              'max' => compare(x, acc) > 0 ? x : acc,
              'min' => compare(x, acc) < 0 ? x : acc,
              _ => _wrap(add(acc, x), type),
            };
      out[i] = acc;
      setValid(i);
    }
    result = _fromInt64s(type, out, nulls ? validity : null);
  } else {
    final values = _doublesOf(whole);
    double? acc = startValue == null || !startValue.isValid
        ? null
        : _float64s(_wholeArray(startValue))[0];
    var count = 0;
    final out = Float64List(n);
    for (var i = 0; i < n; i++) {
      if (broken || !whole._isValid(i)) {
        nulls = true;
        if (!skipNulls) broken = true;
        continue;
      }
      final x = values[i];
      count++;
      acc = acc == null
          ? x
          : switch (op) {
              'max' =>
                x.isNaN || acc.isNaN ? (acc.isNaN ? x : acc) : math.max(acc, x),
              'min' =>
                x.isNaN || acc.isNaN ? (acc.isNaN ? x : acc) : math.min(acc, x),
              'prod' => acc * x,
              _ => acc + x,
            };
      out[i] = op == 'mean' ? acc / count : acc;
      setValid(i);
    }
    result = _fromFloat64s(outType, out, nulls ? validity : null);
  }
  return switch (input) {
    ChunkedArray() => ChunkedArray._(
      List.unmodifiable([if (n > 0) result]),
      result.type,
    ),
    _ => result,
  };
}

// --------------------------------------------------- pairwise_diff --

Object _pairwiseDiff(
  String name,
  List<Object?> args,
  FunctionOptions? options,
) {
  _checkArity(name, args, 1);
  if (options != null && options is! PairwiseOptions) {
    throw _wrongOptions(name, options);
  }
  final period = options is PairwiseOptions ? options.period : 1;
  final input = _datum(args[0]);
  if (input is ChunkedArray) {
    throw ArrowInvalid('pairwise_diff does not support chunked arrays');
  }
  final type = _datumType(input);
  if (type is BooleanType ||
      type is FloatingType && type.bitWidth == 16 ||
      type is DecimalType && !_isWideDecimal(type) ||
      !(type is NullType ||
          type is IntegerType ||
          type is FloatingType ||
          type is DecimalType ||
          _isTemporal(type))) {
    throw _noKernel(name, [type]);
  }
  final whole = _wholeArray(input);
  final n = whole.length;
  final current = <int?>[];
  final previous = <int?>[];
  for (var i = 0; i < n; i++) {
    final j = i - period;
    final ok = j >= 0 && j < n;
    current.add(ok ? i : null);
    previous.add(ok ? j : null);
  }
  final left = _takeArray(whole, current);
  final right = _takeArray(whole, previous);
  final result = type is NullType
      ? _nullArray(type, n)
      : type is DecimalType
      ? _decimalDiff(type, left, right)
      : _arithmetic(
          _Arithmetic.subtract,
          name.endsWith('_checked'),
          _Operand(left, 1),
          _Operand(right, 1),
          n,
        );
  return result;
}

/// [left] - [right] for decimals, one digit wider; negative scales stay.
Array _decimalDiff(DecimalType type, Array left, Array right) {
  final limit = type.bitWidth == 256 ? 76 : 38;
  if (type.precision + 1 > limit) {
    throw ArrowInvalid(
      'Decimal precision out of range [1, $limit]: ${type.precision + 1}',
    );
  }
  final out = DecimalType(
    type.precision + 1,
    type.scale,
    bitWidth: type.bitWidth,
  );
  final validity = _jointValidity([
    _Operand(left, 1),
    _Operand(right, 1),
  ], left.length);
  final a = _bigInts(left);
  final b = _bigInts(right);
  return _fromBigInts(out, [
    for (var i = 0; i < a.length; i++) a[i] - b[i],
  ], validity);
}

// ---------------------------------------------- permutation, scatter --

/// For each target slot the source row that lands there, or null.
List<int?> _inverse(Array indices, int length) {
  final type = indices._storage;
  if (type is! IntegerType || !type.signed) {
    throw ArrowTypeError('Indices must be a signed integer array, got $type');
  }
  final out = List<int?>.filled(length, null);
  final values = _int64s(indices);
  for (var i = 0; i < values.length; i++) {
    if (!indices._isValid(i)) continue;
    final j = values[i];
    if (j < 0 || j >= length) {
      throw RangeError('Index out of bounds: $j');
    }
    out[j] = i;
  }
  return out;
}

Object _inversePermutation(List<Object?> args, FunctionOptions? options) {
  _checkArity('inverse_permutation', args, 1);
  if (options != null && options is! InversePermutationOptions) {
    throw _wrongOptions('inverse_permutation', options);
  }
  final o = options is InversePermutationOptions
      ? options
      : const InversePermutationOptions();
  final input = _datum(args[0]);
  final indices = _wholeArray(input);
  final type = indices.type;
  if (type is! IntegerType || !type.signed) {
    throw _noKernel('inverse_permutation', [type]);
  }
  final outType = o.outputType ?? type;
  if (outType is! IntegerType || !outType.signed) {
    throw ArrowTypeError(
      'Output type of inverse_permutation must be signed integer, got '
      '$outType',
    );
  }
  final length = o.maxIndex < 0 ? indices.length : o.maxIndex + 1;
  final out = _inverse(indices, length);
  final result = _arrayOf(out, outType);
  return input is ChunkedArray
      ? ChunkedArray._(List.unmodifiable([result]), outType)
      : result;
}

Object _scatter(List<Object?> args, FunctionOptions? options) {
  _checkArity('scatter', args, 2);
  if (options != null && options is! ScatterOptions) {
    throw _wrongOptions('scatter', options);
  }
  final maxIndex = options is ScatterOptions ? options.maxIndex : -1;
  final values = _datum(args[0]);
  final indicesDatum = _datum(args[1]);
  final type = _datumType(values);
  if (!_isSelectable(type)) {
    throw _noKernel('scatter', [type, _datumType(indicesDatum)]);
  }
  final data = _wholeArray(values);
  final indices = _wholeArray(indicesDatum);
  if (indices.length != data.length) {
    throw ArrowInvalid(
      'Input and indices must have the same length, got '
      '${data.length} and ${indices.length}',
    );
  }
  final length = maxIndex < 0 ? data.length : maxIndex + 1;
  final result = _takeArray(data, _inverse(indices, length));
  return values is ChunkedArray || indicesDatum is ChunkedArray
      ? ChunkedArray._(List.unmodifiable([result]), type)
      : result;
}

// --------------------------------------------------------- winsorize --

Object _winsorize(List<Object?> args, FunctionOptions? options) {
  _checkArity('winsorize', args, 1);
  if (options is! WinsorizeOptions) {
    throw ArrowInvalid(
      'Attempted to initialize KernelState from null FunctionOptions',
    );
  }
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!(_isInteger(type) || _isWideFloat(type) || type is DecimalType)) {
    throw _noKernel('winsorize', [type]);
  }
  final lower = options.lowerLimit;
  final upper = options.upperLimit;
  if (!(lower >= 0 && lower <= 1) || !(upper >= 0 && upper <= 1)) {
    throw ArrowInvalid('winsorize limits must be between 0 and 1');
  }
  if (lower > upper) {
    throw ArrowInvalid(
      'winsorize upper limit must be equal or greater than lower limit',
    );
  }
  final whole = _wholeArray(input);
  final keys = _sortKeys(whole).single;
  final order = _sortOrder(whole.length, [keys], [false], [false]);
  final valid = [
    for (final i in order)
      if (keys.classes[i] == 0) i,
  ];
  Array result = whole;
  if (valid.isNotEmpty) {
    final n = valid.length;
    int nearest(double index) {
      final down = index.floor();
      final fraction = index - down;
      return fraction < 0.5 || fraction == 0.5 && down.isEven ? down : down + 1;
    }

    final lo = valid[nearest(lower * (n - 1))];
    final hi = valid[nearest(upper * (n - 1))];
    result = _takeArray(whole, [
      for (var i = 0; i < whole.length; i++)
        keys.classes[i] != 0
            ? i
            : keys.compare(i, lo) < 0
            ? lo
            : keys.compare(i, hi) > 0
            ? hi
            : i,
    ]);
  }
  return switch (input) {
    final ChunkedArray c => _sliceLike(result, c.chunks),
    Scalar() => result[0],
    _ => result,
  };
}

// ----------------------------------------------------- search_sorted --

Object _searchSorted(List<Object?> args, FunctionOptions? options) {
  _checkArity('search_sorted', args, 2);
  if (options != null && options is! SearchSortedOptions) {
    throw _wrongOptions('search_sorted', options);
  }
  final right = options is SearchSortedOptions && options.side == 'right';
  final valuesDatum = _datum(args[0]);
  final needlesDatum = _datum(args[1]);
  var values = _wholeArray(valuesDatum);
  if (values.type is RunEndEncodedType) values = _runEndDecode(values);
  final type = values.type;
  final supported =
      type is BooleanType ||
      _isInteger(type) ||
      type is FloatingType ||
      _isTemporal(type) ||
      type is Utf8Type ||
      type is BinaryType;
  if (!supported) {
    throw _noKernel('search_sorted', [
      _datumType(valuesDatum),
      _datumType(needlesDatum),
    ]);
  }
  var needles = _wholeArray(needlesDatum);
  if (needles.type is RunEndEncodedType) needles = _runEndDecode(needles);
  if (needles.type != type) {
    throw ArrowTypeError(
      'Needles type ${needles.type} does not match values type $type',
    );
  }
  final n = values.length;
  var begin = 0;
  var end = n;
  while (begin < n && !values._isValid(begin)) {
    begin++;
  }
  while (end > begin && !values._isValid(end - 1)) {
    end--;
  }
  if (begin == n) begin = end = 0;
  final all = _concatArrays([values, needles]);
  final key = _sortKeys(all).single;
  // Arrow compares nulls inside the valid run by the bytes beneath them.
  for (var i = begin; i < end; i++) {
    if (key.classes[i] == 2) key.classes[i] = 0;
  }
  int cmp(int a, int b) {
    final ca = key.classes[a];
    final cb = key.classes[b];
    if (ca != cb) return ca - cb;
    return ca == 0 ? key.compare(a, b) : 0;
  }

  final out = Int64List(needles.length);
  final validity = Uint8List((needles.length + 7) ~/ 8);
  var hasNull = false;
  for (var k = 0; k < needles.length; k++) {
    if (!needles._isValid(k)) {
      hasNull = true;
      continue;
    }
    validity[k >> 3] |= 1 << (k & 7);
    var lo = begin;
    var hi = end;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final c = cmp(mid, n + k);
      if (c < 0 || right && c == 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    out[k] = lo;
  }
  final result = _fromInt64s(uint64(), out, hasNull ? validity : null);
  return switch (needlesDatum) {
    Scalar() => result[0],
    final ChunkedArray c => _sliceLike(result, c.chunks),
    _ => result,
  };
}

// --------------------------------------------------- indices_nonzero --

Object _indicesNonzero(List<Object?> args, FunctionOptions? _) {
  _checkArity('indices_nonzero', args, 1);
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!(type is BooleanType ||
      _isInteger(type) ||
      _isWideFloat(type) ||
      _isWideDecimal(type))) {
    throw _noKernel('indices_nonzero', [type]);
  }
  final whole = _wholeArray(input);
  final out = <int>[];
  for (var i = 0; i < whole.length; i++) {
    if (!whole._isValid(i)) continue;
    final nonzero = switch (whole._rawValue(i)) {
      final _BooleanValue v => v.value,
      final _IntegerValue v => v.value != BigInt.zero,
      final _DecimalValue v => v.unscaled != BigInt.zero,
      final _FloatingValue v => _floating(v) != 0,
      _ => false,
    };
    if (nonzero) out.add(i);
  }
  return _indicesArray(out);
}

final Map<String, _ComputeFunction> _vectorFunctions = {
  'take': _take,
  'array_take': (args, options) => _take(args, options, arrayOnly: true),
  'filter': _filter,
  'array_filter': _filter,
  'drop_null': _dropNull,
  'array_sort_indices': _arraySortIndices,
  'sort_indices': _sortIndices,
  'partition_nth_indices': _partitionNth,
  'select_k_unstable': _selectK,
  'rank': _rank,
  'rank_quantile': (args, options) {
    _checkArity('rank_quantile', args, 1);
    final out = _rankQuantiles(_vectorDatum(args[0]), options, 'rank_quantile');
    return _fromFloat64s(float64(), out, null);
  },
  'rank_normal': (args, options) {
    _checkArity('rank_normal', args, 1);
    final out = _rankQuantiles(_vectorDatum(args[0]), options, 'rank_normal');
    for (var i = 0; i < out.length; i++) {
      out[i] = _normalPpf(out[i]);
    }
    return _fromFloat64s(float64(), out, null);
  },
  for (final name in ['unique', 'value_counts', 'dictionary_encode'])
    name: (args, options) => _hashFunction(name, args, options),
  'dictionary_decode': _dictionaryDecodeFunction,
  'run_end_encode': _runEndEncodeFunction,
  'run_end_decode': _runEndDecodeFunction,
  for (final name in [
    'cumulative_sum',
    'cumulative_sum_checked',
    'cumulative_prod',
    'cumulative_prod_checked',
    'cumulative_max',
    'cumulative_min',
    'cumulative_mean',
  ])
    name: (args, options) => _cumulative(name, args, options),
  for (final name in ['pairwise_diff', 'pairwise_diff_checked'])
    name: (args, options) => _pairwiseDiff(name, args, options),
  'inverse_permutation': _inversePermutation,
  'scatter': _scatter,
  'winsorize': _winsorize,
  'search_sorted': _searchSorted,
  'indices_nonzero': _indicesNonzero,
};
