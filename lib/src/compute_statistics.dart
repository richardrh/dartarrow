part of 'core.dart';

// Aggregates beyond aggregate.dart: mode, quantile, tdigest,
// approximate_median, skew, kurtosis, first_last, index, count_all and
// pivot_wider; and the random number generator.

/// PyArrow's `ModeOptions`: the [n] most common values.
final class ModeOptions extends FunctionOptions {
  const ModeOptions({this.n = 1, this.skipNulls = true, this.minCount = 0});
  final int n;
  final bool skipNulls;
  final int minCount;
}

/// PyArrow's `QuantileOptions`: [q] is one quantile or a list;
/// [interpolation] is `'linear'`, `'lower'`, `'higher'`, `'nearest'` or
/// `'midpoint'`.
final class QuantileOptions extends FunctionOptions {
  QuantileOptions({
    this.q = 0.5,
    this.interpolation = 'linear',
    this.skipNulls = true,
    this.minCount = 0,
  }) {
    if (!const [
      'linear',
      'lower',
      'higher',
      'nearest',
      'midpoint',
    ].contains(interpolation)) {
      throw ArgumentError('"$interpolation" is not a valid interpolation');
    }
  }
  final Object q;
  final String interpolation;
  final bool skipNulls;
  final int minCount;
}

/// PyArrow's `TDigestOptions`.
final class TDigestOptions extends FunctionOptions {
  const TDigestOptions({
    this.q = 0.5,
    this.delta = 100,
    this.bufferSize = 500,
    this.skipNulls = true,
    this.minCount = 0,
  });
  final Object q;
  final int delta;
  final int bufferSize;
  final bool skipNulls;
  final int minCount;
}

/// PyArrow's `SkewOptions` of `skew` and `kurtosis`.
final class SkewOptions extends FunctionOptions {
  const SkewOptions({
    this.skipNulls = true,
    this.biased = true,
    this.minCount = 0,
  });
  final bool skipNulls;
  final bool biased;
  final int minCount;
}

/// PyArrow's `IndexOptions`: the [value] to find.
final class IndexOptions extends FunctionOptions {
  const IndexOptions(this.value);
  final Object? value;
}

/// PyArrow's `PivotWiderOptions`: the output field names [keyNames];
/// [unexpectedKeyBehavior] is `'ignore'` or `'raise'`.
final class PivotWiderOptions extends FunctionOptions {
  PivotWiderOptions(this.keyNames, {this.unexpectedKeyBehavior = 'ignore'}) {
    if (unexpectedKeyBehavior != 'ignore' && unexpectedKeyBehavior != 'raise') {
      throw ArgumentError(
        '"$unexpectedKeyBehavior" is not a valid unexpected key behavior',
      );
    }
  }
  final List<String> keyNames;
  final String unexpectedKeyBehavior;
}

/// PyArrow's `RandomOptions`: [initializer] is `'system'` or an integer
/// seed.
final class RandomOptions extends FunctionOptions {
  const RandomOptions({this.initializer = 'system'});
  final Object initializer;
}

final Object _zeroKey = Object();

ArrowInvalid _missingOptions() => ArrowInvalid(
  'Attempted to initialize KernelState from null FunctionOptions',
);

/// The quantile probabilities of [q], checked to lie in [0, 1].
List<double> _probabilities(Object q) {
  final list = switch (q) {
    final num v => [v.toDouble()],
    final List<Object?> v => [for (final x in v) (x! as num).toDouble()],
    _ => throw ArrowTypeError('q must be a number or a list of numbers'),
  };
  for (final p in list) {
    if (!(p >= 0 && p <= 1)) {
      throw ArrowInvalid('Quantile must be between 0 and 1');
    }
  }
  return list;
}

// -------------------------------------------------------------- mode --

