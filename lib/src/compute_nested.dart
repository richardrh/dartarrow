part of 'core.dart';

// Compute functions over nested types: list_flatten, list_parent_indices,
// list_value_length, list_element, list_slice, make_struct, struct_field
// and map_lookup.

/// PyArrow's `ListFlattenOptions`: with [recursive] nested lists flatten
/// down to their innermost values.
final class ListFlattenOptions extends FunctionOptions {
  const ListFlattenOptions({this.recursive = false});
  final bool recursive;
}

/// PyArrow's `ListSliceOptions`: elements [start] to [stop] (exclusive,
/// null for the end) by [step]; [returnFixedSizeList] null keeps the list
/// kind.
final class ListSliceOptions extends FunctionOptions {
  const ListSliceOptions(
    this.start, {
    this.stop,
    this.step = 1,
    this.returnFixedSizeList,
  });
  final int start;
  final int? stop;
  final int step;
  final bool? returnFixedSizeList;
}

/// PyArrow's `MakeStructOptions`.
final class MakeStructOptions extends FunctionOptions {
  const MakeStructOptions({
    this.fieldNames = const [],
    this.fieldNullability,
    this.fieldMetadata,
  });
  final List<String> fieldNames;
  final List<bool>? fieldNullability;
  final List<Map<String, String>?>? fieldMetadata;
}

/// PyArrow's `StructFieldOptions`: a path of field indices or names.
final class StructFieldOptions extends FunctionOptions {
  const StructFieldOptions(this.indices);
  final List<Object> indices;
}

/// PyArrow's `MapLookupOptions`: [occurrence] is `'first'`, `'last'` or
/// `'all'`.
final class MapLookupOptions extends FunctionOptions {
  MapLookupOptions(this.queryKey, this.occurrence) {
    if (!const ['first', 'last', 'all'].contains(occurrence)) {
      throw ArgumentError('"$occurrence" is not a valid occurrence');
    }
  }
  final Object? queryKey;
  final String occurrence;
}

bool _isListType(DataType t) =>
    t is ListType || t is FixedSizeListType || t is MapType;

/// Applies [f] to [input] whole, as one chunk if it is chunked: the
/// result layout of Arrow's scalar kernels.
Object _wholeChunk(Object input, Array Function(Array) f) => switch (input) {
  final ChunkedArray c => () {
    final result = f(_combine(c));
    return ChunkedArray._(
      List.unmodifiable([if (c.length > 0) result]),
      result.type,
    );
  }(),
  final Scalar s => f(_wholeArray(s))[0],
  _ => f(input as Array),
};

/// Applies [f] per chunk of [input] (or to it whole), keeping chunks.
Object _perChunk(Object input, Array Function(Array) f, DataType? type) =>
    switch (input) {
      final ChunkedArray c => () {
        final chunks = [for (final chunk in c.chunks) f(chunk)];
        return ChunkedArray._(
          List.unmodifiable(chunks),
          type ?? (chunks.isEmpty ? c.type : chunks.first.type),
        );
      }(),
      final Scalar s => f(_wholeArray(s))[0],
      _ => f(input as Array),
    };

Object _listFlatten(List<Object?> args, FunctionOptions? options) {
  _checkArity('list_flatten', args, 1);
  final recursive = options is ListFlattenOptions && options.recursive;
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!_isListType(type) || type is MapType) {
    throw _noKernel('list_flatten', [type]);
  }
  Array flatten(Array a) {
    var out = _flattenList(a);
    while (recursive && _isListType(out.type) && out.type is! MapType) {
      out = _flattenList(out);
    }
    return out;
  }

  if (input is Scalar) return flatten(_wholeArray(input));
  return _perChunk(input, flatten, null);
}

Object _listParentIndices(List<Object?> args, FunctionOptions? _) {
  _checkArity('list_parent_indices', args, 1);
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!_isListType(type)) {
    throw ArrowTypeError(
      'Function list_parent_indices expects a list type, got $type',
    );
  }
  if (input is ChunkedArray) {
    var start = 0;
    final chunks = <Array>[];
    for (final chunk in input.chunks) {
      final parents = _int64s(_valueParentIndices(chunk));
      for (var i = 0; i < parents.length; i++) {
        parents[i] += start;
      }
      chunks.add(_fromInt64s(int64(), parents, null));
      start += chunk.length;
    }
    return ChunkedArray._(List.unmodifiable(chunks), int64());
  }
  return _valueParentIndices(_wholeArray(input));
}

