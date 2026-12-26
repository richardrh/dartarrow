part of 'core.dart';

// `Table.join` (hash join) and `Table.joinAsof`. The match step yields
// candidate pairs of left and right rows; the join type then shapes them
// into output rows, so a residual filter can drop pairs in between.

const _joinTypes = {
  'left semi',
  'right semi',
  'left anti',
  'right anti',
  'inner',
  'left outer',
  'right outer',
  'full outer',
};

List<String> _columnNames(Object names, String name) => switch (names) {
  final String one => [one],
  Iterable<Object?>() => [
    for (final n in names)
      n is String
          ? n
          : throw ArgumentError.value(names, name, 'Expected column names'),
  ],
  _ => throw ArgumentError.value(names, name, 'Expected column names'),
};

/// Whether PyArrow's hash join takes columns of type [t].
bool _joinable(DataType t) => switch (t) {
  DictionaryType(:final valueType) => _joinable(valueType),
  ExtensionType(:final storageType) => _joinable(storageType),
  NullType() => false,
  _ => !_isView(t) && _childFields(t).isEmpty,
};

Array _decoded(Array a) =>
    a.type is DictionaryType ? a.cast(_decodedType(a.type)) : a;

ChunkedArray _oneChunk(Array array) => ChunkedArray._(
  List.unmodifiable([if (array.length > 0) array]),
  array.type,
);

Table _hashJoin(
  Table left,
  Table right,
  Object keys,
  Object? rightKeys,
  String joinType,
  String? leftSuffix,
  String? rightSuffix,
  bool coalesce,
  Expression? filter,
) {
  if (!_joinTypes.contains(joinType)) {
    throw ArgumentError('Unsupported join type');
  }
  final leftKeys = _columnNames(keys, 'keys');
  final rightNames = rightKeys == null
      ? leftKeys
      : _columnNames(rightKeys, 'rightKeys');
  if (leftKeys.length != rightNames.length) {
    throw ArrowInvalid('key_cmp and keys must have the same size');
  }
  if (leftKeys.isEmpty) throw ArrowInvalid('key_cmp and keys cannot be empty');
  int resolve(Schema schema, String name, String what, String side) {
    final matches = schema.getAllFieldIndices(name);
    if (matches.length != 1) {
      throw ArrowInvalid(
        'No match or multiple matches for $what field reference '
        'FieldRef.Name($name) on $side side of the join',
      );
    }
    return matches.single;
  }

  final leftKeyAt = [
    for (final k in leftKeys) resolve(left.schema, k, 'key', 'left'),
  ];
  final rightKeyAt = [
    for (final k in rightNames) resolve(right.schema, k, 'key', 'right'),
  ];
  for (var k = 0; k < leftKeyAt.length; k++) {
    final lt = left.schema.fields[leftKeyAt[k]].type;
    final rt = right.schema.fields[rightKeyAt[k]].type;
    for (final t in [lt, rt]) {
      if (!_joinable(t)) {
        throw ArrowInvalid('Data type $t is not supported in join key field');
      }
    }
    if (_decodedType(lt) != _decodedType(rt)) {
      throw ArrowInvalid(
        'Incompatible data types for corresponding join field keys: '
        'FieldRef.Name(${leftKeys[k]}) of type $lt and '
        'FieldRef.Name(${rightNames[k]}) of type $rt',
      );
    }
  }

  // Output columns, as PyArrow's Python layer passes them to Acero.
  final all = (Table t) => List<int>.generate(t.numColumns, (i) => i);
  final leftOnly = joinType == 'left semi' || joinType == 'left anti';
  final rightOnly = joinType == 'right semi' || joinType == 'right anti';
  final fullCoalesce = coalesce && joinType == 'full outer';
  final leftOut = rightOnly
      ? <int>[]
      : coalesce && joinType == 'right outer'
      ? [
          for (final i in all(left))
            if (!leftKeys.contains(left.schema.fields[i].name)) i,
        ]
      : all(left);
  final rightOut = leftOnly
      ? <int>[]
      : coalesce && (joinType == 'inner' || joinType == 'left outer')
      ? [
          for (final i in all(right))
            if (!rightNames.contains(right.schema.fields[i].name)) i,
        ]
      : all(right);
  if (coalesce) {
    for (final i in leftOut) {
      resolve(left.schema, left.schema.fields[i].name, 'output', 'left');
    }
    for (final i in rightOut) {
      resolve(right.schema, right.schema.fields[i].name, 'output', 'right');
    }
  }

  final lk = [for (final i in leftKeyAt) _combine(left.columns[i])];
  final rk = [for (final i in rightKeyAt) _combine(right.columns[i])];
  var (pairLeft, pairRight) = _joinPairs(lk, rk, left.numRows);
  if (filter != null) {
    (pairLeft, pairRight) = _filterPairs(
      filter,
      left,
      right,
      pairLeft,
      pairRight,
    );
  }
  final (rowsLeft, rowsRight, leftPart) = _joinRows(
    joinType,
    pairLeft,
    pairRight,
    left.numRows,
    right.numRows,
  );

  final leftNames = {for (final i in leftOut) left.schema.fields[i].name};
  final rightNamesOut = {for (final i in rightOut) right.schema.fields[i].name};
  final fields = <Field>[];
  final columns = <ChunkedArray>[];
  void add(String name, Array array) {
    fields.add(Field(name, array.type));
    columns.add(_oneChunk(array));
  }

  for (final i in leftOut) {
    final name = left.schema.fields[i].name;
    final keyIndex = leftKeys.lastIndexOf(name);
    if (fullCoalesce && keyIndex >= 0) {
      add(
        name,
        _coalescedKey(
          _takeArray(lk[keyIndex], rowsLeft!.sublist(0, leftPart)),
          _takeArray(rk[keyIndex], rowsRight!.sublist(leftPart)),
        ),
      );
      continue;
    }
    add(
      rightNamesOut.contains(name) ? name + (leftSuffix ?? '') : name,
      _takeArray(_combine(left.columns[i]), rowsLeft!),
    );
  }
  for (final i in rightOut) {
    final name = right.schema.fields[i].name;
    if (fullCoalesce && rightNames.contains(name)) continue;
    add(
      leftNames.contains(name) ? name + (rightSuffix ?? '') : name,
      _takeArray(_combine(right.columns[i]), rowsRight!),
    );
  }
  final rows = (rowsLeft ?? rowsRight)!.length;
  return Table._(Schema(fields), columns, rows);
}