Object _mode(List<Object?> args, FunctionOptions? options) {
  _checkArity('mode', args, 1);
  if (options != null && options is! ModeOptions) {
    throw _wrongOptions('mode', options);
  }
  final o = options is ModeOptions ? options : const ModeOptions();
  final data = _wholeArray(_datum(args[0]));
  final type = data.type;
  if (!(type is BooleanType ||
      _isInteger(type) ||
      _isWideFloat(type) ||
      _isWideDecimal(type))) {
    throw _noKernel('mode', [type]);
  }
  if (o.n <= 0) throw ArrowInvalid('ModeOptions::n must be positive');
  final outType = StructType([Field('mode', type), Field('count', int64())]);
  final valid = data.length - data.nullCount;
  Array result(List<int> rows, List<int> counts) => Array.fromStructArrays([
    _takeArray(data, rows),
    _arrayOf(counts, int64()),
  ], fields: outType.fields);
  if (!o.skipNulls && data.nullCount > 0 || valid < o.minCount) {
    return result([], []);
  }
  final hashKey = _hashKeys(data);
  final doubles = type is FloatingType ? _float64s(data) : null;
  // 0.0 and -0.0 are one value here.
  Object keyAt(int i) =>
      doubles != null && doubles[i] == 0 ? _zeroKey : hashKey(i);

  final first = <Object, int>{};
  final counts = <Object, int>{};
  for (var i = 0; i < data.length; i++) {
    if (!data._isValid(i)) continue;
    final key = keyAt(i);
    first.putIfAbsent(key, () => i);
    counts[key] = (counts[key] ?? 0) + 1;
  }
  final sortKey = _sortKeys(data).single;
  final keys = first.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      if (byCount != 0) return byCount;
      final x = first[a]!;
      final y = first[b]!;
      final cx = sortKey.classes[x];
      final cy = sortKey.classes[y];
      if (cx != cy) return cx - cy;
      return sortKey.compare(x, y);
    });
  final top = keys.take(o.n).toList();
  return result(
    [for (final k in top) first[k]!],
    [for (final k in top) counts[k]!],
  );
}

// ---------------------------------------------------------- quantile --

/// The sorted valid values of [data] as doubles, or null when the
/// options make the result null.
Float64List? _sortedDoubles(Array data, bool skipNulls, int minCount) {
  final valid = data.length - data.nullCount;
  if (!skipNulls && data.nullCount > 0 || valid < minCount) return null;
  final all = _doublesOf(data);
  final values = Float64List(valid);
  var k = 0;
  for (var i = 0; i < data.length; i++) {
    if (data._isValid(i)) values[k++] = all[i];
  }
  return values..sort();
}

Object _quantile(List<Object?> args, FunctionOptions? options) {
  _checkArity('quantile', args, 1);
  if (options != null && options is! QuantileOptions) {
    throw _wrongOptions('quantile', options);
  }
  final o = options is QuantileOptions ? options : QuantileOptions();
  final data = _wholeArray(_datum(args[0]));
  final type = data.type;
  if (!(_isInteger(type) || _isWideFloat(type) || type is DecimalType)) {
    throw _noKernel('quantile', [type]);
  }
  final qs = _probabilities(o.q);
  var values = _sortedDoubles(data, o.skipNulls, o.minCount);
  // NaN is not ordered: Arrow drops it.
  if (values != null) {
    values = Float64List.fromList([
      for (final v in values)
        if (!v.isNaN) v,
    ]);
  }
  final keepType =
      o.interpolation == 'lower' ||
      o.interpolation == 'higher' ||
      o.interpolation == 'nearest';
  final outType = keepType ? type : float64();
  if (values == null || values.isEmpty) return _nullArray(outType, qs.length);
  final n = values.length;
  final out = Float64List(qs.length);
  final picks = <int>[];
  for (var k = 0; k < qs.length; k++) {
    final index = qs[k] * (n - 1);
    final lower = index.floor();
    final fraction = index - lower;
    final lo = values[lower];
    final hi = values[math.min(lower + 1, n - 1)];
    picks.add(switch (o.interpolation) {
      'lower' => lower,
      'higher' => fraction == 0 ? lower : math.min(lower + 1, n - 1),
      _ =>
        fraction < 0.5 || fraction == 0.5 && lower.isEven
            ? lower
            : math.min(lower + 1, n - 1),
    });
    out[k] = switch (o.interpolation) {
      'midpoint' => fraction == 0 ? lo : lo / 2 + hi / 2,
      _ => fraction == 0 ? lo : (1 - fraction) * lo + fraction * hi,
    };
  }
  if (!keepType || outType is FloatingType && outType == float64()) {
    if (keepType) {
      return _fromFloat64s(
        float64(),
        Float64List.fromList([for (final p in picks) values[p]]),
        null,
      );
    }
    return _fromFloat64s(float64(), out, null);
  }
  // Pick the exact values: integers beyond 2^53 do not survive doubles.
  final key = _sortKeys(data).single;
  final order = [
    for (final i in _sortOrder(data.length, [key], [false], [false]))
      if (key.classes[i] == 0) i,
  ];
  return _takeArray(data, [for (final p in picks) order[p]]);
}

// ----------------------------------------------------------- tdigest --

