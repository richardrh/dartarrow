part of 'core.dart';

// Column statistics: computed when writing, read from the footer as
// PyArrow's `parquet.Statistics`, and used to skip row groups in readTable.

/// Arrow C++ drops a min or max longer than this.
const _pqMaxStatisticsSize = 4096;

/// Compares values [a] and [b] of [data] in [order].
int _pqCompareValues(_PqData data, int order, int a, int b) {
  switch (order) {
    case _pqOrderBytes || _pqOrderDecimal:
      final bytes = data.isBinary ? data.bytes! : data.fixed!;
      final sa = data.isBinary ? data.starts![a] : a * data.width;
      final sb = data.isBinary ? data.starts![b] : b * data.width;
      final la = data.isBinary ? data.lengthOf(a) : data.width;
      final lb = data.isBinary ? data.lengthOf(b) : data.width;
      if (order == _pqOrderDecimal && la > 0 && lb > 0) {
        final na = bytes[sa] >= 0x80, nb = bytes[sb] >= 0x80;
        if (na != nb) return na ? -1 : 1;
      }
      final common = math.min(la, lb);
      for (var k = 0; k < common; k++) {
        final d = bytes[sa + k] - bytes[sb + k];
        if (d != 0) return d;
      }
      return la - lb;
    default:
      return _pqNumber(data, order, a).compareTo(_pqNumber(data, order, b));
  }
}

/// Value [i] as a number to compare; unsigned values are offset.
num _pqNumber(_PqData data, int order, int i) {
  final bytes = ByteData.sublistView(data.fixed!);
  switch (data.physical) {
    case _pqBoolean:
      return data.fixed![i];
    case _pqInt32:
      return order == _pqOrderUnsigned
          ? bytes.getUint32(i * 4, Endian.little)
          : bytes.getInt32(i * 4, Endian.little);
    case _pqInt64:
      final v = bytes.getInt64(i * 8, Endian.little);
      return order == _pqOrderUnsigned ? v ^ (1 << 63) : v;
    case _pqFloat:
      return bytes.getFloat32(i * 4, Endian.little);
    case _pqDouble:
      return bytes.getFloat64(i * 8, Endian.little);
    default: // Half floats.
      return _halfToDouble(bytes.getUint16(i * 2, Endian.little));
  }
}

Uint8List _pqValueBytes(_PqData data, int i) => data.isBinary
    ? Uint8List.fromList(
        Uint8List.sublistView(data.bytes!, data.starts![i], data.ends![i]),
      )
    : Uint8List.fromList(
        Uint8List.sublistView(
          data.fixed!,
          i * data.width,
          (i + 1) * data.width,
        ),
      );

