import 'package:dartarrow/arrow.dart' as pa;

/// The class name an oracle fixture records for [error]; the Dart side of
/// `tool/conformance/arrow_errors.py`. Subclasses are tested first.
String arrowErrorClass(Object error) => switch (error) {
  pa.ArrowNotImplementedError() => 'ArrowNotImplementedError',
  pa.ArrowInvalid() => 'ArrowInvalid',
  pa.ArrowTypeError() => 'ArrowTypeError',
  RangeError() => 'RangeError',
  ArgumentError() => 'ArgumentError',
  FormatException() => 'FormatException',
  _ => 'Unexpected ${error.runtimeType}: $error',
};
