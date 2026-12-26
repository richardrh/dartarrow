"""PyArrow expressions from lists such as `['==', ['field', 'a'], ['scalar', 1]]`.

Shared by the oracles; test/support/expression.dart is the Dart side.
"""
import pyarrow as pa
import pyarrow.compute as pc

TYPES = {'int8': pa.int8(), 'int16': pa.int16(), 'int32': pa.int32(), 'int64': pa.int64(),
         'float64': pa.float64(), 'string': pa.string(), 'date32': pa.date32(),
         'bool': pa.bool_(), 'dict': pa.dictionary(pa.int32(), pa.string()),
         'timestamp': pa.timestamp('ms'), 'large_string': pa.large_string(),
         'binary': pa.binary(), 'decimal': pa.decimal128(10, 2)}

OPS = {
    '==': lambda a, b: a == b, '!=': lambda a, b: a != b, '<': lambda a, b: a < b,
    '<=': lambda a, b: a <= b, '>': lambda a, b: a > b, '>=': lambda a, b: a >= b,
    '&': lambda a, b: a & b, '|': lambda a, b: a | b, '~': lambda a: ~a,
    '+': lambda a, b: a + b, '-': lambda a, b: a - b, '*': lambda a, b: a * b,
    '/': lambda a, b: a / b, 'is_valid': lambda a: a.is_valid(), 'is_nan': lambda a: a.is_nan(),
}


def E(tree):
    if tree is None:
        return None
    op, *args = tree
    if op == 'field':
        return pc.field(*args)
    if op == 'scalar':
        return pc.scalar(pa.scalar(args[0], TYPES[args[1]]) if len(args) > 1 else args[0])
    if op == 'isin':
        return E(args[0]).isin(args[1])
    if op == 'is_null':
        return E(args[0]).is_null(nan_is_null=args[1])
    if op == 'cast':
        return E(args[0]).cast(TYPES[args[1]], safe=args[2])
    if op == 'call':
        return getattr(pc, args[0])(*[E(a) for a in args[1:]])
    return OPS[op](*[E(a) for a in args])