/// The PLAIN bytes of the smallest and largest value in `[from, to)`, or
/// null without any (NaN is ignored, a zero minimum is -0 and a zero maximum
/// +0, as Arrow C++).
(Uint8List, Uint8List)? _pqMinMax(_PqData data, int order, int from, int to) {
  final floating = order == _pqOrderFloat || order == _pqOrderHalf;
  var min = -1, max = -1;
  final fixed = data.fixed;
  final view = fixed == null ? null : ByteData.sublistView(fixed);
  switch ((data.physical, order)) {
    case (_pqBoolean, _):
      if (from < to) {
        min = max = from;
        for (var i = from; i < to; i++) {
          if (fixed![i] == 0) min = i;
          if (fixed[i] == 1) max = i;
        }
      }
    case (_pqInt32 || _pqInt64, _pqOrderSigned || _pqOrderUnsigned):
      final wide = data.physical == _pqInt64;
      final unsigned = order == _pqOrderUnsigned;
      final flip = unsigned && wide ? 1 << 63 : 0;
      var low = 0, high = 0;
      for (var i = from; i < to; i++) {
        final v = wide
            ? view!.getInt64(i * 8, Endian.little) ^ flip
            : unsigned
            ? view!.getUint32(i * 4, Endian.little)
            : view!.getInt32(i * 4, Endian.little);
        if (min < 0 || v < low) {
          low = v;
          min = i;
        }
        if (max < 0 || v > high) {
          high = v;
          max = i;
        }
      }
    case (_pqFloat || _pqDouble, _):
      final wide = data.physical == _pqDouble;
      var low = 0.0, high = 0.0;
      for (var i = from; i < to; i++) {
        final v = wide
            ? view!.getFloat64(i * 8, Endian.little)
            : view!.getFloat32(i * 4, Endian.little);
        if (v.isNaN) continue;
        if (min < 0 || v < low) {
          low = v;
          min = i;
        }
        if (max < 0 || v > high) {
          high = v;
          max = i;
        }
      }
    default:
      for (var i = from; i < to; i++) {
        if (floating && _pqNumber(data, order, i).isNaN) continue;
        if (min < 0) {
          min = max = i;
          continue;
        }
        if (_pqCompareValues(data, order, i, min) < 0) min = i;
        if (_pqCompareValues(data, order, i, max) > 0) max = i;
      }
  }
  if (min < 0) return null;
  if (data.physical == _pqBoolean) {
    return (
      Uint8List.fromList([data.fixed![min]]),
      Uint8List.fromList([data.fixed![max]]),
    );
  }
  final low = _pqValueBytes(data, min), high = _pqValueBytes(data, max);
  if (floating) {
    final last = data.width - 1;
    if (_pqNumber(data, order, min) == 0) {
      low.fillRange(0, low.length, 0);
      low[last] = 0x80;
    }
    if (_pqNumber(data, order, max) == 0) high.fillRange(0, high.length, 0);
  }
  return (low, high);
}

/// The Statistics struct of values `[from, to)` with [nulls].
Map<int, _TValue?> _pqStatistics(
  _PqLeaf leaf,
  _PqData data,
  int from,
  int to,
  int nulls,
) {
  final range = _pqMinMax(data, leaf.order, from, to);
  final min = range == null || range.$1.length > _pqMaxStatisticsSize
      ? null
      : range.$1;
  final max = range == null || range.$2.length > _pqMaxStatisticsSize
      ? null
      : range.$2;
  final legacy = leaf.signedOrder;
  return {
    if (legacy && max != null) 1: _tbin(max),
    if (legacy && min != null) 2: _tbin(min),
    3: _ti64(nulls),
    if (max != null) 5: _tbin(max),
    if (min != null) 6: _tbin(min),
    if (max != null) 7: _tbool(true),
    if (min != null) 8: _tbool(true),
  };
}

/// The ColumnIndex of [pages], or null if a page has no usable bounds.
Map<int, _TValue?>? _pqColumnIndex(
  _PqLeaf leaf,
  _PqData data,
  List<_PqPage> pages,
) {
  final nullPages = <Object>[];
  final mins = <Object>[], maxs = <Object>[];
  final nulls = <Object>[];
  final bounds = <(int, int)?>[];
  for (final page in pages) {
    final range = _pqMinMax(data, leaf.order, page.from, page.to);
    final empty = page.from == page.to;
    if (range == null && !empty) return null;
    if (range != null &&
        (range.$1.length > _pqMaxStatisticsSize ||
            range.$2.length > _pqMaxStatisticsSize)) {
      return null;
    }
    nullPages.add(empty);
    mins.add(range?.$1 ?? Uint8List(0));
    maxs.add(range?.$2 ?? Uint8List(0));
    nulls.add(page.nulls);
    bounds.add(empty ? null : (page.from, page.to));
  }
  // Ascending or descending if every bound moves the same way.
  var ascending = true, descending = true;
  int compareBytes(Uint8List a, Uint8List b) {
    if (data.isBinary || data.physical == _pqFixed) {
      final all = Uint8List.fromList([...a, ...b]);
      return _pqCompareValues(
        _PqData.binary(
          all,
          Int64List.fromList([0, a.length]),
          Int64List.fromList([a.length, all.length]),
        ),
        leaf.order == _pqOrderDecimal ? _pqOrderDecimal : _pqOrderBytes,
        0,
        1,
      );
    }
    final both = _PqData.fixed(
      data.physical,
      a.length,
      Uint8List.fromList([...a, ...b]),
      2,
    );
    return _pqCompareValues(both, leaf.order, 0, 1);
  }

  int? previous;
  for (var i = 0; i < pages.length; i++) {
    if (bounds[i] == null) continue;
    if (previous != null) {
      final p = previous;
      final minOrder = compareBytes(mins[p] as Uint8List, mins[i] as Uint8List);
      final maxOrder = compareBytes(maxs[p] as Uint8List, maxs[i] as Uint8List);
      if (minOrder > 0 || maxOrder > 0) ascending = false;
      if (minOrder < 0 || maxOrder < 0) descending = false;
    }
    previous = i;
  }
  return {
    1: _tlist(_tBool, nullPages),
    2: _tlist(_tBinary, mins),
    3: _tlist(_tBinary, maxs),
    4: _ti32(ascending ? 1 : (descending ? 2 : 0)),
    5: _tlist(_tI64, nulls),
  };
}

