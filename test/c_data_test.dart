// Round trips through the Arrow C Data and C Stream Interfaces in Dart
// alone; tool/conformance/c_data_interop.dart checks them against PyArrow.
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/arrow_c.dart';
import 'package:test/test.dart';

@Native<Pointer<Void> Function(Size, Size)>(symbol: 'calloc')
external Pointer<Void> _calloc(int count, int size);

@Native<Void Function(Pointer<Void>)>(symbol: 'free')
external void _free(Pointer<Void> pointer);

final _owned = <Pointer<Void>>[];

Pointer<T> _alloc<T extends NativeType>(int size) {
  final p = _calloc(size, 1).cast<T>();
  _owned.add(p.cast());
  return p;
}

Pointer<CArrowSchema> _schema() => _alloc(72);
Pointer<CArrowArray> _array() => _alloc(80);

/// Allocates garbage until [done] holds, so that finalizers run.
Future<void> _collect(bool Function() done, [int rounds = 3000]) async {
  for (var i = 0; i < rounds && !done(); i++) {
    List.generate(100000, (i) => [i]);
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

pa.DataType _roundTripType(pa.DataType type) {
  final s = _schema();
  exportType(type, s);
  final result = importType(s);
  expect(s.ref.release.address, 0);
  return result;
}

pa.Array _roundTrip(pa.Array array) {
  final a = _array();
  final s = _schema();
  exportArray(array, a, s);
  return importArray(a, s);
}

void main() {
  tearDownAll(() {
    for (final p in _owned) {
      _free(p);
    }
  });

  final types = <pa.DataType>[
    pa.nullType(),
    pa.boolType(),
    pa.int8(),
    pa.uint64(),
    pa.float16(),
    pa.float64(),
    pa.decimal32(5, 2),
    pa.decimal64(18, -3),
    pa.decimal128(38, 10),
    pa.decimal256(76, 0),
    pa.string(),
    pa.largeBinary(),
    pa.stringView(),
    pa.binaryView(),
    pa.FixedSizeBinaryType(3),
    pa.date32(),
    pa.date64(),
    pa.time32(pa.TimeUnit.millisecond),
    pa.time64(pa.TimeUnit.nanosecond),
    pa.timestamp(pa.TimeUnit.microsecond, tz: 'Europe/Paris'),
    pa.duration(pa.TimeUnit.second),
    const pa.IntervalType(pa.IntervalUnit.yearMonth),
    const pa.IntervalType(pa.IntervalUnit.dayTime),
    pa.monthDayNanoInterval(),
    pa.listType(pa.int32()),
    pa.largeListView(pa.field('x', pa.string(), nullable: false)),
    pa.FixedSizeListType(pa.field('item', pa.int8()), 2),
    pa.struct([
      pa.field('a', pa.int8(), metadata: {'k': 'v'}),
      pa.field('b', pa.string(), nullable: false),
    ]),
    pa.mapType(pa.string(), pa.int64(), keysSorted: true),
    pa.denseUnion(
      [pa.field('a', pa.int8()), pa.field('b', pa.string())],
      typeCodes: [3, 9],
    ),
    pa.sparseUnion([pa.field('a', pa.int8())]),
    pa.runEndEncoded(pa.int32(), pa.string()),
    pa.dictionary(pa.int16(), pa.string(), ordered: true),
    pa.uuid(),
    pa.opaque(pa.nullType(), 't', 'v'),
  ];

  group('types', () {
    for (final type in types) {
      test('$type', () {
        expect(_roundTripType(type).equals(type, checkMetadata: true), isTrue);
      });
    }

    test('fields and schemas keep names, nullability and metadata', () {
      final f = pa.field('x', pa.int8(), nullable: false, metadata: {'a': 'b'});
      final s = _schema();
      exportField(f, s);
      expect(importField(s).equals(f, checkMetadata: true), isTrue);
      final schema = pa.Schema(
        [f, pa.field('y', pa.uuid())],
        metadata: {'m': 'n'},
      );
      exportSchema(schema, s);
      expect(importSchema(s).equals(schema, checkMetadata: true), isTrue);
    });

    test('an unregistered extension keeps its storage and annotation', () {
      final type = pa.ExtensionType('my.ext', pa.int8(), metadata: [1, 2]);
      final s = _schema();
      exportField(pa.field('e', type), s);
      final field = importField(s);
      expect(field.type, pa.int8());
      expect(
        field.metadata![Uint8List.fromList('ARROW:extension:name'.codeUnits)],
        'my.ext'.codeUnits,
      );
      expect(
        field.metadata![Uint8List.fromList(
          'ARROW:extension:metadata'.codeUnits,
        )],
        [1, 2],
      );
    });

    test('binding int128 has no C format', () {
      expect(
        () => exportType(pa.bindingInt128(), _schema()),
        throwsA(isA<pa.ArrowNotImplementedError>()),
      );
    });

    test('a non-struct schema import fails and releases', () {
      final s = _schema();
      exportType(pa.int8(), s);
      expect(() => importSchema(s), throwsA(isA<pa.ArrowInvalid>()));
      expect(s.ref.release.address, 0);
      expect(() => importType(s), throwsA(isA<pa.ArrowInvalid>()));
    });
  });

  group('arrays', () {
    final arrays = <String, pa.Array>{
      'null': pa.nulls(3),
      'bool slice': pa.array([true, null, false, true]).slice(1, 2),
      'int slice': pa.array([1, null, 3, 4]).slice(1),
      'string': pa.array(['a', null, 'ccc']),
      'large string slice': pa
          .array(['a', 'bb', null], type: pa.largeString())
          .slice(1),
      'string view': pa.array([
        'short',
        null,
        'a string longer than twelve bytes',
      ], type: pa.stringView()),
      'empty view': pa.array([], type: pa.binaryView()),
      'empty': pa.array([], type: pa.string()),
      'decimal32': pa.array([
        pa.DecimalValue.parse('1.25'),
        null,
      ], type: pa.decimal32(5, 2)),
      'fsb': pa.array([
        Uint8List.fromList([1, 2]),
        null,
      ], type: pa.FixedSizeBinaryType(2)),
      'interval': pa.array([
        pa.IntervalValue.monthDayNano(1, 2, 3),
        null,
      ], type: pa.monthDayNanoInterval()),
      'list slice': pa
          .array([
            [1, 2],
            null,
            [3],
          ])
          .slice(1),
      'list view': pa.array([
        [1, 2],
        null,
      ], type: pa.listView(pa.int64())),
      'fixed list': pa.array([
        [1, 2],
        null,
      ], type: pa.FixedSizeListType(pa.field('item', pa.int64()), 2)),
      'struct slice': pa
          .array([
            {'a': 1, 'b': 'x'},
            null,
            {'a': 3, 'b': null},
          ])
          .slice(1),
      'map': pa.array([
        [MapEntry('a', 1)],
        null,
      ], type: pa.mapType(pa.string(), pa.int64())),
      'sparse union': pa.Array.fromSparseUnion(
        pa.array([0, 1, 0], type: pa.int8()),
        [
          pa.array([1, null, 3]),
          pa.array(['a', 'b', 'c']),
        ],
      ).slice(1),
      'dense union': pa.Array.fromDenseUnion(
        pa.array([0, 1], type: pa.int8()),
        pa.array([0, 0], type: pa.int32()),
        [
          pa.array([1]),
          pa.array(['a']),
        ],
      ),
      'run end': pa.Array.fromRunEnds(
        pa.array([2, 5], type: pa.int32()),
        pa.array(['x', null]),
      ).slice(1, 3),
      'dictionary': pa.array(['a', 'b', 'a', null]).dictionaryEncode(),
      'extension': pa
          .array([Uint8List(16), null], type: pa.FixedSizeBinaryType(16))
          .cast(pa.uuid()),
    };
    for (final MapEntry(:key, :value) in arrays.entries) {
      test(key, () {
        final result = _roundTrip(value);
        expect(result.type, value.type);
        expect(result.toDartList(), value.toDartList());
        expect(result.nullCount, value.nullCount);
        result.validate(full: true);
      });
    }

    test('a released array is rejected', () {
      final a = _array();
      exportArray(pa.array([1]), a);
      importArray(a, pa.int64());
      expect(
        () => importArray(a, pa.int64()),
        throwsA(
          isA<pa.ArrowInvalid>().having(
            (e) => e.message,
            'message',
            'Cannot import released ArrowArray',
          ),
        ),
      );
    });

    test('a buffer count mismatch fails and releases', () {
      final a = _array();
      exportArray(pa.array([1]), a);
      expect(
        () => importArray(a, pa.string()),
        throwsA(isA<pa.ArrowInvalid>()),
      );
      expect(a.ref.release.address, 0);
    });

    test('a moved-out child outlives its released parent', () {
      final a = _array();
      exportArray(
        pa.array([
          {'a': 1, 'b': 'x'},
        ]),
        a,
      );
      final child = _array();
      final inner = a.ref.children[1];
      for (var i = 0; i < 80; i++) {
        child.cast<Uint8>()[i] = inner.cast<Uint8>()[i];
      }
      inner.ref.release = Pointer.fromAddress(0);
      a.ref.release.asFunction<void Function(Pointer<CArrowArray>)>()(a);
      expect(importArray(child, pa.string()).toDartList(), ['x']);
    });

    test('release works from another thread', () async {
      final a = _array();
      exportArray(pa.array(['a', 'b']), a);
      final address = a.address;
      await Isolate.run(() {
        final p = Pointer<CArrowArray>.fromAddress(address);
        p.ref.release.asFunction<void Function(Pointer<CArrowArray>)>()(p);
      });
      expect(a.ref.release.address, 0);
    });
  });

  group('foreign producer', () {
    var released = 0;
    void release(Pointer<CArrowArray> p) {
      released++;
      p.ref.release = Pointer.fromAddress(0);
    }

    final callback =
        NativeCallable<Void Function(Pointer<CArrowArray>)>.isolateLocal(
          release,
        );
    tearDownAll(callback.close);

    Pointer<CArrowArray> int32s(int dataAddress, int length) {
      final buffers = _alloc<Pointer<Void>>(16);
      buffers[1] = Pointer.fromAddress(dataAddress);
      final a = _array();
      a.ref
        ..length = length
        ..nBuffers = 2
        ..buffers = buffers
        ..release = callback.nativeFunction;
      return a;
    }

    test('releases once after the last view is collected', () async {
      final data = _alloc<Int32>(16)..[0] = 7;
      final before = released;
      final views = <Object>[
        importArray(int32s(data.address, 2), pa.int32()).slice(1),
      ];
      views.add(
        (views[0] as pa.Array).buffers()[1]!.bytes.buffer.asInt32List(),
      );
      expect(released, before);
      views.removeAt(0);
      await _collect(() => false, 50);
      expect((views[0] as Int32List)[0], 7);
      expect(released, before);
      views.clear();
      await _collect(() => released > before);
      expect(released, before + 1);
    });

    test('copies unaligned buffers and releases at once', () {
      final data = _alloc<Uint8>(16);
      for (var i = 0; i < 8; i++) {
        data[1 + i] = i;
      }
      final before = released;
      final array = importArray(int32s(data.address + 1, 2), pa.int32());
      expect(released, before + 1);
      expect(array.toDartList(), [0x03020100, 0x07060504]);
    });

    test('null and empty buffers need no memory', () {
      final before = released;
      final array = importArray(int32s(0, 0), pa.int32());
      expect(array.length, 0);
      expect(released, before + 1);
    });
  });

  group('streams', () {
    test('record batches', () {
      final schema = pa.Schema(
        [pa.field('a', pa.int64())],
        metadata: {'k': 'v'},
      );
      final batches = [
        pa.RecordBatch.fromArrays([
          pa.array([1, 2]),
        ], schema: schema),
        pa.RecordBatch.fromArrays([
          pa.array([null]),
        ], schema: schema),
      ];
      final s = _alloc<CArrowArrayStream>(40);
      exportRecordBatchStream(batches, s);
      final reader = importRecordBatchStream(s);
      expect(s.ref.release.address, 0);
      expect(reader.schema.equals(schema, checkMetadata: true), isTrue);
      final table = reader.readAll();
      expect(table.toDartMap(), {
        'a': [1, 2, null],
      });
      expect(reader.readNextBatch(), isNull);
      reader.close();
      expect(() => reader.readNextBatch(), throwsA(isA<pa.ArrowInvalid>()));
    });

    test('tables and an unread stream release', () {
      final table = pa.Table.fromDartMap({
        'a': [1, 2],
      });
      final s = _alloc<CArrowArrayStream>(40);
      exportRecordBatchStream(table, s);
      s.ref.release.asFunction<void Function(Pointer<CArrowArrayStream>)>()(s);
      expect(s.ref.release.address, 0);
      exportRecordBatchStream(table, s);
      expect(importRecordBatchStream(s).readAll().equals(table), isTrue);
    });

    test('chunked arrays', () {
      final chunked = pa.chunkedArray([
        pa.array(['a']),
        pa.array([null, 'b']),
      ]);
      final s = _alloc<CArrowArrayStream>(40);
      exportChunkedArray(chunked, s);
      final result = importChunkedArray(s);
      expect(result.equals(chunked), isTrue);
      expect(result.chunks.length, 2);
      expect(s.ref.release.address, 0);
    });
  });
}
