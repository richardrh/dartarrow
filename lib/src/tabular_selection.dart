part of 'core.dart';

// Row selection on tables and record batches: PyArrow's `take`, `filter`,
// `sort_by` and `drop_null` methods, built on the array kernels in
// selection.dart.

extension on Table {
  /// Row boundaries where any of [columns] (or [extra]) starts a chunk,
  /// from 0 to [numRows]; every segment lies inside one chunk of each.
  List<int> _boundaries([ChunkedArray? extra]) {
    final ends = <int>{0, numRows};
    for (final column in [...columns, ?extra]) {
      var end = 0;
      for (final chunk in column.chunks) {
        end += chunk.length;
        ends.add(end);
      }
    }
    return ends.toList()..sort();
  }

  /// One table built from [pick] applied to each segment between [bounds]:
  /// [pick] returns the segment-relative rows to keep, or null to keep the
  /// whole segment. Segments left empty are dropped.
  Table _selectSegments(
    List<int> bounds,
    List<int?>? Function(int start, int length, List<Array> segment) pick,
  ) {
    final cursors = [for (final _ in columns) _SegmentCursor()];
    final out = [for (final _ in columns) <Array>[]];
    var rows = 0;
    for (var s = 0; s + 1 < bounds.length; s++) {
      final start = bounds[s];
      final length = bounds[s + 1] - start;
      if (length == 0) continue;
      final segment = [
        for (var c = 0; c < columns.length; c++)
          cursors[c].next(columns[c], start, length),
      ];
      final positions = pick(start, length, segment);
      if (positions != null && positions.isEmpty) continue;
      rows += positions?.length ?? length;
      for (var c = 0; c < columns.length; c++) {
        out[c].add(
          positions == null ? segment[c] : _takeArray(segment[c], positions),
        );
      }
    }
    return Table._(this.schema, [
      for (var c = 0; c < columns.length; c++)
        ChunkedArray._(List.unmodifiable(out[c]), columns[c].type),
    ], rows);
  }
}

/// Walks one column's chunks segment by segment, in row order.
final class _SegmentCursor {
  int _chunk = 0;
  int _chunkStart = 0;

  Array next(ChunkedArray column, int start, int length) {
    while (_chunkStart + column.chunks[_chunk].length <= start) {
      _chunkStart += column.chunks[_chunk].length;
      _chunk++;
    }
    final chunk = column.chunks[_chunk];
    final offset = start - _chunkStart;
    return offset == 0 && length == chunk.length
        ? chunk
        : chunk.slice(offset, length);
  }
}

List<bool?> _tabularMask(Object mask, int length) {
  final bits = mask is ChunkedArray
      ? [for (final chunk in mask.chunks) ..._maskList(chunk, boolType())]
      : _maskList(mask, boolType());
  if (bits.length != length) {
    throw ArrowInvalid('Filter inputs must all be the same length');
  }
  return bits;
}

List<int?> _tabularIndices(Object indices, int numRows) {
  final list = indices is ChunkedArray
      ? [for (final chunk in indices.chunks) ..._indexList(chunk, int64())]
      : _indexList(indices, int64());
  for (final i in list) {
    if (i != null && (i < 0 || i >= numRows)) {
      throw RangeError('Index $i out of bounds');
    }
  }
  return list;
}

/// Positions of [length] rows where no column of [segment] is null, or
/// null when every row qualifies.
List<int>? _validRows(List<Array> segment, int length) {
  if (segment.every((column) => column.nullCount == 0)) return null;
  return [
    for (var i = 0; i < length; i++)
      if (!segment.any((column) => _isBitmapNull(column, i))) i,
  ];
}

/// Sorted row positions for PyArrow `sort_by` [sorting]: a column name, or
/// a list of `(name, order)` / `(name, order, nullPlacement)` records. A
/// non-null [nullPlacement] overrides every key's placement, as PyArrow's
/// deprecated keyword does.
List<int> _sortByPositions(
  Schema schema,
  List<ChunkedArray> columns,
  Object sorting,
  String? nullPlacement,
) {
  final keys = sorting is String
      ? [(sorting, 'ascending', null)]
      : sorting is Iterable
      ? [
          for (final key in sorting)
            switch (key) {
              (final Object name, final String order) => (name, order, null),
              (final Object name, final String order, final String place) => (
                name,
                order,
                place,
              ),
              _ => throw ArgumentError(
                'Sort keys must be (name, order) or (name, order, '
                'nullPlacement) records, got $key',
              ),
            },
        ]
      : throw ArgumentError.value(sorting, 'sorting');
  if (keys.isEmpty) throw ArrowInvalid('Must specify one or more sort keys');
  final override = nullPlacement == null ? null : _nullsFirst(nullPlacement);
  final keyColumns = <ChunkedArray>[];
  final descending = <bool>[];
  final nullsAtStart = <bool>[];
  for (final (name, order, place) in keys) {
    descending.add(_descendingOrder(order));
    final placeFirst = place == null ? false : _nullsFirst(place);
    nullsAtStart.add(override ?? placeFirst);
    keyColumns.add(columns[_sortKeyIndex(schema, name)]);
  }
  return _sortPositionsForColumns(keyColumns, descending, nullsAtStart);
}

int _sortKeyIndex(Schema schema, Object name) {
  if (name is int) {
    if (name < 0 || name >= schema.length) {
      throw ArrowInvalid('Invalid sort key column: index $name out of range');
    }
    return name;
  }
  if (name is! String) throw ArgumentError.value(name, 'name');
  final matches = schema.getAllFieldIndices(name);
  if (matches.length != 1) {
    throw ArrowInvalid(
      'Invalid sort key column: ${matches.isEmpty ? 'No match' : 'Multiple '
                'matches'} for FieldRef.Name($name)',
    );
  }
  return matches.single;
}
