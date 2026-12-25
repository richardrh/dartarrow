// String functions on patterns that hang PyArrow 26, so that its oracle
// cannot cover them.
import 'package:dartarrow/arrow.dart' as pa;
import 'package:dartarrow/compute.dart' as pc;
import 'package:test/test.dart';

void main() {
  test('empty-matching patterns that hang PyArrow terminate', () {
    final words = pa.array(['ab', '']);
    expect((pc.replaceSubstring(words, '', '-') as pa.Array).toDartList(), [
      '-a-b-',
      '-',
    ]);
    expect((pc.splitPatternRegex(words, 'x*') as pa.Array).toDartList(), [
      ['a', 'b', ''],
      [''],
    ]);
  });
}
