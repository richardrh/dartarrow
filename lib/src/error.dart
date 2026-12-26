part of 'core.dart';

/// Invalid Arrow values or a conversion that would violate the target type.
/// Distinct from argument-shape errors such as a negative slice length.
class ArrowInvalid extends ArgumentError {
  ArrowInvalid(String message) : super(message);
}

/// An incompatible Arrow datatype or collection of datatypes.
class ArrowTypeError extends ArgumentError {
  ArrowTypeError(String message) : super(message);
}

/// An operation Arrow does not implement for the given datatypes, such as an
/// unsupported cast (PyArrow `ArrowNotImplementedError`).
class ArrowNotImplementedError extends UnsupportedError {
  ArrowNotImplementedError(String message) : super(message);
}

/// A plain argument error where PyArrow's Python layer raises a bare
/// `ValueError` inside construction; `array()` passes it through instead of
/// reporting it as [ArrowInvalid].
class _PythonValueError extends ArgumentError {
  _PythonValueError(String message) : super(message);
}