Object _tdigest(
  List<Object?> args,
  FunctionOptions? options, {
  bool median = false,
}) {
  final name = median ? 'approximate_median' : 'tdigest';
  _checkArity(name, args, 1);
  final (qs, skipNulls, minCount) = switch (options) {
    null when median => ([0.5], true, 1),
    null => ([0.5], true, 0),
    ScalarAggregateOptions(:final skipNulls, :final minCount) when median => (
      [0.5],
      skipNulls,
      minCount,
    ),
    TDigestOptions(:final q, :final skipNulls, :final minCount) when !median =>
      (_probabilities(q), skipNulls, minCount),
    _ => throw _wrongOptions(name, options),
  };
  final data = _wholeArray(_datum(args[0]));
  final type = data.type;
  if (!(_isInteger(type) || _isWideFloat(type) || _isWideDecimal(type))) {
    throw _noKernel(name, [type]);
  }
  final valid = data.length - data.nullCount;
  _TDigest digestOf(Array chunk) {
    final digest = _TDigest(
      options is TDigestOptions ? options.delta : 100,
      options is TDigestOptions ? options.bufferSize : 500,
    );
    if (skipNulls || data.nullCount == 0) {
      final all = _doublesOf(chunk);
      for (var i = 0; i < chunk.length; i++) {
        if (chunk._isValid(i) && !all[i].isNaN) digest.add(all[i]);
      }
    }
    return digest;
  }

  // Arrow digests each chunk on its own and merges the digests.
  final input = _datum(args[0]);
  final chunks = input is ChunkedArray ? input.chunks : [data];
  final digest = digestOf(chunks.isEmpty ? data : chunks.first);
  digest.merge([for (final c in chunks.skip(1)) digestOf(c)]);
  final empty =
      !skipNulls && data.nullCount > 0 || valid < minCount || digest.isEmpty;
  final out = <double?>[for (final q in qs) empty ? null : digest.quantile(q)];
  if (median) return scalar(out.single, type: float64());
  return _arrayOf(out, float64());
}

/// Arrow's t-digest (arrow/util/tdigest.cc) with the k1 scale function,
/// reproduced step by step so that estimates match to the last bit.
final class _TDigest {
  _TDigest(int delta, this.bufferSize)
    : delta = delta > 10 ? delta : 10,
      norm = (delta > 10 ? delta : 10) / (2 * math.pi);

  final int delta;
  final int bufferSize;
  final double norm;
  final List<double> _input = [];
  var _means = <double>[];
  var _weights = <double>[];
  double _total = 0;
  double _min = double.maxFinite;
  double _max = -double.maxFinite;

  bool get isEmpty => _total == 0 && _input.isEmpty;

  double _k(double q) => norm * math.asin(2 * q - 1);
  double _q(double k) => (math.sin(k / norm) + 1) / 2;

  void add(double value) {
    if (_input.length == bufferSize) _mergeInput();
    _input.add(value);
  }

  void _mergeInput() {
    if (_input.isEmpty) return;
    _total += _input.length;
    _input.sort();
    _min = math.min(_min, _input.first);
    _max = math.max(_max, _input.last);
    final merger = _Merger(this);
    final merge = merger.add;

    var t = 0;
    var i = 0;
    while (t < _means.length && i < _input.length) {
      if (_means[t] < _input[i]) {
        merge(_means[t], _weights[t]);
        t++;
      } else {
        merge(_input[i++], 1);
      }
    }
    for (; t < _means.length; t++) {
      merge(_means[t], _weights[t]);
    }
    for (; i < _input.length; i++) {
      merge(_input[i], 1);
    }
    _input.clear();
    _means = merger.means;
    _weights = merger.weights;
  }

  /// Merges the centroids of [others] into this digest.
  void merge(List<_TDigest> others) {
    _mergeInput();
    final means = [..._means];
    final weights = [..._weights];
    for (final other in others) {
      other._mergeInput();
      if (other._means.isEmpty) continue;
      means.addAll(other._means);
      weights.addAll(other._weights);
      _total += other._total;
      _min = math.min(_min, other._min);
      _max = math.max(_max, other._max);
    }
    if (others.isEmpty) return;
    final order = List<int>.generate(means.length, (i) => i)
      ..sort((a, b) {
        final c = means[a].compareTo(means[b]);
        return c != 0 ? c : a - b;
      });
    final merged = _Merger(this);
    for (final i in order) {
      merged.add(means[i], weights[i]);
    }
    _means = merged.means;
    _weights = merged.weights;
  }

