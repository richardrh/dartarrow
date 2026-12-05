/// Datatype predicates mirroring PyArrow's `pyarrow.types` module. Import
/// with a prefix:
///
/// ```dart
/// import 'package:dartarrow/types.dart' as types;
///
/// types.isInteger(pa.int8()); // true
/// ```
///
/// Each predicate tests the type's own id, as PyArrow does: an extension or
/// dictionary type is never classified by its storage or value type. The
/// binding-only `int128`/`uint128` integers are not Arrow integer types and
/// match no integer predicate.
library dartarrow_types;

import 'arrow.dart';

bool _int(DataType t, int bits, bool signed) =>
    t is IntegerType && t.bitWidth == bits && t.signed == signed;
bool _float(DataType t, int bits) => t is FloatingType && t.bitWidth == bits;
bool _decimal(DataType t, int bits) => t is DecimalType && t.bitWidth == bits;
bool _list(DataType t, {required bool large, required bool view}) =>
    t is ListType &&
    (t.offsetWidth == OffsetWidth.large) == large &&
    t.view == view;
bool _time(DataType t, int bits) =>
    t is TimeType &&
    (t.unit == TimeUnit.second || t.unit == TimeUnit.millisecond) ==
        (bits == 32);

bool isNull(DataType t) => t is NullType;
bool isBoolean(DataType t) => t is BooleanType;
bool isInteger(DataType t) => isSignedInteger(t) || isUnsignedInteger(t);
bool isSignedInteger(DataType t) =>
    t is IntegerType && t.signed && t.bitWidth <= 64;
bool isUnsignedInteger(DataType t) =>
    t is IntegerType && !t.signed && t.bitWidth <= 64;
bool isInt8(DataType t) => _int(t, 8, true);
bool isInt16(DataType t) => _int(t, 16, true);
bool isInt32(DataType t) => _int(t, 32, true);
bool isInt64(DataType t) => _int(t, 64, true);
bool isUint8(DataType t) => _int(t, 8, false);
bool isUint16(DataType t) => _int(t, 16, false);
bool isUint32(DataType t) => _int(t, 32, false);
bool isUint64(DataType t) => _int(t, 64, false);
bool isFloating(DataType t) => t is FloatingType;
bool isFloat16(DataType t) => _float(t, 16);
bool isFloat32(DataType t) => _float(t, 32);
bool isFloat64(DataType t) => _float(t, 64);
bool isList(DataType t) => _list(t, large: false, view: false);
bool isLargeList(DataType t) => _list(t, large: true, view: false);
bool isFixedSizeList(DataType t) => t is FixedSizeListType;
bool isListView(DataType t) => _list(t, large: false, view: true);
bool isLargeListView(DataType t) => _list(t, large: true, view: true);
bool isStruct(DataType t) => t is StructType;
bool isUnion(DataType t) => t is UnionType;

/// Lists of every layout, maps, structs, unions and run-end encoded types.
bool isNested(DataType t) =>
    t is ListType ||
    t is FixedSizeListType ||
    t is MapType ||
    t is StructType ||
    t is UnionType ||
    t is RunEndEncodedType;
bool isRunEndEncoded(DataType t) => t is RunEndEncodedType;

/// Dates, times, timestamps, durations and month-day-nano intervals.
bool isTemporal(DataType t) =>
    t is TimestampType ||
    t is DurationType ||
    t is TimeType ||
    t is DateType ||
    isInterval(t);
bool isTimestamp(DataType t) => t is TimestampType;
bool isDuration(DataType t) => t is DurationType;
bool isTime(DataType t) => t is TimeType;
bool isTime32(DataType t) => _time(t, 32);
bool isTime64(DataType t) => _time(t, 64);
bool isBinary(DataType t) =>
    t is BinaryType && t.offsetWidth == OffsetWidth.normal;
bool isLargeBinary(DataType t) =>
    t is BinaryType && t.offsetWidth == OffsetWidth.large;
bool isBinaryView(DataType t) =>
    t is BinaryType && t.offsetWidth == OffsetWidth.view;
bool isString(DataType t) =>
    t is Utf8Type && t.offsetWidth == OffsetWidth.normal;
bool isLargeString(DataType t) =>
    t is Utf8Type && t.offsetWidth == OffsetWidth.large;
bool isStringView(DataType t) =>
    t is Utf8Type && t.offsetWidth == OffsetWidth.view;

/// Alias of [isString], as PyArrow's `is_unicode`.
bool isUnicode(DataType t) => isString(t);

/// Alias of [isLargeString], as PyArrow's `is_large_unicode`.
bool isLargeUnicode(DataType t) => isLargeString(t);
bool isFixedSizeBinary(DataType t) => t is FixedSizeBinaryType;
bool isDate(DataType t) => t is DateType;
bool isDate32(DataType t) => t is DateType && t.unit == DateUnit.day;
bool isDate64(DataType t) => t is DateType && t.unit == DateUnit.millisecond;
bool isMap(DataType t) => t is MapType;
bool isDecimal(DataType t) => t is DecimalType;
bool isDecimal32(DataType t) => _decimal(t, 32);
bool isDecimal64(DataType t) => _decimal(t, 64);
bool isDecimal128(DataType t) => _decimal(t, 128);
bool isDecimal256(DataType t) => _decimal(t, 256);
bool isDictionary(DataType t) => t is DictionaryType;

/// Month-day-nano intervals only, as PyArrow's `is_interval`.
bool isInterval(DataType t) =>
    t is IntervalType && t.unit == IntervalUnit.monthDayNano;

/// Fixed-width scalar types: booleans, integers, floats, dates, times,
/// timestamps, durations and intervals.
bool isPrimitive(DataType t) =>
    t is BooleanType ||
    isInteger(t) ||
    t is FloatingType ||
    t is DateType ||
    t is TimeType ||
    t is TimestampType ||
    t is DurationType ||
    t is IntervalType;

/// Whether [value] is a host boolean, as PyArrow's `is_boolean_value`.
bool isBooleanValue(Object? value) => value is bool;

/// Whether [value] is a host integer (`int` or `BigInt`), as PyArrow's
/// `is_integer_value`.
bool isIntegerValue(Object? value) => value is int || value is BigInt;

/// Whether [value] is a host floating-point number, as PyArrow's
/// `is_float_value`.
/// Whole numbers count as integers on dart2js, where they are also doubles.
bool isFloatValue(Object? value) => value is double && value is! int;