/// The pairs of matching rows for which [filter] over the columns of both
/// sides holds.
(Int32List, Int32List) _filterPairs(
  Expression filter,
  Table left,
  Table right,
  Int32List pairLeft,
  Int32List pairRight,
) {
  final fields = <Field>[];
  final columns = <ChunkedArray>[];
  for (final name in {for (final field in filter._fields) field.path.first}) {
    final inLeft = left.schema.names.contains(name);
    final inRight = right.schema.names.contains(name);
    if (inLeft == inRight) {
      throw ArrowInvalid(
        'FieldRef.${_FieldExpression._part(name)} was '
        '${inLeft ? 'found in both left and right schemas' : 'not found in either left or right schema'}',
      );
    }
    final side = inLeft ? left : right;
    fields.add(side.schema.field(name));
    columns.add(
      _oneChunk(
        _takeArray(_combine(side.column(name)), inLeft ? pairLeft : pairRight),
      ),
    );
  }
  final mask = _evaluateFilter(
    filter,
    Schema(fields),
    columns,
    pairLeft.length,
  );
  final kept = _selectedPositions(_combine(mask));
  Int32List pick(Int32List rows) =>
      Int32List.fromList([for (final i in kept) rows[i]]);
  return (pick(pairLeft), pick(pairRight));
}