Object _listValueLength(List<Object?> args, FunctionOptions? _) {
  _checkArity('list_value_length', args, 1);
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!_isListType(type) || type is MapType) {
    throw _noKernel('list_value_length', [type]);
  }
  return _wholeChunk(input, _valueLengths);
}

Array _listElementKernel(_Operand lists, _Operand index, int length) {
  final type = lists.type;
  if (!_isListType(type) || type is MapType || !_isInteger(index.type)) {
    throw _noKernel('list_element', [type, index.type]);
  }
  final array = lists.array;
  final indices = _int64s(index.array);
  final child = array.children[0];
  final rows = List<int?>.filled(length, null);
  for (var i = 0; i < length; i++) {
    final row = i * lists.stride;
    final j = i * index.stride;
    if (!index.array._isValid(j)) {
      throw ArrowInvalid('Index must not be null');
    }
    if (!array._isValid(row)) continue;
    final (start, size) = _childRange(array, row);
    final k = indices[j];
    if (k < 0 || k >= size) {
      throw ArrowInvalid('Index $k is out of bounds: should be in [0, $size)');
    }
    rows[i] = start + k;
  }
  return _takeArray(child, rows);
}

Object _listSlice(List<Object?> args, FunctionOptions? options) {
  _checkArity('list_slice', args, 1);
  if (options is! ListSliceOptions) {
    throw ArrowInvalid(
      'Attempted to initialize KernelState from null FunctionOptions',
    );
  }
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (!_isListType(type) || type is MapType) {
    throw _noKernel('list_slice', [type]);
  }
  final start = options.start;
  final stop = options.stop;
  final step = options.step;
  if (step < 1) {
    throw ArrowInvalid('`step` must be >= 1, got: $step');
  }
  if (start < 0) {
    throw ArrowInvalid('`start` must be >= 0, got: $start');
  }
  if (stop != null && stop < start) {
    throw ArrowInvalid(
      '`stop`($stop) must be greater than or equal to `start`($start)',
    );
  }
  final valueField = switch (type) {
    ListType(:final valueField) ||
    FixedSizeListType(:final valueField) => valueField,
    _ => throw StateError('unreachable'),
  };
  final fixed = options.returnFixedSizeList ?? type is FixedSizeListType;
  final int? width;
  if (fixed) {
    final end = stop ?? (type is FixedSizeListType ? type.size : null);
    if (end == null) {
      throw ArrowInvalid(
        'Unable to produce FixedSizeListArray from non-FixedSizeListArray '
        'without `stop` being set.',
      );
    }
    width = ((end - start) / step).ceil();
  } else {
    width = null;
  }
  final DataType outType = width != null
      ? FixedSizeListType(valueField, width)
      : type is ListType
      ? ListType(
          valueField,
          offsetWidth: type.offsetWidth == OffsetWidth.large
              ? OffsetWidth.large
              : OffsetWidth.normal,
          view: type.view,
        )
      : ListType(valueField);
  Array slice(Array array) {
    final child = array.children[0];
    final positions = <int?>[];
    final lists = <List<int?>?>[];
    for (var i = 0; i < array.length; i++) {
      if (!array._isValid(i)) {
        lists.add(null);
        if (width != null) positions.addAll(List.filled(width, null));
        continue;
      }
      final (begin, size) = _childRange(array, i);
      final items = <int?>[];
      final end = stop == null ? size : math.min(stop, size);
      for (var k = start; k < end; k += step) {
        items.add(begin + k);
      }
      if (width != null) {
        while (items.length < width) {
          items.add(null);
        }
      }
      lists.add(items);
    }
    if (width == null) {
      for (final items in lists) {
        if (items != null) positions.addAll(items);
      }
    } else {
      positions.clear();
      for (final items in lists) {
        positions.addAll(items ?? List.filled(width, null));
      }
    }
    final values = _takeArray(child, positions);
    final validity = [for (final l in lists) l != null];
    if (width != null) {
      return Array.fromFixedSizeList(
        values,
        type: outType,
        mask: _arrayOf([for (final v in validity) !v], boolType()),
      );
    }
    final offsets = <int?>[0];
    var total = 0;
    for (final items in lists) {
      total += items?.length ?? 0;
      offsets.add(total);
    }
    return _listArrayOf(outType as ListType, offsets, values, validity);
  }

  return _wholeChunk(input, slice);
}

