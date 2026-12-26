import 'package:dartarrow/arrow.dart' as pa;
import 'package:test/test.dart';

/// Deliberate difference from PyArrow: `str()` of a nanosecond scalar with a
/// sub-microsecond part raises in PyArrow (Python's datetime stops at
/// microseconds). `toString` must not throw, so it extends Python's text to
/// nine fraction digits, as pandas does.
void main() {
  List<String> texts(pa.Array values) => [
    for (final s in values.scalars) s.toString(),
  ];

  test('time64[ns]', () {
    expect(texts(pa.array([1, 1500, 86399999999999], type: pa.time64('ns'))), [
      '00:00:00.000000001',
      '00:00:00.000001500',
      '23:59:59.999999999',
    ]);
  });

  test('timestamp[ns] naive, UTC and named zone', () {
    expect(texts(pa.array([1, -1], type: pa.timestamp('ns'))), [
      '1970-01-01 00:00:00.000000001',
      '1969-12-31 23:59:59.999999999',
    ]);
    const t = 1700000000000000001;
    expect(
      pa.array([t], type: pa.timestamp('ns', tz: 'UTC'))[0].toString(),
      '2023-11-14 22:13:20.000000001+00:00',
    );
    expect(
      pa.array([
        t,
      ], type: pa.timestamp('ns', tz: 'America/New_York'))[0].toString(),
      '2023-11-14 17:13:20.000000001-05:00',
    );
  });

  test('duration[ns]', () {
    expect(texts(pa.array([1, -1], type: pa.duration('ns'))), [
      '0:00:00.000000001',
      '-1 day, 23:59:59.999999999',
    ]);
  });
}