/// PyArrow's `coalesce` of the left and right key: dictionaries of one type
/// stay, a dictionary meets a plain array as its values, and 32- and 64-bit
/// decimals widen to 128 bits.
Array _coalescedKey(Array leftPart, Array rightPart) {
  final l = leftPart.type;
  final r = rightPart.type;
  if (l is ExtensionType || r is ExtensionType) {
    throw ArrowNotImplementedError(
      "Function 'coalesce' has no kernel matching input types ($l, $r)",
    );
  }
  DataType type;
  if (l is DictionaryType && r is DictionaryType) {
    if (l != r) {
      throw ArrowTypeError(
        'All types must be compatible, expected: $l, but got: $r',
      );
    }
    type = l;
  } else {
    type = _decodedType(l);
    if (type is DecimalType && type.bitWidth < 128) {
      type = decimal128(type.precision, type.scale);
    }
  }
  Array cast(Array a) => a.type == type ? a : a.cast(type);
  return concatArrays([cast(leftPart), cast(rightPart)]);
}

/// The output rows of [joinType] from the matching pairs: left and right
/// row indices (null for a missing side; a null list when the side has no
/// columns) and, for full outer, how many rows come from the left.
(List<int?>?, List<int?>?, int) _joinRows(
  String joinType,
  Int32List pairLeft,
  Int32List pairRight,
  int leftRows,
  int rightRows,
) {
  final pairs = pairLeft.length;
  Uint8List matched(Int32List rows, int n) {
    final flags = Uint8List(n);
    for (final r in rows) {
      flags[r] = 1;
    }
    return flags;
  }

  List<int?> select(Uint8List flags, int keep) => [
    for (var i = 0; i < flags.length; i++)
      if (flags[i] == keep) i,
  ];
  switch (joinType) {
    case 'left semi' || 'left anti':
      return (
        select(matched(pairLeft, leftRows), joinType == 'left semi' ? 1 : 0),
        null,
        0,
      );
    case 'right semi' || 'right anti':
      return (
        null,
        select(matched(pairRight, rightRows), joinType == 'right semi' ? 1 : 0),
        0,
      );
    case 'inner':
      return (pairLeft, pairRight, pairs);
  }
  final outerLeft = joinType != 'right outer';
  final outerRight = joinType != 'left outer';
  var leftPart = pairs;
  if (outerLeft) {
    final flags = matched(pairLeft, leftRows);
    for (final f in flags) {
      if (f == 0) leftPart++;
    }
  }
  final rightFlags = outerRight ? matched(pairRight, rightRows) : null;
  var count = leftPart;
  if (rightFlags != null) {
    for (final f in rightFlags) {
      if (f == 0) count++;
    }
  }
  final rowsLeft = List<int?>.filled(count, null);
  final rowsRight = List<int?>.filled(count, null);
  var o = 0;
  if (outerLeft) {
    var p = 0;
    for (var i = 0; i < leftRows; i++) {
      if (p < pairs && pairLeft[p] == i) {
        for (; p < pairs && pairLeft[p] == i; p++) {
          rowsLeft[o] = i;
          rowsRight[o++] = pairRight[p];
        }
      } else {
        rowsLeft[o++] = i;
      }
    }
  } else {
    for (; o < pairs; o++) {
      rowsLeft[o] = pairLeft[o];
      rowsRight[o] = pairRight[o];
    }
  }
  if (rightFlags != null) {
    for (var i = 0; i < rightRows; i++) {
      if (rightFlags[i] == 0) rowsRight[o++] = i;
    }
  }
  return (rowsLeft, rowsRight, leftPart);
}