// ---------------------------------------------------------------- read --

/// The statistics of a column chunk, as PyArrow's `parquet.Statistics`.
///
/// As Arrow C++, the bounds are `min_value` and `max_value` when the file
/// declares the type-defined column order, else the deprecated `min` and
/// `max` of signed types; other bounds are not trusted.
final class Statistics {
  Statistics._(
    _ThriftStruct stats,
    this.physicalType,
    this._element,
    this._chunkValues,
    int? columnOrder,
  ) : nullCount = stats.soft<int>(3),
      distinctCount = stats.soft<int>(4) {
    final typeDefined = columnOrder == 1;
    final signed = _pqSortOrder(_element) == _pqOrderSigned;
    final usable =
        (columnOrder == null || typeDefined) &&
        physicalType != 'INT96' &&
        switch (_element) {
          final element? => _pqLogicalFits(element),
          null => true,
        };
    Uint8List? bound(int current, int deprecated) => !usable
        ? null
        : typeDefined
        ? stats.soft<Uint8List>(current)
        : (signed ? stats.soft<Uint8List>(deprecated) : null);
    final min = bound(6, 2), max = bound(5, 1);
    final both = min != null && max != null;
    minRaw = both ? min : null;
    maxRaw = both ? max : null;
    isMinExact = typeDefined ? stats.soft<bool>(8) ?? false : both;
    isMaxExact = typeDefined ? stats.soft<bool>(7) ?? false : both;
  }

  final _PqElement? _element;
  final int _chunkValues;

  /// The stored type, such as `INT64`.
  final String physicalType;

  /// Nulls, including empty and null lists above the leaf; null if unknown.
  final int? nullCount;

  /// Distinct values, if the writer counted them.
  final int? distinctCount;

  /// The PLAIN bytes of the bounds, or null without both.
  late final Uint8List? minRaw;
  late final Uint8List? maxRaw;

  /// Whether the bounds are values of the column, not truncated.
  late final bool isMinExact;
  late final bool isMaxExact;

  bool get hasNullCount => nullCount != null;
  bool get hasDistinctCount => distinctCount != null;
  bool get hasMinMax => minRaw != null;

  /// Non-null values.
  int get numValues => _chunkValues - (nullCount ?? 0);

  /// The Parquet logical type, such as `String` or `None`.
  String get logicalType => switch (_element) {
    final element? => _pqLogicalName(element),
    null => 'None',
  };

  /// The legacy converted type, such as `UTF8` or `NONE`.
  String get convertedType => switch (_element) {
    final element? => _pqConvertedName(element),
    null => 'NONE',
  };

  /// The smallest value, as the Parquet type of the column reads it.
  Object? get min => minRaw == null ? null : _decode(minRaw!);

  /// The largest value.
  Object? get max => maxRaw == null ? null : _decode(maxRaw!);

  Object? _decode(Uint8List raw) {
    final element = _element;
    if (element == null) return raw;
    final array = _pqBoundsArray(element, null, [raw]);
    return array?.toDartList().single;
  }

  @override
  String toString() =>
      '<Statistics has_min_max=$hasMinMax min=$min max=$max '
      'null_count=$nullCount distinct_count=$distinctCount '
      'num_values=$numValues physical_type=$physicalType>';
}

