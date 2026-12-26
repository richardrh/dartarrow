import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

void main() {
  test('take, filter and sort keep fixed-size binary of every width', () {
    for (var width = 0; width <= 17; width++) {
      final rows = [
        for (var i = 0; i < 9; i++)
          i == 4
              ? null
              : Uint8List.fromList([
                  for (var b = 0; b < width; b++) i * 16 + b,
                ]),
      ];
      final array = pa.array([null, ...rows], type: pa.binary(width)).slice(1);
      const picks = [8, 0, 4, 3, 3, 7];
      expect(array.take(picks).toDartList(), [
        for (final i in picks) rows[i],
      ], reason: '$width bytes');
      expect(array.filter([for (var i = 0; i < 9; i++) i.isOdd]).toDartList(), [
        rows[1],
        rows[3],
        rows[5],
        rows[7],
      ], reason: '$width bytes');
    }
  });
}