/// Every pair of rows with equal keys, in left row order and then right row
/// order. Null keys never match; NaNs match NaNs; -0.0 and 0.0 differ.
(Int32List, Int32List) _joinPairs(
  List<Array> lefts,
  List<Array> rights,
  int leftRows,
) {
  final rightRows = rights.first.length;
  var leftIds = Int32List(0);
  var rightIds = Int32List(0);
  var count = 0;
  for (var k = 0; k < lefts.length; k++) {
    final (l, r, n) = _keyIds(_decoded(lefts[k]), _decoded(rights[k]));
    if (k == 0) {
      (leftIds, rightIds, count) = (l, r, n);
      continue;
    }
    final combined = _IntIds(rightRows);
    for (var i = 0; i < rightRows; i++) {
      rightIds[i] = rightIds[i] < 0 || r[i] < 0
          ? -1
          : combined.add(rightIds[i] * n + r[i]);
    }
    for (var i = 0; i < leftRows; i++) {
      leftIds[i] = leftIds[i] < 0 || l[i] < 0
          ? -1
          : combined.find(leftIds[i] * n + l[i]);
    }
    count = combined.length;
  }
  // The right rows of each key, in row order.
  final starts = Int32List(count + 1);
  for (final id in rightIds) {
    if (id >= 0) starts[id + 1]++;
  }
  for (var g = 0; g < count; g++) {
    starts[g + 1] += starts[g];
  }
  final cursor = Int32List.fromList(starts);
  final byKey = Int32List(starts[count]);
  for (var i = 0; i < rightRows; i++) {
    final id = rightIds[i];
    if (id >= 0) byKey[cursor[id]++] = i;
  }
  var total = 0;
  for (final id in leftIds) {
    if (id >= 0) total += starts[id + 1] - starts[id];
  }
  final pairLeft = Int32List(total);
  final pairRight = Int32List(total);
  var p = 0;
  for (var i = 0; i < leftRows; i++) {
    final id = leftIds[i];
    if (id < 0) continue;
    for (var j = starts[id]; j < starts[id + 1]; j++) {
      pairLeft[p] = i;
      pairRight[p++] = byKey[j];
    }
  }
  return (pairLeft, pairRight);
}

/// Ids of the values of [right], numbered by first occurrence, and of
/// [left] (-1 for values [right] lacks); nulls are -1 on both sides.
(Int32List, Int32List, int) _keyIds(Array left, Array right) {
  final leftIds = Int32List(left.length);
  final rightIds = Int32List(right.length);
  final type = left._storage;
  final width = type is IntegerType || type is FloatingType
      ? _byteWidth(type)
      : type is DateType ||
            type is TimeType ||
            type is TimestampType ||
            type is DurationType
      ? _byteWidth(type)
      : 0;
  if (width > 0 && width <= 8 && right._storage == type) {
    final ids = _IntIds(right.length);
    final nan = switch (width) {
      2 => 0x7e00,
      4 => 0x7fc00000,
      _ => 0x7ff8000000000000,
    };
    void each(Array a, Int32List out, int Function(int) id) {
      final bits = a._physicalBuffers[0];
      final data = a._data;
      for (var i = 0; i < a.length; i++) {
        final slot = a.offset + i;
        if (bits != null && !_bitAt(bits, slot)) {
          out[i] = -1;
          continue;
        }
        var value = _intAt(data, slot, width, true);
        if (type is FloatingType && _doubleAt(data, slot, width).isNaN) {
          value = nan;
        }
        out[i] = id(value);
      }
    }

    each(right, rightIds, ids.add);
    each(left, leftIds, ids.find);
    return (leftIds, rightIds, ids.length);
  }
  final ids = <Object, int>{};
  final rightKey = _hashKeys(right);
  for (var i = 0; i < right.length; i++) {
    final key = rightKey(i);
    rightIds[i] = identical(key, _nullKey) ? -1 : ids[key] ??= ids.length;
  }
  final leftKey = _hashKeys(left);
  for (var i = 0; i < left.length; i++) {
    final key = leftKey(i);
    leftIds[i] = identical(key, _nullKey) ? -1 : ids[key] ?? -1;
  }
  return (leftIds, rightIds, ids.length);
}

/// Dense ids of 64-bit integers, in an open-addressing hash table.
final class _IntIds {
  _IntIds(int expected) {
    var capacity = 16;
    while (capacity < expected * 2) {
      capacity <<= 1;
    }
    _allocate(capacity);
  }

  late Int64List _keys;
  late Int32List _ids;
  late int _shift;
  int length = 0;

  void _allocate(int capacity) {
    _keys = Int64List(capacity);
    _ids = Int32List(capacity)..fillRange(0, capacity, -1);
    _shift = 64 - capacity.bitLength + 1;
  }

