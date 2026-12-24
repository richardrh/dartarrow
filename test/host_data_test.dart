import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

void main() {
  group('toTypedList', () {
    test('views each fixed-width type without copying', () {
      final cases = <(pa.DataType, List<Object>, Type, List<num>)>[
        (pa.int8(), [-1, 2], Int8List, [-1, 2]),
        (pa.uint8(), [1, 255], Uint8List, [1, 255]),
        (pa.int16(), [-1, 2], Int16List, [-1, 2]),
        (pa.uint16(), [1, 65535], Uint16List, [1, 65535]),
        (pa.int32(), [-1, 2], Int32List, [-1, 2]),
        (pa.uint32(), [1, 4294967295], Uint32List, [1, 4294967295]),
        (pa.int64(), [-1, 1 << 62], Int64List, [-1, 1 << 62]),
        (pa.uint64(), [1, 2], Uint64List, [1, 2]),
        (pa.float32(), [0.5, 2.0], Float32List, [0.5, 2.0]),
        (pa.float64(), [0.1, 2.0], Float64List, [0.1, 2.0]),
      ];
      for (final (type, values, listType, expected) in cases) {
        // Behind a slice, so that the view must start inside the buffer.
        final whole = pa.array([values.first, ...values], type: type);
        final list = whole.slice(1).toTypedList();
        expect(list, expected, reason: '$type');
        expect(_matches(list, listType), isTrue, reason: '$type');
        expect(
          identical(list.buffer, whole.slice(1).toTypedList().buffer) ||
              list.offsetInBytes == whole.type.bitWidth ~/ 8,
          isTrue,
          reason: '$type is copied',
        );
      }
    });

    test('is read-only', () {
      final list = pa.array([1, 2]).toTypedList() as Int64List;
      expect(() => list[0] = 5, throwsUnsupportedError);
    });

    test('gives stored integers for temporal types', () {
      final stamps = pa.array([1, 2]).cast(pa.timestamp('us', tz: 'UTC'));
      expect(stamps.toTypedList(), isA<Int64List>());
      expect(stamps.toTypedList(), [1, 2]);
      final days = pa.array([3], type: pa.int32()).cast(pa.date32());
      expect(days.toTypedList(), isA<Int32List>());
    });

    test('copies only when allowed', () {
      final cases = <(pa.Array, Object)>[
        (pa.array([1, null, 3]), [1.0, isNaN, 3.0]),
        (
          pa.array([
            null,
            BigInt.parse('18446744073709551615'),
          ], type: pa.uint64()),
          [isNaN, 18446744073709551615.0],
        ),
        (pa.array([1.5, null], type: pa.float32()), [1.5, isNaN]),
        (pa.array([true, false, true]).slice(1), [0, 1]),
        (pa.array([true, null]), [1.0, isNaN]),
        (pa.array([1.5, -2.0], type: pa.float16()), [1.5, -2.0]),
      ];
      for (final (array, expected) in cases) {
        expect(array.toTypedList, throwsA(isA<pa.ArrowInvalid>()));
        expect(array.toTypedList(zeroCopyOnly: false), expected);
      }
    });

    test('reads unaligned memory by copying', () {
      final bytes = Uint8List(17)..[1] = 7;
      final array = pa.Array.fromBuffers(pa.int64(), 2, [
        null,
        pa.Buffer(Uint8List.sublistView(bytes, 1)),
      ]);
      expect(array.toTypedList, throwsA(isA<pa.ArrowInvalid>()));
      expect(array.toTypedList(zeroCopyOnly: false), [7, 0]);
    });

    test('rejects types and nulls without a number', () {
      expect(pa.array(['a']).toTypedList, throwsA(isA<pa.ArrowTypeError>()));
      final days = pa.array([null], type: pa.date32());
      expect(
        () => days.toTypedList(zeroCopyOnly: false),
        throwsA(isA<pa.ArrowInvalid>()),
      );
    });

    test('joins chunks', () {
      final chunked = pa.chunkedArray([
        [1, 2],
        [3],
      ]);
      expect(chunked.toTypedList(), isA<Int64List>());
      expect(chunked.toTypedList(), [1, 2, 3]);
      expect(
        () => chunked.toTypedList(zeroCopyOnly: true),
        throwsA(isA<pa.ArrowInvalid>()),
      );
    });
  });

  group('ArrayBuilder', () {
    test('equals pa.array for every kind of type, across blocks', () {
      final cases = <pa.DataType, List<Object?>>{
        pa.int8(): [1, null, -128],
        pa.int64(): [1, null, BigInt.from(7)],
        pa.float64(): [1.5, null, 2],
        pa.boolType(): [true, null, false],
        pa.string(): ['a', null, ''],
        pa.binary(): [
          Uint8List.fromList([1]),
          null,
        ],
        pa.timestamp('us'): [DateTime.utc(2024), null],
        pa.decimal128(10, 2): [pa.DecimalValue(BigInt.from(150), 2), null],
        pa.listType(pa.int64()): [
          [1, null],
          null,
          <int>[],
        ],
        pa.struct([pa.field('x', pa.string())]): [
          {'x': 'a'},
          null,
        ],
        pa.dictionary(pa.int32(), pa.string()): ['a', null, 'b', 'a'],
        pa.nullType(): [null],
      };
      for (final MapEntry(key: type, value: values) in cases.entries) {
        for (final times in [1, 7000]) {
          final all = [for (var i = 0; i < times; i++) ...values];
          final builder = pa.ArrayBuilder(type)..appendAll(all);
          expect(builder.length, all.length);
          final built = builder.finish()..validate(full: true);
          expect(built.type, type);
          expect(built.toDartList(), pa.array(all, type: type).toDartList());
        }
      }
    });

    test('is empty again after finish', () {
      final builder = pa.ArrayBuilder(pa.int64())..append(1);
      final first = builder.finish();
      expect(builder.length, 0);
      expect(builder.finish().length, 0);
      builder.append(2);
      expect(first.toDartList(), [1]);
      expect(builder.finish().toDartList(), [2]);
    });

    test('rejects a value at once and stays as it was', () {
      final builder = pa.ArrayBuilder(pa.int8())..append(1);
      expect(() => builder.append(1000), throwsA(isA<pa.ArrowInvalid>()));
      expect(() => builder.append('x'), throwsA(isA<ArgumentError>()));
      expect(() => builder.appendAll([2, 1000]), throwsArgumentError);
      expect(builder.finish().toDartList(), [1]);
    });

    test('keeps values as they were when appended', () {
      final list = [1];
      final bytes = Uint8List.fromList([1]);
      final lists = pa.ArrayBuilder(pa.listType(pa.int64()))..append(list);
      final blobs = pa.ArrayBuilder(pa.binary())..append(bytes);
      list[0] = 9;
      bytes[0] = 9;
      expect(lists.finish().toDartList(), [
        [1],
      ]);
      expect(blobs.finish().toDartList(), [
        [1],
      ]);
    });
  });

  group('RecordBatchBuilder', () {
    final schema = pa.schema([
      pa.field('id', pa.int64(), nullable: false),
      pa.field('name', pa.string()),
    ]);

    test('takes maps and lists', () {
      final builder = pa.RecordBatchBuilder(schema)
        ..append({'name': 'a', 'id': 1})
        ..append({'id': 2})
        ..append([3, 'c']);
      expect(builder.length, 3);
      final batch = builder.finish()..validate(full: true);
      expect(batch.schema, schema);
      expect(batch.toDartMap(), {
        'id': [1, 2, 3],
        'name': ['a', null, 'c'],
      });
      expect(builder.finish().numRows, 0);
    });

    test('adds a row whole or not at all', () {
      final builder = pa.RecordBatchBuilder(schema)..append([1, 'a']);
      for (final row in <Object>[
        [2, 5],
        [null, 'b'],
        [2],
        {'id': 2, 'nome': 'b'},
        'row',
      ]) {
        expect(() => builder.append(row), throwsArgumentError, reason: '$row');
      }
      expect(builder.finish().toDartMap(), {
        'id': [1],
        'name': ['a'],
      });
    });
  });
}

bool _matches(Object list, Type type) => switch (type) {
  const (Int8List) => list is Int8List,
  const (Uint8List) => list is Uint8List,
  const (Int16List) => list is Int16List,
  const (Uint16List) => list is Uint16List,
  const (Int32List) => list is Int32List,
  const (Uint32List) => list is Uint32List,
  const (Int64List) => list is Int64List,
  const (Uint64List) => list is Uint64List,
  const (Float32List) => list is Float32List,
  _ => list is Float64List,
};