/// A list array of [type] from [offsets], [values] and [validity].
Array _listArrayOf(
  ListType type,
  List<int?> offsets,
  Array values,
  List<bool> validity,
) {
  final large = type.offsetWidth == OffsetWidth.large;
  final offsetArray = _arrayOf(offsets, large ? int64() : int32());
  final mask = _arrayOf([for (final v in validity) !v], boolType());
  if (type.view) {
    final sizes = [
      for (var i = 0; i < validity.length; i++) offsets[i + 1]! - offsets[i]!,
    ];
    final o = _arrayOf(
      offsets.sublist(0, validity.length),
      large ? int64() : int32(),
    );
    final s = _arrayOf(sizes, large ? int64() : int32());
    return large
        ? Array.fromLargeListViewOffsets(o, s, values, type: type, mask: mask)
        : Array.fromListViewOffsets(o, s, values, type: type, mask: mask);
  }
  return large
      ? Array.fromLargeListOffsets(offsetArray, values, type: type, mask: mask)
      : Array.fromListOffsets(offsetArray, values, type: type, mask: mask);
}

Object _structField(List<Object?> args, FunctionOptions? options) {
  _checkArity('struct_field', args, 1);
  if (options is! StructFieldOptions) {
    throw ArrowInvalid(
      'Attempted to initialize KernelState from null FunctionOptions',
    );
  }
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (type is! StructType && type is! UnionType) {
    throw _noKernel('struct_field', [type]);
  }
  Array field(Array array) {
    var current = array;
    for (final step in options.indices) {
      final t = current.type;
      if (t is StructType) {
        final i = switch (step) {
          final int i when i >= 0 && i < t.fields.length => i,
          final String name => () {
            final matches = [
              for (var k = 0; k < t.fields.length; k++)
                if (t.fields[k].name == name) k,
            ];
            if (matches.length != 1) {
              throw ArrowInvalid('No match for FieldRef.Name($name) in $t');
            }
            return matches.single;
          }(),
          _ => throw ArrowInvalid(
            'out-of-bounds field reference to field $step in type $t',
          ),
        };
        current = _flattenStruct(current)[i];
      } else if (t is UnionType) {
        final i = switch (step) {
          final int i when i >= 0 && i < t.fields.length => i,
          _ => throw ArrowInvalid(
            'out-of-bounds field reference to field $step in type $t',
          ),
        };
        current = _unionField(current, t, i);
      } else {
        throw ArrowTypeError(
          'struct_field: cannot reference child field of type $t',
        );
      }
    }
    return current;
  }

  return _perChunk(input, field, null);
}

/// Child [i] of a union array, null where another child is selected.
Array _unionField(Array array, UnionType type, int i) =>
    _takeArray(array.children[i], [
      for (var k = 0; k < array.length; k++)
        switch (_unionSlot(array, type, array.offset + k)) {
          (final child, final position) when child == i => position,
          _ => null,
        },
    ]);

Object _makeStruct(List<Object?> args, FunctionOptions? options) {
  final o = options is MakeStructOptions ? options : const MakeStructOptions();
  final names = o.fieldNames.isEmpty && o.fieldNullability == null
      ? [for (var i = 0; i < args.length; i++) '$i']
      : o.fieldNames;
  if (names.length != args.length) {
    throw ArrowInvalid(
      'make_struct() was passed ${args.length} arguments '
      'but ${names.length} field names',
    );
  }
  final nullability = o.fieldNullability ?? List.filled(args.length, true);
  final metadata = o.fieldMetadata ?? List.filled(args.length, null);
  if (args.isEmpty) return _nullArray(StructType([]), 0);
  return _variadic('make_struct', args, (operands, length) {
    final fields = [
      for (var i = 0; i < operands.length; i++)
        Field(
          names[i],
          operands[i].type,
          nullable: nullability[i],
          metadata: metadata[i],
        ),
    ];
    return Array.fromStructArrays([
      for (final o in operands) _expand(o, length),
    ], fields: fields);
  }, splitChunks: true);
}