  int _slot(int key) {
    final mask = _ids.length - 1;
    var s = (key * -7046029254386353131) >>> _shift;
    while (_ids[s] >= 0 && _keys[s] != key) {
      s = (s + 1) & mask;
    }
    return s;
  }

  /// The id of [key], numbering it if new.
  int add(int key) {
    var s = _slot(key);
    if (_ids[s] >= 0) return _ids[s];
    if ((length + 1) * 2 > _ids.length) {
      final keys = _keys;
      final ids = _ids;
      _allocate(ids.length * 2);
      for (var i = 0; i < ids.length; i++) {
        if (ids[i] >= 0) {
          final t = _slot(keys[i]);
          _keys[t] = keys[i];
          _ids[t] = ids[i];
        }
      }
      s = _slot(key);
    }
    _keys[s] = key;
    return _ids[s] = length++;
  }

  /// The id of [key], or -1.
  int find(int key) => _ids[_slot(key)];
}

// ---------------------------------------------------------- join_asof --

bool _asofOnType(DataType t) =>
    _isInteger(t) || t is DateType || t is TimeType || t is TimestampType;

bool _asofByType(DataType t) =>
    _asofOnType(t) || (t is Utf8Type || t is BinaryType) && !_isView(t);

bool _asofDataType(DataType t) =>
    _asofByType(t) || t is BooleanType || t is FloatingType && t.bitWidth >= 32;

