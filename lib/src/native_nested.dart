part of 'core.dart';

// `array(...)` of host lists, maps and structs: the child values are gathered
// into flat host lists and built with one `array` call per child, without a
// raw value per element. Rows of another shape return null so that the
// generic path runs (and raises its own error).

Uint8List? _hostValidity(int length, Object? Function(int) at) {
  final validity = Uint8List((length + 7) ~/ 8);
  var nulls = false;
  for (var i = 0; i < length; i++) {
    if (at(i) == null) {
      nulls = true;
    } else {
      validity[i >> 3] |= 1 << (i & 7);
    }
  }
  return nulls ? validity : null;
}

/// The array of [length] host rows `at(i)` of nested [type], or null.
Array? _encodeNestedNative(
  DataType type,
  int length,
  Object? Function(int) at,
  bool safe,
) {
  switch (type) {
    case ListType(view: false) || FixedSizeListType():
      final size = type is FixedSizeListType ? type.size : -1;
      final values = <Object?>[];
      final offsets = size < 0 ? (Int64List(length + 1)) : null;
      for (var i = 0; i < length; i++) {
        final row = at(i);
        if (row == null) {
          if (size > 0) values.addAll(List<Object?>.filled(size, null));
        } else if (row is List && (size < 0 || row.length == size)) {
          values.addAll(row);
        } else {
          return null;
        }
        offsets?[i + 1] = values.length;
      }
      final field = type is ListType
          ? type.valueField
          : (type as FixedSizeListType).valueField;
      return _owned(
        type,
        length,
        [
          _hostValidity(length, at),
          if (offsets != null) _offsetsBytes(offsets, _offsetSize(type)),
        ],
        [array(values, type: field.type, safe: safe)],
      );
    case MapType():
      final keys = <Object?>[];
      final items = <Object?>[];
      final offsets = Int64List(length + 1);
      for (var i = 0; i < length; i++) {
        final row = at(i);
        if (row is Map) {
          for (final MapEntry(:key, :value) in row.entries) {
            keys.add(key);
            items.add(value);
          }
        } else if (row is List && row is! Uint8List) {
          for (final entry in row) {
            switch (entry) {
              case (Object? key, Object? item):
                keys.add(key);
                items.add(item);
              case MapEntry(:final key, :final value):
                keys.add(key);
                items.add(value);
              case List(length: 2):
                keys.add(entry[0]);
                items.add(entry[1]);
              default:
                return null;
            }
          }
        } else if (row != null) {
          return null;
        }
        offsets[i + 1] = keys.length;
      }
      if (keys.contains(null)) return null;
      final entries = _owned(
        type.entriesField.type,
        keys.length,
        [null],
        [
          array(keys, type: type.keyField.type, safe: safe),
          array(items, type: type.valueField.type, safe: safe),
        ],
      );
      return _owned(
        type,
        length,
        [_hostValidity(length, at), _offsetsBytes(offsets, 4)],
        [entries],
      );
    case StructType(:final fields):
      for (var i = 0; i < length; i++) {
        final row = at(i);
        if (row != null && row is! Map) return null;
      }
      return _owned(
        type,
        length,
        [_hostValidity(length, at)],
        [
          for (final field in fields)
            array(
              [for (var i = 0; i < length; i++) (at(i) as Map?)?[field.name]],
              type: field.type,
              safe: safe,
            ),
        ],
      );
    default:
      return null;
  }
}