const _pqConvertedNames = {
  0: 'UTF8',
  1: 'MAP',
  2: 'MAP_KEY_VALUE',
  3: 'LIST',
  4: 'ENUM',
  5: 'DECIMAL',
  6: 'DATE',
  7: 'TIME_MILLIS',
  8: 'TIME_MICROS',
  9: 'TIMESTAMP_MILLIS',
  10: 'TIMESTAMP_MICROS',
  11: 'UINT_8',
  12: 'UINT_16',
  13: 'UINT_32',
  14: 'UINT_64',
  15: 'INT_8',
  16: 'INT_16',
  17: 'INT_32',
  18: 'INT_64',
  19: 'JSON',
  20: 'BSON',
  21: 'INTERVAL',
};

String _pqUnitName(int? unit) => switch (unit) {
  1 => 'milliseconds',
  2 => 'microseconds',
  _ => 'nanoseconds',
};

/// The logical type as Arrow C++ prints it, derived from the converted type
/// in files without one.
String _pqLogicalName(_PqElement element) {
  final logical = element.logical;
  if (logical == null) {
    final converted = element.converted;
    String integer(int c) =>
        'Int(bitWidth=${8 << ((c - 11) % 4)}, isSigned=${c >= 15})';
    return switch (converted) {
      0 => 'String',
      1 || 2 => 'Map',
      3 => 'List',
      4 => 'Enum',
      5 =>
        'Decimal(precision=${element.fields.get<int>(8)}, '
            'scale=${element.fields.get<int>(7) ?? 0})',
      6 => 'Date',
      7 || 8 =>
        'Time(isAdjustedToUTC=true, timeUnit=${_pqUnitName(converted! - 6)})',
      9 || 10 =>
        'Timestamp(isAdjustedToUTC=true, timeUnit=${_pqUnitName(converted! - 8)}, '
            'is_from_converted_type=true, force_set_converted_type=false)',
      final int c when c >= 11 && c <= 18 => integer(c),
      19 => 'JSON',
      20 => 'BSON',
      21 => 'Interval',
      _ => 'None',
    };
  }
  final (id, fields) = logical;
  String unit() => _pqUnitName(fields.get<_ThriftStruct>(2)?.keys.firstOrNull);
  if (!_pqLogicalFits(element)) return 'Undefined';
  return switch (id) {
    1 => 'String',
    2 => 'Map',
    3 => 'List',
    4 => 'Enum',
    5 =>
      'Decimal(precision=${fields.get<int>(2)}, scale=${fields.get<int>(1)})',
    6 => 'Date',
    7 =>
      'Time(isAdjustedToUTC=${fields.get<bool>(1) ?? false}, '
          'timeUnit=${unit()})',
    8 =>
      'Timestamp(isAdjustedToUTC=${fields.get<bool>(1) ?? false}, '
          'timeUnit=${unit()}, is_from_converted_type=false, '
          'force_set_converted_type=false)',
    10 =>
      'Int(bitWidth=${fields.get<int>(1)}, '
          'isSigned=${fields.get<bool>(2) ?? true})',
    11 => 'Null',
    12 => 'JSON',
    13 => 'BSON',
    14 => 'UUID',
    15 => 'Float16',
    _ => 'Undefined',
  };
}

/// Whether the logical annotation of [element] applies to its physical type.
bool _pqLogicalFits(_PqElement element) {
  final logical = element.logical;
  if (logical == null) return true;
  final physical = element.physical;
  final width = element.fields.get<int>(2);
  return switch (logical.$1) {
    14 => physical == _pqFixed && width == 16,
    15 => physical == _pqFixed && width == 2,
    _ => true,
  };
}