Object _mapLookup(List<Object?> args, FunctionOptions? options) {
  _checkArity('map_lookup', args, 1);
  if (options is! MapLookupOptions) {
    throw ArrowInvalid(
      'Attempted to initialize KernelState from null FunctionOptions',
    );
  }
  final input = _datum(args[0]);
  final type = _datumType(input);
  if (type is! MapType) throw _noKernel('map_lookup', [type]);
  final keyType = type.keyField.type;
  final query = options.queryKey is Scalar
      ? options.queryKey! as Scalar
      : scalar(options.queryKey);
  if (!query.isValid) {
    throw ArrowInvalid('map_lookup: query_key can\'t be null');
  }
  if (query.type != keyType) {
    throw ArrowTypeError(
      'map_lookup: query_key type and Map key_type don\'t match. Expected '
      'type: $keyType, but got type: ${query.type}',
    );
  }
  final itemField = type.itemField;
  final all = options.occurrence == 'all';
  final outType = all
      ? ListType(Field('item', itemField.type, nullable: itemField.nullable))
      : itemField.type;
  final raw = query._rawValue!;
  Array lookup(Array array) {
    final keys = array.keys;
    final items = array.items;
    final rows = <int?>[];
    final lists = <List<int>?>[];
    for (var i = 0; i < array.length; i++) {
      if (!array._isValid(i)) {
        all ? lists.add(null) : rows.add(null);
        continue;
      }
      final (start, size) = _listRange(array, array.offset + i);
      final base = _listRange(array, array.offset).$1;
      final matches = [
        for (var k = start; k < start + size; k++)
          if (keys._isValid(k - base) &&
              _rawEquals(keyType, keys._rawValue(k - base)!, raw))
            k - base,
      ];
      if (all) {
        lists.add(matches.isEmpty ? null : matches);
      } else {
        rows.add(
          matches.isEmpty
              ? null
              : (options.occurrence == 'first' ? matches.first : matches.last),
        );
      }
    }
    if (!all) return _takeArray(items, rows);
    final positions = [for (final l in lists) ...?l];
    final offsets = <int?>[0];
    var total = 0;
    for (final l in lists) {
      total += l?.length ?? 0;
      offsets.add(total);
    }
    return _listArrayOf(
      outType as ListType,
      offsets,
      _takeArray(items, positions),
      [for (final l in lists) l != null],
    );
  }

  return _perChunk(input, lookup, outType);
}

final Map<String, _ComputeFunction> _nestedFunctions = {
  'list_flatten': _listFlatten,
  'list_parent_indices': _listParentIndices,
  'list_value_length': _listValueLength,
  'list_element': (args, options) {
    _checkArity('list_element', args, 2);
    final index = _datum(args[1]);
    final lists = _datum(args[0]);
    if (lists is! Scalar && index is! Scalar && lists is! Scalar) {
      final a = lists is Array ? lists.length : (lists as ChunkedArray).length;
      final b = index is Array ? index.length : (index as ChunkedArray).length;
      if (a != b) {
        throw ArrowInvalid('Array arguments must all be the same length');
      }
    }
    if (index is! Scalar && _isInteger(_datumType(index))) {
      final indexArray = _wholeArray(index);
      if (indexArray.nullCount > 0) {
        throw ArrowInvalid('Index must not be null');
      }
    }
    if (index is! Scalar) {
      throw _noKernel('list_element', [
        _datumType(_datum(args[0])),
        _datumType(index),
      ]);
    }
    return _elementwise(
      'list_element',
      2,
      (args, n) => _listElementKernel(args[0], args[1], n),
    )(args, options);
  },
  'list_slice': _listSlice,
  'struct_field': _structField,
  'make_struct': _makeStruct,
  'map_lookup': _mapLookup,
};