  double quantile(double q) {
    _mergeInput();
    final n = _means.length;
    if (q < 0 || q > 1 || n == 0) return double.nan;
    double lerp(double a, double b, double t) => a + t * (b - a);
    final index = q * _total;
    if (index <= 1) return _min;
    if (index >= _total - 1) return _max;
    var ci = 0;
    var sum = 0.0;
    for (; ci < n; ci++) {
      sum += _weights[ci];
      if (index <= sum) break;
    }
    var diff = index + _weights[ci] / 2 - sum;
    if (_weights[ci] == 1 && diff.abs() < 0.5) return _means[ci];
    var left = ci;
    var right = ci;
    if (diff > 0) {
      if (right == n - 1) {
        return lerp(_means[right], _max, diff / (_weights[right] / 2));
      }
      right++;
    } else {
      if (left == 0) {
        return lerp(_min, _means[0], index / (_weights[0] / 2));
      }
      left--;
      diff += _weights[left] / 2 + _weights[right] / 2;
    }
    diff /= _weights[left] / 2 + _weights[right] / 2;
    return lerp(_means[left], _means[right], diff);
  }
}

/// Arrow's `TDigestMerger`: folds a sorted stream of centroids into
/// centroids no larger than the scale function allows.
final class _Merger {
  _Merger(this.digest);
  final _TDigest digest;
  final means = <double>[];
  final weights = <double>[];
  var _soFar = 0.0;
  var _limit = -1.0;

  void add(double mean, double weight) {
    final total = digest._total;
    final w = _soFar + weight;
    if (w <= _limit) {
      final last = weights.length - 1;
      weights[last] += weight;
      means[last] += (mean - means[last]) * weight / weights[last];
    } else {
      final next = total * digest._q(digest._k(_soFar / total) + 1);
      _limit = next <= _limit ? total : next;
      means.add(mean);
      weights.add(weight);
    }
    _soFar = w;
  }
}

// ----------------------------------------------------- skew, kurtosis --

Object _moments(String name, List<Object?> args, FunctionOptions? options) {
  _checkArity(name, args, 1);
  if (options != null && options is! SkewOptions) {
    throw _wrongOptions(name, options);
  }
  final o = options is SkewOptions ? options : const SkewOptions();
  final data = _wholeArray(_datum(args[0]));
  final type = data.type;
  if (!(_isInteger(type) || _isWideFloat(type) || type is DecimalType)) {
    throw _noKernel(name, [type]);
  }
  final valid = data.length - data.nullCount;
  if (!o.skipNulls && data.nullCount > 0 || valid < o.minCount || valid == 0) {
    return scalar(null, type: float64());
  }
  final all = _doublesOf(data);
  var mean = 0.0;
  for (var i = 0; i < data.length; i++) {
    if (data._isValid(i)) mean += all[i];
  }
  mean /= valid;
  var m2 = 0.0;
  var m3 = 0.0;
  var m4 = 0.0;
  for (var i = 0; i < data.length; i++) {
    if (!data._isValid(i)) continue;
    final d = all[i] - mean;
    m2 += d * d;
    m3 += d * d * d;
    m4 += d * d * d * d;
  }
  final n = valid.toDouble();
  m2 /= n;
  m3 /= n;
  m4 /= n;
  double result;
  if (name == 'skew') {
    if (!o.biased && valid < 3) return scalar(null, type: float64());
    result = m3 / math.pow(m2, 1.5);
    if (!o.biased) result = result * math.sqrt(n * (n - 1)) / (n - 2);
  } else {
    if (!o.biased && valid < 4) return scalar(null, type: float64());
    result = m4 / (m2 * m2) - 3;
    if (!o.biased) {
      result = ((n + 1) * result + 6) * (n - 1) / ((n - 2) * (n - 3));
    }
  }
  return scalar(result, type: float64());
}

// -------------------------------------------------------- first_last --

Object _firstLast(List<Object?> args, FunctionOptions? options) {
  _checkArity('first_last', args, 1);
  final data = _wholeArray(_datum(args[0]));
  final type = data.type;
  if (!_hasAggregateKernel('first', type, grouped: false) ||
      type is DurationType) {
    throw _noKernel('first_last', [type]);
  }
  final o = switch (options) {
    null => const ScalarAggregateOptions(minCount: 1),
    final ScalarAggregateOptions o => o,
    _ => throw _wrongOptions('first_last', options),
  };
  final first = _aggregateColumn('first', data, o);
  final last = _aggregateColumn('last', data, o);
  return Array.fromStructArrays([first, last], names: ['first', 'last'])[0];
}

// ------------------------------------------------------------- index --

