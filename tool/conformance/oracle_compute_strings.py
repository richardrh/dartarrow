#!/usr/bin/env python3
"""PyArrow 26 oracle for the string and binary functions of pyarrow.compute.

`types` holds the result type (or error class) of every function over every
string-ish input type, on one-row all-null arrays. `cases` holds values:
arguments and results travel as base64 Arrow IPC streams, as in
oracle_compute.py.

    .venv/bin/python tool/conformance/oracle_compute_strings.py
"""
import base64
import json
import random
import sys
from pathlib import Path

import pyarrow as pa
import pyarrow.compute as pc

sys.path.insert(0, str(Path(__file__).resolve().parent))
from arrow_errors import dart_error_class as error_class  # noqa: E402

OUT = Path('test/conformance/fixtures/compute_strings_pyarrow.json')

TYPES = [
    pa.string(), pa.large_string(), pa.string_view(), pa.binary(),
    pa.large_binary(), pa.binary(2), pa.binary_view(),
    pa.dictionary(pa.int8(), pa.string()), pa.null(), pa.int8(),
]

# Options each function is typed with in the type table.
MATCH = ['match_substring', 'match_substring_regex', 'match_like', 'starts_with',
         'ends_with', 'find_substring', 'find_substring_regex', 'count_substring',
         'count_substring_regex']
TYPE_OPTIONS = {
    **{f: {'pattern': 'a'} for f in MATCH},
    **{f'{p}_{s}': {'width': 3} for p in ('ascii', 'utf8') for s in ('center', 'lpad', 'rpad')},
    **{f'{p}_{s}trim': {'characters': 'a'} for p in ('ascii', 'utf8') for s in ('', 'l', 'r')},
    'binary_replace_slice': {'start': 0, 'stop': 1, 'replacement': 'x'},
    'utf8_replace_slice': {'start': 0, 'stop': 1, 'replacement': 'x'},
    'binary_slice': {'start': 0}, 'utf8_slice_codeunits': {'start': 0},
    'extract_regex': {'pattern': '(?P<a>.)'}, 'extract_regex_span': {'pattern': '(?P<a>.)'},
    'utf8_normalize': {'form': 'NFC'}, 'utf8_zero_fill': {'width': 3},
    'replace_substring': {'pattern': 'a', 'replacement': 'b'},
    'replace_substring_regex': {'pattern': 'a', 'replacement': 'b'},
    'split_pattern': {'pattern': 'a'}, 'split_pattern_regex': {'pattern': 'a'},
}
FUNCTIONS = sorted(f for f in pc.list_functions() if f.startswith((
    'utf8_', 'ascii_', 'string_is_ascii', 'binary_', 'match_', 'starts_with',
    'ends_with', 'find_substring', 'count_substring', 'replace_substring',
    'extract_regex', 'split_pattern')))


def stream(value):
    """[kind, base64 IPC stream] of an Array, ChunkedArray, Scalar or Table."""
    if isinstance(value, pa.Table):
        kind, table = 'table', value
    elif isinstance(value, pa.ChunkedArray):
        kind, table = 'chunked', pa.table([value], names=['c'])
    elif isinstance(value, pa.Scalar):
        kind, table = 'scalar', pa.table([pa.array([value], value.type)], names=['c'])
    else:
        kind, table = 'array', pa.table([value], names=['c'])
    sink = pa.BufferOutputStream()
    with pa.ipc.new_stream(sink, table.schema) as writer:
        writer.write_table(table)
    return [kind, base64.b64encode(sink.getvalue().to_pybytes()).decode()]


def attempt(call):
    try:
        return call()
    except Exception as error:
        return {'error': error_class(error)}


def call(fn, args, options):
    if fn == 'binary_join_element_wise':
        return pc.binary_join_element_wise(*args, **options)
    return getattr(pc, fn)(*args, **options)


def type_args(fn, t):
    x = pa.nulls(1, t)
    if fn == 'binary_join':
        return [pa.nulls(1, pa.list_(t)), x]
    if fn == 'binary_join_element_wise':
        return [x, x]
    if fn == 'binary_repeat':
        return [x, pa.array([1])]
    return [x]