/// The converted type as PyArrow reports it: that of the logical type when
/// there is one.
String _pqConvertedName(_PqElement element) {
  final logical = element.logical;
  if (logical == null) return _pqConvertedNames[element.converted] ?? 'NONE';
  if (!_pqLogicalFits(element)) return 'UNKNOWN';
  final (id, fields) = logical;
  final adjusted = (id == 7 || id == 8) && (fields.get<bool>(1) ?? false);
  final unit = adjusted ? fields.get<_ThriftStruct>(2)?.keys.firstOrNull : null;
  return switch (id) {
    1 => 'UTF8',
    2 => 'MAP',
    3 => 'LIST',
    4 => 'ENUM',
    5 => 'DECIMAL',
    6 => 'DATE',
    7 when adjusted && unit == 1 => 'TIME_MILLIS',
    7 when adjusted && unit == 2 => 'TIME_MICROS',
    8 when adjusted && unit == 1 => 'TIMESTAMP_MILLIS',
    8 when adjusted && unit == 2 => 'TIMESTAMP_MICROS',
    10 => switch ((fields.get<int>(1), fields.get<bool>(2) ?? true)) {
      (8, true) => 'INT_8',
      (16, true) => 'INT_16',
      (32, true) => 'INT_32',
      (64, true) => 'INT_64',
      (8, false) => 'UINT_8',
      (16, false) => 'UINT_16',
      (32, false) => 'UINT_32',
      _ => 'UINT_64',
    },
    12 => 'JSON',
    13 => 'BSON',
    _ => 'NONE',
  };
}

/// How min and max of [element] compare: signed, unsigned or unknown.
int _pqSortOrder(_PqElement? element) {
  if (element == null) return _pqOrderNone;
  final physical = element.physical;
  final logical = element.logical?.$1;
  final converted = element.converted;
  if (logical != null && _pqLogicalFits(element)) {
    switch (logical) {
      case 1 || 4 || 12 || 13 || 14:
        return _pqOrderUnsigned;
      case 5 || 6 || 7 || 8 || 15:
        return _pqOrderSigned;
      case 10:
        return element.logical!.$2.get<bool>(2) ?? true
            ? _pqOrderSigned
            : _pqOrderUnsigned;
    }
  } else if (logical == null) {
    switch (converted) {
      case 0 || 4 || 19 || 20 || 11 || 12 || 13 || 14:
        return _pqOrderUnsigned;
      case 5 || 6 || 7 || 8 || 9 || 10 || 15 || 16 || 17 || 18:
        return _pqOrderSigned;
      case 1 || 2 || 3 || 21:
        return _pqOrderNone;
    }
  }
  return switch (physical) {
    _pqBoolean ||
    _pqInt32 ||
    _pqInt64 ||
    _pqFloat ||
    _pqDouble ||
    _pqInt96 => _pqOrderSigned,
    _pqByteArray || _pqFixed => _pqOrderUnsigned,
    _ => _pqOrderNone,
  };
}

/// Whether Arrow C++ trusts the statistics a writer [createdBy] stored, as
/// `ApplicationVersion::HasCorrectStatistics`.
bool _pqCorrectStatistics(
  String? createdBy,
  int physical,
  int order,
  Uint8List? min,
  Uint8List? max,
) {
  var application = 'unknown';
  var version = const [0, 0, 0];
  if (createdBy != null) {
    final match = RegExp(
      r'^(.*?)\s+version\s*(?:([^(]*?)\s*(?:\(\s*build\s*([^)]*?)\s*\))?)?$',
    ).firstMatch(createdBy);
    if (match != null) {
      application = match[1]!.toLowerCase();
      final numbers = RegExp(r'\d+')
          .allMatches(match[2] ?? '')
          .take(3)
          .toList();
      version = [
        for (var i = 0; i < 3; i++)
          i < numbers.length ? int.parse(numbers[i][0]!) : 0,
      ];
    } else {
      application = createdBy.toLowerCase();
    }
  }
  bool before(String app, int major, int minor, int patch) {
    if (application != app) return false;
    for (final (i, part) in [major, minor, patch].indexed) {
      if (version[i] != part) return version[i] < part;
    }
    return false;
  }

  if (before('parquet-cpp', 1, 3, 0) || before('parquet-mr', 1, 10, 0)) {
    final equal = min != null && max != null && _pqSameBytes(min, max);
    if (order != _pqOrderSigned && !equal) return false;
    if (physical != _pqFixed && physical != _pqByteArray) return true;
  }
  if (application == 'unknown') return true;
  if (order == _pqOrderNone) return false;
  return !before('parquet-mr', 1, 8, 0);
}