Table _asofJoin(
  Table left,
  Table right,
  String on,
  Object by,
  int tolerance,
  String? rightOn,
  Object? rightBy,
) {
  final leftBy = _columnNames(by, 'by');
  final rBy = rightBy == null ? leftBy : _columnNames(rightBy, 'rightBy');
  final rOn = rightOn ?? on;
  final rightData = [
    for (var i = 0; i < right.numColumns; i++)
      if (right.schema.fields[i].name != rOn &&
          !rBy.contains(right.schema.fields[i].name))
        i,
  ];
  final rightDataNames = {
    for (final i in rightData) right.schema.fields[i].name,
  };
  final collisions = [
    for (final n in left.schema.names.toSet())
      if (rightDataNames.contains(n)) "'$n'",
  ];
  if (collisions.isNotEmpty) {
    throw ArgumentError(
      'Columns {${collisions.join(', ')}} present in both tables. '
      'AsofJoin does not support column collisions.',
    );
  }
  if (leftBy.length != rBy.length) {
    throw ArrowInvalid('inconsistent size of by-key');
  }
  int resolve(Schema schema, String name) {
    final matches = schema.getAllFieldIndices(name);
    if (matches.length != 1) {
      throw ArrowInvalid(
        'Bad join key on table : '
        '${matches.isEmpty ? 'No match' : 'Multiple matches'} for '
        'FieldRef.Name($name) in $schema',
      );
    }
    return matches.single;
  }

  final lOnAt = resolve(left.schema, on);
  final lByAt = [for (final n in leftBy) resolve(left.schema, n)];
  final rOnAt = resolve(right.schema, rOn);
  final rByAt = [for (final n in rBy) resolve(right.schema, n)];
  for (final (table, onAt, byAt, input) in [
    (left, lOnAt, lByAt, 0),
    (right, rOnAt, rByAt, 1),
  ]) {
    final fields = table.schema.fields;
    if (input == 1) {
      final lt = left.schema.fields[lOnAt].type;
      if (fields[onAt].type != lt) {
        throw ArrowInvalid(
          'Expected on-key type $lt but got ${fields[onAt].type} for field '
          '${fields[onAt].name} in input 1',
        );
      }
      for (var k = 0; k < byAt.length; k++) {
        final bt = left.schema.fields[lByAt[k]].type;
        if (fields[byAt[k]].type != bt) {
          throw ArrowInvalid(
            'Expected by-key type $bt but got ${fields[byAt[k]].type} for '
            'field ${fields[byAt[k]].name} in input 1',
          );
        }
      }
    }
    for (var i = 0; i < fields.length; i++) {
      final f = fields[i];
      final (ok, what) = i == onAt
          ? (_asofOnType(f.type), 'on-key')
          : byAt.contains(i)
          ? (_asofByType(f.type), 'by-key')
          : (_asofDataType(f.type), 'data field');
      if (!ok) {
        throw ArrowInvalid('Unsupported type for $what ${f.name} : ${f.type}');
      }
    }
  }

  final leftOn = _asofTimes(_combine(left.columns[lOnAt]));
  final rightOn2 = _asofTimes(_combine(right.columns[rOnAt]));
  final rightRows = right.numRows;
  // By-key group of every right row and the group of every left row.
  var leftGroups = Int32List(left.numRows);
  var rightGroups = Int32List(rightRows);
  var count = 1;
  for (var k = 0; k < lByAt.length; k++) {
    final ids = <Object, int>{};
    final rKey = _hashKeys(_combine(right.columns[rByAt[k]]));
    final lKey = _hashKeys(_combine(left.columns[lByAt[k]]));
    final pairs = _IntIds(rightRows);
    for (var i = 0; i < rightRows; i++) {
      final id = ids[rKey(i)] ??= ids.length;
      rightGroups[i] = pairs.add(rightGroups[i] * (rightRows + 1) + id);
    }
    for (var i = 0; i < left.numRows; i++) {
      final id = ids[lKey(i)];
      leftGroups[i] = id == null || leftGroups[i] < 0
          ? -1
          : pairs.find(leftGroups[i] * (rightRows + 1) + id);
    }
    count = pairs.length;
  }
  final starts = Int32List(count + 1);
  for (final g in rightGroups) {
    starts[g + 1]++;
  }
  for (var g = 0; g < count; g++) {
    starts[g + 1] += starts[g];
  }
  final cursor = Int32List.fromList(starts);
  final byGroup = Int32List(rightRows);
  for (var i = 0; i < rightRows; i++) {
    byGroup[cursor[rightGroups[i]]++] = i;
  }
  final future = tolerance > 0;
  final reach = tolerance.abs(); // As unsigned: minInt is 2^63.
  final rows = List<int?>.filled(left.numRows, null);
  for (var i = 0; i < left.numRows; i++) {
    final g = leftGroups[i];
    if (g < 0) continue;
    final t = leftOn[i];
    // First position in the group whose time is > t (past) or >= t (future).
    var lo = starts[g];
    var hi = starts[g + 1];
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final m = rightOn2[byGroup[mid]];
      if (future ? m < t : m <= t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (future) {
      if (lo == starts[g + 1]) continue;
      final r = byGroup[lo];
      if (_unsignedAtMost(rightOn2[r] - t, reach)) rows[i] = r;
    } else {
      if (lo == starts[g]) continue;
      final r = byGroup[lo - 1];
      if (_unsignedAtMost(t - rightOn2[r], reach)) rows[i] = r;
    }
  }
  final fields = [...left.schema.fields];
  final columns = [for (final c in left.columns) _oneChunk(_combine(c))];
  for (final i in rightData) {
    final array = _takeArray(_combine(right.columns[i]), rows);
    fields.add(Field(right.schema.fields[i].name, array.type));
    columns.add(_oneChunk(array));
  }
  return Table._(Schema(fields), columns, left.numRows);
}

const _signBit = -9223372036854775808;

bool _unsignedAtMost(int a, int b) => (a ^ _signBit) <= (b ^ _signBit);

/// The on-key of every row as Arrow orders it: the stored integer (also
/// beneath nulls) as an unsigned 64-bit number, made comparable as a signed
/// one. Throws unless the times never decrease.
Int64List _asofTimes(Array array) {
  final type = array._storage;
  final width = _byteWidth(type);
  final signed = type is! IntegerType || type.signed;
  final data = array._data;
  final times = Int64List(array.length);
  for (var i = 0; i < times.length; i++) {
    times[i] = _intAt(data, array.offset + i, width, signed) ^ _signBit;
    if (i > 0 && times[i] < times[i - 1]) {
      throw ArrowInvalid('AsofJoin does not allow out-of-order on-key values');
    }
  }
  return times;
}
