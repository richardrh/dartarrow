// Replays tool/conformance/oracle_compute_math.py: PyArrow 26 results for
// the numeric, conditional, set lookup and cast functions of
// pyarrow.compute.
import 'support/compute_fixture.dart';

Future<void> main() async {
  final fixture = await ComputeFixture.load(
    'test/conformance/fixtures/compute_math_pyarrow.json',
  );
  replay(fixture, options: buildOptions);
}
