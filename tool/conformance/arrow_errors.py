"""The Dart exception class expected for a PyArrow exception.

Shared by every oracle_*.py so one PyArrow error always maps to one Dart
class. The mapping follows the class, not the message: the most specific
PyArrow class decides, and a plain Python ValueError (raised by pyarrow's
Python layer rather than Arrow C++) is the less specific ArgumentError,
just as ArrowInvalid is a ValueError subclass in Python and an
ArgumentError subclass in Dart.
"""

import pyarrow as pa


def dart_error_class(e):
    if isinstance(e, NotImplementedError):  # incl. pa.ArrowNotImplementedError
        return 'ArrowNotImplementedError'
    if isinstance(e, IndexError):  # incl. pa.ArrowIndexError
        return 'RangeError'
    if isinstance(e, KeyError):  # incl. pa.ArrowKeyError
        return 'ArgumentError'
    if isinstance(e, TypeError):  # incl. pa.ArrowTypeError
        return 'ArrowTypeError'
    # UnicodeDecodeError: materializing invalid UTF-8 that an unchecked
    # cast let through, i.e. invalid Arrow data.
    if isinstance(e, (pa.ArrowInvalid, OverflowError, UnicodeError)):
        return 'ArrowInvalid'
    if isinstance(e, ValueError):
        return 'ArgumentError'
    if isinstance(e, OSError):  # pa.ArrowIOError: corrupt compressed input
        return 'FormatException'
    raise e