/// An array of [raws] (PLAIN bytes without length prefix) as [element] in
/// [type] (default its Parquet type); null if the type cannot hold them.
Array? _pqBoundsArray(
  _PqElement element,
  DataType? type,
  List<Uint8List> raws,
) {
  final physical = element.physical!;
  final width = switch (physical) {
    _pqBoolean => 1,
    _pqInt32 || _pqFloat => 4,
    _pqInt64 || _pqDouble => 8,
    _pqInt96 => 12,
    _pqByteArray => 0,
    _ => element.fields.get<int>(2) ?? 0,
  };
  final values = _PqValues(physical, width);
  final sink = _PqSink();
  for (final raw in raws) {
    if (physical == _pqByteArray) sink.int32(raw.length);
    if (width > 0 && raw.length != width) return null;
    sink.add(raw);
  }
  try {
    if (physical == _pqBoolean) {
      values
        ..data = Uint8List.fromList(sink.take())
        ..size = raws.length
        ..count = raws.length;
    } else {
      values.addPlain(sink.take(), raws.length);
    }
    final field = Field('', type ?? _pqLeafType(element));
    final node = _PqNode(
      field,
      (def: 0, rep: 0, ancestor: 0),
      const [],
      element,
    );
    return _pqLeafArray(node, _PqColumn(raws.length, null, null, values));
  } on Object {
    return null;
  }
}

// ------------------------------------------------------------- pruning --

/// Whether the statistics of [file]'s row group [group] prove that no row
/// meets all of [conditions].
bool _pqSkipGroup(ParquetFile file, int group, List<_PqCondition> conditions) {
  for (final (name, op, value) in conditions) {
    if (_pqConditionFails(file, group, name, op, value)) return true;
  }
  return false;
}

bool _pqConditionFails(
  ParquetFile file,
  int group,
  String name,
  String op,
  Object? value,
) {
  // The leaf of a primitive column or struct field, outside any list.
  var nodes = file._schema.nodes;
  _PqNode? node;
  for (final part in name.split('.')) {
    final matches = nodes.where((n) => n.field.name == part).toList();
    if (matches.length != 1) return false;
    node = matches.single;
    if (node.levels.rep > 0) return false;
    nodes = node.children;
  }
  final leaf = node?.leaf;
  if (node == null || leaf == null) return false;
  final type = node.type;
  if (type is DictionaryType || type is ExtensionType) return false;
  final chunk = file.metadata.rowGroup(group).column(leaf.leaf);
  final stats = chunk.statistics;
  if (stats == null) return false;
  final rows = file.metadata.rowGroup(group).numRows;
  if (stats.nullCount == rows && rows == chunk.numValues) {
    // Only nulls: comparisons are null and match nothing.
    return switch (op) {
      'in' => value is Iterable<Object?> && !value.contains(null),
      'not in' => value is Iterable<Object?> && value.contains(null),
      _ => true,
    };
  }
  if (!stats.hasMinMax) return false;
  final bounds = _pqBoundsArray(leaf, type, [stats.minRaw!, stats.maxRaw!]);
  if (bounds == null) return false;
  final floating = type is FloatingType;
  bool test(String function, int bound, Object? item) {
    if (item == null || item is double && item.isNaN) return false;
    try {
      final result = callFunction(function, [bounds.slice(bound, 1), item]);
      return (result as Array).toDartList().single == true;
    } on Object {
      return false;
    }
  }

  bool outside(Object? item) =>
      test('greater', 0, item) || test('less', 1, item);
  final exact = stats.isMinExact && stats.isMaxExact;
  return switch (op) {
    '=' || '==' => outside(value),
    '<' => test('greater_equal', 0, value),
    '<=' => test('greater', 0, value),
    '>' => test('less_equal', 1, value),
    '>=' => test('less', 1, value),
    'in' =>
      value is Iterable<Object?> &&
          value.every((item) => item != null && outside(item)),
    '!=' =>
      exact &&
          !floating &&
          (stats.nullCount ?? 0) + stats.numValues == chunk.numValues &&
          test('equal', 0, value) &&
          test('equal', 1, value),
    _ => false,
  };
}
