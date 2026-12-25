// Temporal compute behaviour the PyArrow oracle cannot record.
import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:test/test.dart';

void main() {
  // PyArrow 26 divides by zero (SIGFPE) on a zero multiple.
  test('a zero rounding multiple is ArrowInvalid', () {
    final x = pa.array([0], type: pa.timestamp('s'));
    for (final unit in ['second', 'day', 'week', 'month', 'year']) {
      expect(
        () => pc.floorTemporal(x, multiple: 0, unit: unit),
        throwsA(isA<pa.ArrowInvalid>()),
      );
    }
  });
}
