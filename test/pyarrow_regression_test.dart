// Regressions found by comparing with PyArrow 26. Expected values are
// PyArrow's unless a comment says otherwise.
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:dartarrow/json.dart';
import 'package:test/test.dart';

final _encoded = pa.dictionary(pa.int32(), pa.string());

pa.Table _roundTrip(pa.Table table) => ipc
    .openStream((ipc.newStream(table.schema)..writeTable(table)).close())
    .readAll();

int _streamSize(pa.Array column) {
  final batch = pa.recordBatch([column], names: ['c']);
  return (ipc.newStream(batch.schema)..writeBatch(batch)).close().length;
}

void main() {
  group('type equality', () {
    final named = pa.field('x', pa.int32());

    test('ignores list and map child names', () {
      final pairs = <(pa.DataType, pa.DataType)>[
        (pa.listType(named), pa.listType(pa.int32())),
        (pa.largeList(named), pa.largeList(pa.int32())),
        (pa.listView(named), pa.listView(pa.int32())),
        (pa.listType(named, listSize: 2), pa.listType(pa.int32(), listSize: 2)),
        (
          pa.mapType(pa.field('k', pa.string(), nullable: false), named),
          pa.mapType(pa.string(), pa.int32()),
        ),
        (
          pa.struct([pa.field('a', pa.listType(named))]),
          pa.struct([pa.field('a', pa.listType(pa.int32()))]),
        ),
      ];
      for (final (a, b) in pairs) {
        expect(a, b);
        expect(a.hashCode, b.hashCode);
        expect(a.equals(b, checkMetadata: true), isFalse, reason: '$a');
      }
      expect(
        pa.listType(pa.field('x', pa.int32(), nullable: false)),
        isNot(pa.listType(named)),
      );
      expect(pa.struct([named]), isNot(pa.struct([named.withName('y')])));
    });

    test('an empty time zone is no time zone', () {
      expect(pa.timestamp('s', tz: ''), pa.timestamp('s'));
      expect(pa.timestamp('s', tz: '').timeZone, isNull);
    });

    test('cast between equal types still takes the target names', () {
      final source = pa.array([
        [1],
      ], type: pa.listType(named));
      final target = pa.listType(pa.int32());
      expect('${source.cast(target).type}', 'list<item: int32>');
      expect('${source[0].cast(target).type}', 'list<item: int32>');
      expect(
        '${pa.chunkedArray([source]).cast(target).type}',
        'list<item: int32>',
      );
      final struct = pa.array([
        {
          'a': [1],
        },
      ], type: pa.struct([pa.field('a', pa.listType(named))]));
      final cast = struct.cast(pa.struct([pa.field('a', target)]));
      expect('${cast.type}', 'struct<a: list<item: int32>>');
      cast.validate(full: true);
    });

    test('concatenation takes the first names', () {
      final a = pa.array([
        [('a', 1)],
      ], type: pa.mapType(pa.field('k', pa.string(), nullable: false), named));
      final b = pa.array([
        [('b', 2)],
      ], type: pa.mapType(pa.string(), pa.int32()));
      final both = pa.concatArrays([a, b]);
      expect('${both.type}', "map<string ('k'), int32 ('x')>");
      expect(both.toDartList(), [
        [('a', 1)],
        [('b', 2)],
      ]);
      both.validate(full: true);
    });
  });

  group('nested dictionaries', () {
    test('build from host values', () {
      final cases = <(pa.DataType, List<Object?>)>[
        (
          pa.listType(_encoded),
          [
            ['a', 'b'],
            ['b', null],
            null,
          ],
        ),
        (
          pa.listType(_encoded, listSize: 2),
          [
            ['a', 'b'],
            null,
          ],
        ),
        (
          pa.struct([pa.field('x', _encoded)]),
          [
            {'x': 'a'},
            {'x': null},
            null,
          ],
        ),
        (
          pa.mapType(pa.string(), _encoded),
          [
            [('a', 'p')],
            null,
          ],
        ),
      ];
      for (final (type, values) in cases) {
        final built = pa.array(values, type: type);
        built.validate(full: true);
        expect(built.type, type);
        expect(built.toDartList(), values);
        expect(
          _roundTrip(pa.table({'c': built})).column('c').toDartList(),
          values,
        );
      }
      final list = pa.array([
        ['a', 'b'],
        ['b', null],
      ], type: pa.listType(_encoded));
      expect(list.values.dictionary!.toDartList(), ['a', 'b']);
    });

    test('null arrays of every layout', () {
      for (final type in <pa.DataType>[
        pa.listType(_encoded),
        pa.largeList(_encoded),
        pa.listView(_encoded),
        pa.listType(_encoded, listSize: 2),
        pa.mapType(_encoded, _encoded),
        pa.runEndEncoded(pa.int32(), _encoded),
        pa.denseUnion([pa.field('a', _encoded)]),
        pa.sparseUnion([pa.field('a', _encoded)]),
        pa.dictionary(pa.int32(), pa.listType(_encoded)),
      ]) {
        for (final size in [0, 2]) {
          final array = pa.nulls(size, type: type);
          array.validate(full: true);
          expect(array.type, type);
          expect(array.toDartList(), List.filled(size, null), reason: '$type');
        }
      }
    });

    test('take, filter, repeat and table promotion', () {
      final type = pa.listType(_encoded);
      final array = pa.array([
        ['a'],
        ['b'],
      ], type: type);
      expect(array.take([1, null, 1]).toDartList(), [
        ['b'],
        null,
        ['b'],
      ]);
      expect(
        array.filter([
          true,
          null,
        ], nullSelectionBehavior: 'emit_null').toDartList(),
        [
          ['a'],
          null,
        ],
      );
      expect(pa.repeat(array[0], 2).toDartList(), [
        ['a'],
        ['a'],
      ]);
      final joined = pa.concatTables([
        pa.table({
          'i': pa.array([1]),
          'l': array.slice(0, 1),
        }),
        pa.table({
          'i': pa.array([2]),
        }),
      ], promoteOptions: 'default');
      expect(joined.column('l').toDartList(), [
        ['a'],
        null,
      ]);
    });

    test('fillNull fills null indices, not null dictionary values', () {
      final array = pa.Array.fromDictionary([0, 1, null], [null, 'a']);
      expect(array.fillNull('z').toDartList(), [null, 'a', 'z']);
    });
  });

  group('unions', () {
    final ids = pa.array([0, 1, 1], type: pa.int8());

    test('selection keeps the type code of null slots', () {
      final sparse = pa.Array.fromSparseUnion(ids, [
        pa.array([1, 2, 3]),
        pa.array(['a', null, 'c']),
      ]);
      final dense = pa.Array.fromDenseUnion(
        ids,
        pa.array([0, 0, 1], type: pa.int32()),
        [
          pa.array([1]),
          pa.array([null, 'c']),
        ],
      );
      for (final union in [sparse, dense]) {
        final taken = union.take([1, 2, 0, null]);
        taken.validate(full: true);
        expect(taken.typeCodes.toDartList(), [1, 1, 0, 0]);
        expect(taken.toDartList(), [null, 'c', 1, null]);
        expect(union.slice(1).filter([true, false]).typeCodes.toDartList(), [
          1,
        ]);
        final struct = pa.Array.fromStructArrays([union], names: ['u']);
        expect(struct.take([1]).field('u').typeCodes.toDartList(), [1]);
      }
    });

    test('parent nulls reach union and run-end struct children', () {
      // PyArrow aborts on the union and ignores the mask on the run-ends.
      final struct = pa.Array.fromStructArrays(
        [
          pa.Array.fromSparseUnion(ids, [
            pa.array([1, 2, 3]),
            pa.array(['a', 'b', 'c']),
          ]),
          pa.Array.fromRunEnds(pa.array([3], type: pa.int32()), [7]),
        ],
        names: ['u', 'r'],
        mask: [false, true, false],
      );
      final batch = pa.RecordBatch.fromStructArray(struct);
      batch.validate(full: true);
      expect(batch.column(0).toDartList(), [1, null, 'c']);
      expect(batch.column(1).toDartList(), [7, null, 7]);
    });

    test('IPC writes only the child ranges a slice refers to', () {
      const rows = 100000;
      final dense = pa.Array.fromDenseUnion(
        pa.array(List.filled(rows, 0), type: pa.int8()),
        pa.array(List.generate(rows, (i) => i), type: pa.int32()),
        [pa.array(List.generate(rows, (i) => i))],
      );
      final view = pa.Array.fromListViewOffsets(
        pa.array(List.generate(rows, (i) => i), type: pa.int32()),
        pa.array(List.filled(rows, 1), type: pa.int32()),
        pa.array(List.generate(rows, (i) => i)),
      );
      for (final array in [dense, view]) {
        expect(_streamSize(array.slice(rows - 1)), lessThan(1000));
        for (final slice in [
          array.slice(500, 3),
          array.slice(0, 2),
          array.slice(9, 0),
        ]) {
          final read = _roundTrip(pa.table({'c': slice})).column('c');
          read.combineChunks().validate(full: true);
          expect(read.toDartList(), slice.toDartList());
        }
      }
    });

    test('IPC keeps empty list views past a trimmed child valid', () {
      final view = pa.Array.fromListViewOffsets(
        pa.array([1, 4, 1], type: pa.int32()),
        pa.array([2, 0, 1], type: pa.int32()),
        pa.array([0, 1, 2, 3]),
      );
      final read = _roundTrip(pa.table({'c': view})).column('c');
      read.combineChunks().validate(full: true);
      expect(read.toDartList(), [
        [1, 2],
        <Object?>[],
        [1],
      ]);
    });
  });

  group('casts and printing', () {
    List<Object?> strings(List<Object?> values, pa.DataType type) =>
        pa.array(values, type: type).cast(pa.string()).toDartList();

    test('float64 to float16 rounds once', () {
      double pow2(int n) => n < 0 ? 1 / (1 << -n) : (1 << n).toDouble();
      final values = [
        1 + pow2(-11) + pow2(-40),
        1 + pow2(-11) - pow2(-40),
        1 + pow2(-11),
        -(1 + pow2(-11) + pow2(-40)),
        65519.9999999999,
        65520.0,
        pow2(-25),
        pow2(-25) * (1 + pow2(-50)),
        pow2(-24) * 1.5 * (1 + pow2(-45)),
        pow2(-24) * 1.5,
        1e300,
        1e-300,
      ];
      const bits = [
        15361, 15360, 15360, 48129, 31743, 31744, 0, 1, 2, 2, 31744, 0, //
      ];
      List<int> read(pa.Array a) =>
          Uint16List.sublistView(Uint8List.fromList(a.buffers()[1]!.bytes));
      expect(read(pa.array(values, type: pa.float16())), bits);
      expect(read(pa.array(values).cast(pa.float16())), bits);
    });

    test('date64 to string truncates toward the epoch', () {
      expect(strings([-1, -86400000, -86400001, 86399999], pa.date64()), [
        '1970-01-01',
        '1969-12-31',
        '1969-12-31',
        '1970-01-01',
      ]);
    });

    test('years Arrow cannot format', () {
      expect(strings([11248758, -12687773], pa.date32()), [
        '<value out of range: 11248758>',
        '<value out of range: -12687773>',
      ]);
      expect(strings([971892691200], pa.timestamp('s')), [
        '<value out of range: 971892691200>',
      ]);
      expect(
        () => strings([971892691200], pa.timestamp('s', tz: 'UTC')),
        throwsA(isA<pa.ArrowInvalid>()),
      );
    });

    test('string to decimal accepts a bare fraction', () {
      final type = pa.decimal128(5, 2);
      expect(
        pa.array(['.5', '5.', '-.5', '+.5e1']).cast(type).toDartList(),
        [50, 500, -50, 500].map((v) => pa.DecimalValue(v, 2)),
      );
      for (final text in ['.', '', 'e1', '.e1']) {
        expect(
          () => pa.array([text]).cast(type),
          throwsA(isA<pa.ArrowInvalid>()),
          reason: text,
        );
      }
    });

    test('string to timestamp needs a time before a zone', () {
      final type = pa.timestamp('s', tz: 'UTC');
      expect(
        pa
            .array(['2020-01-01 10Z', '2020-01-01T10+05'])
            .cast(type)
            .cast(pa.int64())
            .toDartList(),
        [1577872800, 1577854800],
      );
      for (final text in ['2020-01-01Z', '2020-01-01+05:00']) {
        expect(
          () => pa.array([text]).cast(type),
          throwsA(isA<pa.ArrowInvalid>()),
          reason: text,
        );
      }
    });

    test('historical offsets print their seconds', () {
      expect(
        '${pa.scalar(-2717650800, type: pa.timestamp('s', tz: 'Asia/Kolkata'))}',
        '1883-11-18 22:21:10+05:21:10',
      );
    });
  });

  test('equal map, union and run-end scalars hash equally', () {
    final map = pa.mapType(pa.string(), pa.float64());
    pa.Scalar union(double value) =>
        pa.Array.fromSparseUnion(pa.array([0], type: pa.int8()), [
          pa.array([value], type: pa.float64()),
        ])[0];
    pa.Scalar runs(double value) => pa.array([
      [value],
    ], type: pa.runEndEncoded(pa.int32(), pa.listType(pa.float64())))[0];
    for (final (a, b) in [
      (pa.scalar([('k', 0.0)], type: map), pa.scalar([('k', -0.0)], type: map)),
      (union(0.0), union(-0.0)),
      (runs(0.0), runs(-0.0)),
    ]) {
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    }
  });

  test('a failed stream read is final', () {
    final type = pa.dictionary(pa.int32(), pa.string());
    final schema = pa.schema([pa.field('d', type)]);
    pa.RecordBatch batch(List<String> values) =>
        pa.recordBatch([pa.array(values, type: type)], schema: schema);
    final bytes =
        (ipc.newStream(schema)
              ..writeBatch(batch(['a', 'b']))
              ..writeBatch(batch(['x', 'y'])))
            .close();
    final reader = ipc.openStream(
      bytes,
      limits: const ipc.IpcLimits(maxDictionaries: 1),
    );
    expect(reader.readNextBatch()!.column(0).toDartList(), ['a', 'b']);
    expect(reader.readNextBatch, throwsFormatException);
    expect(reader.readNextBatch, throwsFormatException);
  });

  group('owned JSON expansion limits', () {
    const codec = OwnedBatchJsonCodec();
    pa.RecordBatch batch(pa.Array column) =>
        pa.recordBatch([column], names: ['c']);
    pa.DataType wide(int size) => pa.listType(pa.int8(), listSize: size);

    test('count every child of null structs and sparse unions', () {
      final struct = pa.struct([
        for (var i = 0; i < 100; i++) pa.field('f$i', wide(40)),
      ]);
      expect(
        () => codec.fromJson(codec.toJson(batch(pa.nulls(100, type: struct)))),
        throwsFormatException,
      );
      final union = pa.Array.fromSparseUnion(
        pa.array(List.filled(100, 0), type: pa.int8()),
        [
          pa.array(List.filled(100, 1), type: pa.int8()),
          for (var i = 0; i < 20; i++) pa.nulls(100, type: wide(100)),
        ],
      );
      expect(
        () => codec.fromJson(codec.toJson(batch(union))),
        throwsFormatException,
      );
    });

    test('accept ordinary null structs and unselected dense children', () {
      final structs = batch(
        pa.nulls(
          30000,
          type: pa.struct([
            for (var i = 0; i < 10; i++) pa.field('f$i', pa.int64()),
          ]),
        ),
      );
      expect(codec.fromJson(codec.toJson(structs)).equals(structs), isTrue);
      final dense = batch(
        pa.Array.fromDenseUnion(
          pa.array(List.filled(200, 0), type: pa.int8()),
          pa.array(List.generate(200, (i) => i), type: pa.int32()),
          [
            pa.array(List.filled(200, 1), type: pa.int8()),
            pa.nulls(0, type: wide(1000)),
          ],
        ),
      );
      expect(codec.fromJson(codec.toJson(dense)).equals(dense), isTrue);
    });
  });

  test('a leading U+FEFF is a character of the string', () {
    const values = ['\uFEFFa', '\uFEFF\uFEFF', 'a\uFEFF', '\uFEFF', ''];
    for (final type in [pa.string(), pa.largeString(), pa.stringView()]) {
      final array = pa.array(values, type: type);
      expect(array.toDartList(), values);
      expect([for (final v in array.scalars) v.asDart()], values);
    }
    final listed = pa.array([values]);
    expect(listed.toDartList(), [values]);
    expect(() => pa.array(['\uFEFF5']).cast(pa.int64()), throwsArgumentError);
  });
}