Object _indexFunction(List<Object?> args, FunctionOptions? options) {
  _checkArity('index', args, 1);
  if (options is! IndexOptions) throw _missingOptions();
  final data = _wholeArray(_datum(args[0]));
  final type = data.type;
  final value = options.value is Scalar
      ? options.value! as Scalar
      : scalar(options.value);
  if (type is DictionaryType ||
      _childFields(type).isNotEmpty ||
      type is FloatingType && type.bitWidth == 16 ||
      type is DecimalType && !_isWideDecimal(type) ||
      type is DurationType ||
      type is IntervalType ||
      type is RunEndEncodedType ||
      type is ExtensionType) {
    throw _noKernel('index', [type]);
  }
  if (value.type != type && value.type is! NullType) {
    throw ArrowTypeError(
      'Expected IndexOptions.value to be of type $type, but got '
      '${value.type}',
    );
  }
  if (!value.isValid) return scalar(-1, type: int64());
  return _indexOf(data, value, null, null);
}

// ------------------------------------------------------- pivot_wider --

Object _pivotWider(List<Object?> args, FunctionOptions? options) {
  _checkArity('pivot_wider', args, 2);
  if (options is! PivotWiderOptions) throw _missingOptions();
  final keys = _wholeArray(_datum(args[0]));
  final values = _wholeArray(_datum(args[1]));
  final keyType = keys.type;
  if (!(keyType is Utf8Type ||
          keyType is BinaryType ||
          _isInteger(keyType) ||
          keyType is FixedSizeBinaryType) ||
      _isView(keyType)) {
    throw _noKernel('pivot_wider', [keyType, values.type]);
  }
  final names = options.keyNames;
  if (names.toSet().length != names.length) {
    throw ArgumentError('Duplicate key name in PivotWiderOptions');
  }
  // The key names in the key type: integers parse, binaries are bytes.
  final nameValues = keyType is Utf8Type
      ? null
      : _castArray(_arrayOf(names, string()), keyType);
  if (keys.length != values.length) {
    throw ArrowInvalid('Array arguments must all be the same length');
  }
  final rows = List<int?>.filled(names.length, null);
  for (var i = 0; i < keys.length; i++) {
    if (!keys._isValid(i)) {
      throw ArgumentError('pivot key cannot be null');
    }
    final raw = keys._rawValue(i)!;
    final key = raw is _StringValue ? raw.value : '$raw';
    final slot = nameValues == null
        ? names.indexOf(key)
        : [
                for (var k = 0; k < names.length; k++)
                  if (_rawEquals(keyType, nameValues._rawValue(k)!, raw)) k,
              ].firstOrNull ??
              -1;
    if (slot < 0) {
      if (options.unexpectedKeyBehavior == 'raise') {
        throw ArgumentError('Unexpected pivot key: $key');
      }
      continue;
    }
    if (rows[slot] != null) {
      throw ArrowInvalid(
        "Encountered more than one non-null value for the same pivot key "
        "'$key'",
      );
    }
    if (values._isValid(i)) rows[slot] = i;
  }
  return Array.fromStructArrays(
    [
      for (final r in rows) _takeArray(values, [r]),
    ],
    fields: [for (final n in names) Field(n, values.type)],
  )[0];
}

// ------------------------------------------------------------ random --

/// [length] uniform doubles in [0, 1), seeded by [options].
Array _random(int length, FunctionOptions? options) {
  if (options != null && options is! RandomOptions) {
    throw _wrongOptions('random', options);
  }
  final initializer = options is RandomOptions ? options.initializer : 'system';
  final generator = switch (initializer) {
    'system' => math.Random.secure(),
    final int seed => math.Random(seed),
    _ => throw ArgumentError('initializer must be "system" or an int'),
  };
  if (length < 0) throw ArrowInvalid('Negative length: $length');
  return _fromFloat64s(
    float64(),
    Float64List.fromList([
      for (var i = 0; i < length; i++) generator.nextDouble(),
    ]),
    null,
  );
}

final Map<String, _ComputeFunction> _statisticsFunctions = {
  'mode': _mode,
  'quantile': _quantile,
  'tdigest': _tdigest,
  'approximate_median': (args, options) =>
      _tdigest(args, options, median: true),
  for (final name in ['skew', 'kurtosis'])
    name: (args, options) => _moments(name, args, options),
  'first_last': _firstLast,
  'index': _indexFunction,
  'count_all': (args, _) {
    _checkArity('count_all', args, 0);
    return scalar(0, type: int64());
  },
  'pivot_wider': _pivotWider,
  'random': (args, options) {
    _checkArity('random', args, 1);
    final length = args.single;
    if (length is! int) throw ArrowTypeError('random takes a length');
    return _random(length, options);
  },
};