def type_table():
    names = []
    table = {}
    for fn in FUNCTIONS:
        row = []
        for t in TYPES:
            result = attempt(lambda: str(call(fn, type_args(fn, t), TYPE_OPTIONS.get(fn, {})).type))
            r = result['error'] if isinstance(result, dict) else result
            if r not in names:
                names.append(r)
            row.append(names.index(r))
        table[fn] = row
    schema = pa.schema([(str(i), t) for i, t in enumerate(TYPES)])
    return {'schema': stream(schema.empty_table())[1], 'results': names,
            'options': TYPE_OPTIONS, 'functions': table}


CASES = []
INPUTS = []


def plain(value):
    """JSON form of a Python value; bytes become {"hex": ...}."""
    if isinstance(value, bytes):
        return {'hex': value.hex()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    if isinstance(value, dict):
        return {k: plain(v) for k, v in value.items()}
    return value


def input_index(value):
    encoded = stream(value)
    if encoded not in INPUTS:
        INPUTS.append(encoded)
    return INPUTS.index(encoded)


def case(name, fn, args, options=None):
    options = options or {}
    result = attempt(lambda: call(fn, args, options))
    if not isinstance(result, dict):
        try:
            value = result.as_py() if isinstance(result, pa.Scalar) else result.to_pylist()
        except UnicodeDecodeError:
            return  # PyArrow made invalid UTF-8 (a match inside a character).
        expected = {'type': str(result.type), 'value': plain(value),
                    'kind': 'scalar' if isinstance(result, pa.Scalar) else 'array'}
        if isinstance(result, pa.ChunkedArray):
            expected['chunks'] = [len(c) for c in result.chunks]
        result = expected
    CASES.append({'id': f'{fn}.{name}', 'fn': fn, 'options': options,
                  'args': [input_index(a) for a in args], 'expected': result})


A = pa.array

WORDS = ['', 'a', 'Hello World', 'hELLO wORLD', None, 'éÉ', 'ǅungla ǆ', 'straße',
         'ΣΑΣ σας', '\U0001F600x', '  \t pad \u3000\n', '123', '١٢٣', '½Ⅻ', 'İı',
         'ﬁ', 'e\u0301', '한국어', 'A1b2', 'x-y_z', 'aBc DeF', "it's ok", 'ǈ'
         'Ǉ', 'ÀÉÎ õü', '\x00\x7f', 'ᾳ', '+12', '-é']
RNG = random.Random(26)
POOL = 'aZ09 \t_-.éÉǅǆßẞΣσςİıﬁ½١\u3000\u0301\u00a0\U0001F600Ⅻⅻ한\x0b\x1c'


def random_words(n, alphabet=POOL, longest=6):
    return [''.join(RNG.choice(alphabet) for _ in range(RNG.randint(0, longest))) for _ in range(n)]


def sampled_codepoints():
    cps = list(range(0, 0x300)) + list(range(0x300, 0x110000, 997))
    return [chr(c) for c in cps if not 0xD800 <= c < 0xE000]


NO_OPTIONS = [f for f in FUNCTIONS if f not in TYPE_OPTIONS and not f.startswith('binary_')
              and not f.endswith('split_whitespace')]


def value_cases():
    words = A(WORDS)
    randoms = A(random_words(200))
    ascii_randoms = A(random_words(200, 'aZ09 \t_-.AbCyY\x0b\x1c!~', 5))
    codepoints = A(sampled_codepoints())
    for fn in NO_OPTIONS:
        case('words', fn, [words])
        case('random', fn, [randoms])
        case('asciiRandom', fn, [ascii_randoms])
        if fn.startswith('utf8_'):
            case('codepoints', fn, [codepoints])
        case('large', fn, [A(WORDS[:12], pa.large_string())])
        case('slice', fn, [words[3:9]])
        case('chunked', fn, [pa.chunked_array([words[:3], words[:0], words[3:]])])
        case('scalar', fn, [pa.scalar('Ab é')])
        case('nullScalar', fn, [pa.scalar(None, pa.string())])
        case('empty', fn, [A([], pa.string())])
        case('binary', fn, [A([b'ab'])])
    # No invalid UTF-8 cases: Dart arrays cannot hold it.

    raw = A([b'ab\x00', None, b'', b'\xff\xfe', b'hello'])
    for t in (pa.binary(), pa.large_binary()):
        case(str(t), 'binary_reverse', [raw.cast(t)])
        case(str(t), 'binary_length', [raw.cast(t)])
    fixed = A([b'abc', None, b'\x00\xff\x10'], pa.binary(3))
    case('fixed', 'binary_length', [fixed])
    for fn in ('utf8_length', 'binary_length'):
        case('words', fn, [words])
        case('large', fn, [A(WORDS, pa.large_string())])

    for form in ('NFC', 'NFD', 'NFKC', 'NFKD', 'nfc', 'bogus'):
        case(form, 'utf8_normalize', [words], {'form': form})
        case(f'{form}.random', 'utf8_normalize', [randoms], {'form': form})
        case(f'{form}.codepoints', 'utf8_normalize', [codepoints], {'form': form})
    marks = A(['a\u0328\u0301', 'a\u0301\u0328', '\u1100\u1161\u11a8', 'ᄀ각', 'Å', 'ḱ\u0323',
               '\u0f73', 'ﷺ', '\u0344', 'e\u0301\u0301', '\u0301e'])
    for form in ('NFC', 'NFD', 'NFKC', 'NFKD'):
        case(f'{form}.marks', 'utf8_normalize', [marks], {'form': form})

    for p in ('ascii', 'utf8'):
        for side in ('', 'l', 'r'):
            for chars in ('a', ' é', '', 'xyz'):
                case(f'{chars!r}', f'{p}_{side}trim', [A(['aaxaa', 'ééaé é', '', None, ' xa '])],
                     {'characters': chars})
            case('words', f'{p}_{side}trim_whitespace', [words])
            case('random', f'{p}_{side}trim_whitespace', [randoms])
        for side in ('center', 'lpad', 'rpad'):
            fn = f'{p}_{side}'
            for width in (0, 3, 6):
                for padding in (' ', '*', 'é', 'ab', ''):
                    case(f'{width}.{padding!r}', fn, [A(['', 'a', 'ab', 'abcdefg', None, 'éé'])],
                         {'width': width, 'padding': padding})
            case('right', fn, [A(['a', 'ab', 'abc'])],
                 {'width': 6, 'padding': '-', 'lean_left_on_odd_padding': False})
            case('negative', fn, [A(['a'])], {'width': -3})
            case('large', fn, [A(['a', None], pa.large_string())], {'width': 3})
        case('words', f'{p}_split_whitespace', [words])
        case('random', f'{p}_split_whitespace', [randoms])
        for splits in (None, 0, 1, 2, -1):
            for reverse in (False, True):
                case(f'{splits}.{reverse}', f'{p}_split_whitespace',
                     [A(['  a b\u3000 c\x0b d ', 'x', '', None, ' ', 'a  b'])],
                     {'max_splits': splits, 'reverse': reverse})
        case('large', f'{p}_split_whitespace', [A(['a b', None], pa.large_string())])
        case('chunked', f'{p}_split_whitespace', [pa.chunked_array([['a b'], ['c']])])
    for width in (-1, 0, 3, 5):
        for padding in ('0', 'é', 'ab'):
            case(f'{width}.{padding}', 'utf8_zero_fill',
                 [A(['-1', '+12', '1', 'abc', '-', '', None, 'é', '--5', '123456'])],
                 {'width': width, 'padding': padding})

    starts = (0, 1, -1, -2, 10)
    stops = (None, 0, 2, -1, -10)
    steps = (1, 2, -1, -2, 0)
    slice_words = A(['', 'a', 'héllo', 'ab😀cd', None, 'éèê'])
    slice_bytes = A([b'', b'a', b'hello', b'\x00\xff\x01', None])
    slice_fixed = A([b'abcd', None, b'\x01\x02\x03\x04'], pa.binary(4))
    for start in starts:
        for stop in stops:
            for step in steps:
                options = {'start': start, 'stop': stop, 'step': step}
                case(f'{start}.{stop}.{step}', 'utf8_slice_codeunits', [slice_words], options)
                # PyArrow 26 dies of SIGFPE on binary_slice(-1, None, -1).
                if (start, stop, step) != (-1, None, -1):
                    case(f'{start}.{stop}.{step}', 'binary_slice', [slice_bytes], options)
                if step in (1, -1, 2, 0):
                    case(f'fixed.{start}.{stop}.{step}', 'binary_slice', [slice_fixed], options)
            for replacement in ('', 'XY', 'é'):
                options = {'start': start, 'stop': stop if stop is not None else 100,
                           'replacement': replacement}
                name = f'{start}.{stop}.{replacement!r}'
                case(name, 'utf8_replace_slice', [slice_words], options)
                case(name, 'binary_replace_slice', [slice_bytes], options)
                case(f'fixed.{name}', 'binary_replace_slice', [slice_fixed], options)
                case(f'string.{name}', 'binary_replace_slice', [slice_words], options)
    case('large', 'utf8_slice_codeunits', [slice_words.cast(pa.large_string())], {'start': 1})
    case('large', 'binary_slice', [slice_bytes.cast(pa.large_binary())], {'start': 1})

    hay = ['', 'a', 'aaa', 'abcabc', 'ABCabc', None, 'éaÉa', 'x\ny', 'a.b*c', 'ſK k', 'ǅǆǄ',
           'baNANa', '\U0001F600a\U0001F600']
    patterns = ['', 'a', 'aa', 'abc', 'Ab', 'é', 'É', '.', '\n', 'ǆ', 's', 'k', 'na',
                '\U0001F600']
    for t in (pa.string(), pa.large_string(), pa.binary(), pa.large_binary()):
        x = A([None if h is None else (h.encode() if t in (pa.binary(), pa.large_binary()) else h)
               for h in hay], t)
        for fn in ('match_substring', 'starts_with', 'ends_with', 'find_substring', 'count_substring'):
            for pattern in patterns:
                for ignore in (False, True):
                    case(f'{t}.{pattern!r}.{ignore}', fn, [x], {'pattern': pattern, 'ignore_case': ignore})
    fixed_hay = A([b'abab', None, b'\xffa\x00a', b'aaaa'], pa.binary(4))
    for fn in ('find_substring', 'count_substring', 'find_substring_regex', 'count_substring_regex',
               'match_substring'):
        case('fixed', fn, [fixed_hay], {'pattern': 'a'})
    regexes = [
        'a+', 'a*', '', '^a', 'a$', '(?i)abc', '(?i:a)b', 'a.c', '(?s)x.y', 'x.y', '\\d+',
        '\\w+', '\\s', '\\pL+', '\\p{Greek}', '\\PL', '[[:upper:]]+', '[^a]+', '\\Qa.b\\E',
        '\\Aa', 'c\\z', '(?m)^y', '(?m)x$', 'b|ab', 'a{2}', 'a{1,2}?', '(?U)a+', '\\bb',
        '\\Bb', '\\x{e9}', '\\xe9', '\\141', '\\0', '[\\d\\s]', '[a-c]+', '[^\\x00-\\x7f]',
        '\\.', '\\-', '\\#', '[]a]', '(?i)é', '(?i)ǅ', 'ſ', '(?i)s', '(?i)k', '\\p{Lu}',
        '\\pN', '[\\p{Lu}\\d]', '\\p{^L}', '.', '\\n', '(a)(b)?', '(?P<x>a)', '😀',
        # errors
        '(a', 'a)', '(a)\\1', 'a(?=b)', 'a(?!b)', '(?<=a)b', '(?<!a)b', '*a', 'a**', 'a{1001}',
        '[a', '\\8', '(?P<n>a)(?P<n>b)', '\\Z', '(?P=n)', '\\p{Bogus}', '[z-a]', '\\q', 'a++',
        '(?#c)', '(?<n>a)',
    ]
    for t in (pa.string(), pa.binary()):
        x = A([None if h is None else (h.encode() if t == pa.binary() else h) for h in hay], t)
        for pattern in regexes:
            for fn in ('match_substring_regex', 'find_substring_regex', 'count_substring_regex'):
                case(f'{t}.{pattern!r}', fn, [x], {'pattern': pattern})
            case(f'{t}.{pattern!r}.ic', 'match_substring_regex', [x],
                 {'pattern': pattern, 'ignore_case': True})
            case(f'{t}.{pattern!r}', 'replace_substring_regex', [x],
                 {'pattern': pattern, 'replacement': '<\\0>'})
            case(f'{t}.{pattern!r}.max1', 'replace_substring_regex', [x],
                 {'pattern': pattern, 'replacement': '-', 'max_replacements': 1})
            # PyArrow loops forever when the regex matches the empty string.
            if _valid(pattern) and not pc.match_substring_regex(A(['']), pattern)[0].as_py():
                case(f'{t}.{pattern!r}', 'split_pattern_regex', [x], {'pattern': pattern})
    for pattern in ('a', '(?P<l>[a-z])(?P<u>[A-Z])?', '(?P<l>é)', '(?P<x>a)|(?P<y>b)', '(?P<s>\\s*)',
                    '(?P<z>(?P<w>a)+)', 'a+', '(a)', '(?P<l>[a-z]', '(?P<a>a)(?:b)'):
        for t in (pa.string(), pa.large_string(), pa.binary(), pa.large_binary()):
            x = A(['aB', 'é', 'xyz', None, '', 'ab', 'BÉé'], pa.string()).cast(t)
            case(f'{t}.{pattern!r}', 'extract_regex', [x], {'pattern': pattern})
            case(f'{t}.{pattern!r}', 'extract_regex_span', [x], {'pattern': pattern})
    for pattern in ('a%', '%a', '%a%', 'a_c', '_', '%', 'a\\%', 'a\\_c', 'a\\\\', 'a\\', '%é%', 'a',
                    '%.%', '%\\x%', 'A%', '__', '%(%', '%[%', 'x%y'):
        for ignore in (False, True):
            for t in (pa.string(), pa.binary()):
                x = A(['a', 'abc', 'a%', 'a_c', 'a\\', 'aé', 'Abc', 'éa', '', None, 'x\ny', 'a(', 'é',
                       '.', '[']).cast(t)
                case(f'{t}.{pattern!r}.{ignore}', 'match_like', [x],
                     {'pattern': pattern, 'ignore_case': ignore})

    rep_words = A(['aaa', 'a-b-c', 'abxd', 'ébé', '', None, 'banana'])
    for t in (pa.string(), pa.large_string(), pa.binary(), pa.large_binary()):
        x = rep_words.cast(t)
        for pattern, replacement in (('a', 'X'), ('an', ''), ('é', 'E'), ('ana', '<>'), ('zz', 'Y')):
            for limit in (None, -1, 0, 1, 2):
                case(f'{t}.{pattern}.{limit}', 'replace_substring', [x],
                     {'pattern': pattern, 'replacement': replacement, 'max_replacements': limit})
        for pattern, replacement in (('a', 'X'), ('(a)(n)?', '[\\2\\1]'), ('x*', '-'), ('^a', 'X'),
                                     ('\\b', '|'), ('.?', '-'), ('[^a]*', '-'), ('(b)', '\\\\'),
                                     ('a', '\\q'), ('a', 'x\\'), ('(a)', '\\2'), ('$', '!')):
            for limit in (None, 0, 1, 2):
                case(f'{t}.{pattern}.{replacement}.{limit}', 'replace_substring_regex', [x],
                     {'pattern': pattern, 'replacement': replacement, 'max_replacements': limit})
        for pattern in ('-', 'a', 'an', 'é', 'zz', ''):
            for splits in (None, 0, 1, 2, -1):
                for reverse in (False, True):
                    case(f'{t}.{pattern}.{splits}.{reverse}', 'split_pattern', [x],
                         {'pattern': pattern, 'max_splits': splits, 'reverse': reverse})
        for pattern in ('-', 'a', 'a+', '[-x]', '^a', 'é|b', '\\b-'):
            for splits in (None, 1):
                case(f'{t}.{pattern}.{splits}', 'split_pattern_regex', [x],
                     {'pattern': pattern, 'max_splits': splits})
        case(f'{t}.reverse', 'split_pattern_regex', [x], {'pattern': 'a', 'reverse': True})
    case('chunked', 'split_pattern', [pa.chunked_array([['a-b'], [], ['c']])], {'pattern': '-'})
    case('scalar', 'split_pattern', [pa.scalar('a-b')], {'pattern': '-'})
    case('scalar', 'replace_substring', [pa.scalar('a-b')], {'pattern': '-', 'replacement': '+'})
    case('scalar', 'extract_regex', [pa.scalar('a-b')], {'pattern': '(?P<x>-)'})
    case('chunked', 'extract_regex_span', [pa.chunked_array([['a-b'], ['-']])], {'pattern': '(?P<x>-)'})

    for t in (pa.string(), pa.large_string(), pa.binary(), pa.large_binary()):
        x = A(['ab', None, '', 'é'], pa.string()).cast(t)
        for count in (0, 1, 3, -1):
            case(f'{t}.{count}', 'binary_repeat', [x, pa.scalar(count)])
        case(f'{t}.array', 'binary_repeat', [x, A([2, 1, None, 0], pa.int8())])
        case(f'{t}.uint', 'binary_repeat', [x, A([2, 1, 1, 3], pa.uint64())])
        case(f'{t}.negative', 'binary_repeat', [x, A([1, None, 1, -1], pa.int32())])
        lists = A([['a', 'b'], None, [], ['x', None], ['é'], ['', '']],
                  pa.list_(pa.string())).cast(pa.list_(t))
        case(f'{t}.scalar', 'binary_join', [lists, pa.scalar('-').cast(t)])
        case(f'{t}.array', 'binary_join', [lists, A(['-', '+', None, '*', ', ', 'é'], t)])
        case(f'{t}.large', 'binary_join', [lists.cast(pa.large_list(t)), pa.scalar('-').cast(t)])
        case(f'{t}.slice', 'binary_join', [lists[1:4], pa.scalar('-').cast(t)])
        a = A(['a', None, 'c', None, ''], pa.string()).cast(t)
        b = A(['x', 'y', None, None, 'é'], pa.string()).cast(t)
        sep = A(['-', '+', '*', '/', None], pa.string()).cast(t)
        for handling in ('emit_null', 'skip', 'replace', 'bogus'):
            case(f'{t}.{handling}', 'binary_join_element_wise', [a, b, sep],
                 {'null_handling': handling, 'null_replacement': '?'})
            case(f'{t}.{handling}.scalarSep', 'binary_join_element_wise', [a, b, pa.scalar('|').cast(t)],
                 {'null_handling': handling})
        case(f'{t}.sepOnly', 'binary_join_element_wise', [sep])
        case(f'{t}.one', 'binary_join_element_wise', [a, sep])
    case('dictionary', 'binary_repeat', [A(['a', None, 'a']).dictionary_encode(), pa.scalar(2)])
    case('float', 'binary_repeat', [A(['a']), pa.scalar(2.0)])
    case('mixed', 'binary_join_element_wise', [A(['a']), A(['b'], pa.large_string()), pa.scalar('-')])
    case('mixed', 'binary_join', [A([['a']], pa.list_(pa.large_string())), pa.scalar('-')])
    case('listView', 'binary_join', [A([['a', 'b']], pa.list_view(pa.string())), pa.scalar('-')])
    case('scalars', 'binary_join_element_wise', [pa.scalar('a'), pa.scalar('b'), pa.scalar('-')])
    case('chunked', 'binary_repeat', [pa.chunked_array([['a'], ['b', None]]), pa.scalar(2)])


def _valid(pattern):
    try:
        pc.match_substring_regex(A(['']), pattern)
        return True
    except Exception:
        return False


def main():
    value_cases()
    document = {'types': type_table(), 'cases': CASES}
    rows = ',\n'.join(json.dumps(c, ensure_ascii=False) for c in CASES)
    inputs = ',\n'.join(json.dumps(i) for i in INPUTS)
    OUT.write_text('{\n"types": ' + json.dumps(document['types']) + ',\n"inputs": [\n' + inputs
                   + '\n],\n"cases": [\n' + rows + '\n]\n}\n')
    print(f'{OUT}: {len(CASES)} cases, {len(FUNCTIONS)} functions, {len(TYPES)} types')


if __name__ == '__main__':
    main()
