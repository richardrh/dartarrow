part of 'core.dart';

// The ORC file format's metadata: protobuf messages of orc_proto.proto from
// https://github.com/apache/orc, decoded and encoded by hand, and the
// compressed streams they describe. Fields are addressed by their numbers.

/// Runs [body], reporting out-of-range reads caused by corrupt input as
/// [FormatException].
T _orcGuard<T>(T Function() body) {
  try {
    return body();
  } on ArrowInvalid {
    rethrow;
  } on ArrowTypeError {
    rethrow;
  } on ArgumentError catch (error) {
    throw FormatException('Corrupt ORC data: ${error.message ?? error}');
  } on StateError catch (error) {
    throw FormatException('Corrupt ORC data: ${error.message}');
  }
}

// ------------------------------------------------------------ protobuf --

/// A decoded protobuf message: every value of each field number, as an
/// [int] (varint and fixed) or a `Uint8List` (length-delimited).
final class _OrcMessage {
  _OrcMessage(Uint8List bytes, [int depth = 0]) : _depth = depth {
    if (depth > 64) throw const FormatException('ORC metadata nests too deep');
    final reader = _OrcBytes(bytes);
    while (reader.position < bytes.length) {
      final key = reader.varint();
      final value = switch (key & 7) {
        0 => reader.varint(),
        1 => reader.fixed(8),
        2 => reader.take(reader.size(reader.varint())),
        5 => reader.fixed(4),
        _ => throw FormatException('Invalid protobuf wire type ${key & 7}'),
      };
      (_fields[key >>> 3] ??= []).add(value);
    }
  }

  final int _depth;
  final _fields = <int, List<Object>>{};

  T? _last<T extends Object>(int id) {
    final values = _fields[id];
    if (values == null) return null;
    final value = values.last;
    if (value is T) return value;
    throw FormatException('ORC metadata field $id has the wrong type');
  }

  int? uint(int id) => _last<int>(id);
  int? sint(int id) => switch (uint(id)) {
    final v? => (v >>> 1) ^ -(v & 1),
    null => null,
  };
  Uint8List? bytes(int id) => _last<Uint8List>(id);
  String? text(int id) => switch (bytes(id)) {
    final b? => utf8.decode(b, allowMalformed: true),
    null => null,
  };
  double? float64(int id) => switch (uint(id)) {
    final v? => (ByteData(8)..setInt64(0, v)).getFloat64(0),
    null => null,
  };
  _OrcMessage? message(int id) => switch (bytes(id)) {
    final b? => _OrcMessage(b, _depth + 1),
    null => null,
  };
  List<_OrcMessage> messages(int id) => [
    for (final value in _fields[id] ?? const <Object>[])
      value is Uint8List
          ? _OrcMessage(value, _depth + 1)
          : throw FormatException('ORC metadata field $id has the wrong type'),
  ];
  List<String> texts(int id) => [
    for (final value in _fields[id] ?? const <Object>[])
      value is Uint8List
          ? utf8.decode(value, allowMalformed: true)
          : throw FormatException('ORC metadata field $id has the wrong type'),
  ];

  /// Repeated varints, packed or not.
  List<int> uints(int id) {
    final out = <int>[];
    for (final value in _fields[id] ?? const <Object>[]) {
      if (value is int) {
        out.add(value);
      } else {
        final reader = _OrcBytes(value as Uint8List);
        while (reader.position < value.length) {
          out.add(reader.varint());
        }
      }
    }
    return out;
  }
}

/// Builds a protobuf message.
final class _OrcProto {
  final _out = BytesBuilder(copy: false);

  void _varint(int value) {
    while (value & ~0x7f != 0) {
      _out.addByte((value & 0x7f) | 0x80);
      value >>>= 7;
    }
    _out.addByte(value);
  }

  void uint(int id, int? value) {
    if (value == null) return;
    _varint(id << 3);
    _varint(value);
  }

  void sint(int id, int? value) =>
      uint(id, value == null ? null : (value << 1) ^ (value >> 63));

  void float64(int id, double? value) {
    if (value == null) return;
    _varint(id << 3 | 1);
    _out.add(
      Uint8List(8)..buffer.asByteData().setFloat64(0, value, Endian.little),
    );
  }

  void bytes(int id, List<int>? value) {
    if (value == null) return;
    _varint(id << 3 | 2);
    _varint(value.length);
    _out.add(value);
  }

  void text(int id, String? value) =>
      bytes(id, value == null ? null : utf8.encode(value));

  void message(int id, _OrcProto? value) => bytes(id, value?.toBytes());

  void packed(int id, List<int> values) {
    if (values.isEmpty) return;
    final inner = _OrcProto();
    values.forEach(inner._varint);
    bytes(id, inner.toBytes());
  }

  Uint8List toBytes() => _out.toBytes();
}

/// A cursor over bytes; reading past the end is a [FormatException].
final class _OrcBytes {
  _OrcBytes(this.bytes);
  final Uint8List bytes;
  int position = 0;

  int byte() {
    if (position >= bytes.length) {
      throw const FormatException('Truncated ORC data');
    }
    return bytes[position++];
  }

  int varint() {
    var result = 0;
    for (var shift = 0; shift < 70; shift += 7) {
      final b = byte();
      if (shift < 64) result |= (b & 0x7f) << shift;
      if (b < 0x80) return result;
    }
    throw const FormatException('Invalid varint in ORC data');
  }

  int size(int size) {
    if (size < 0 || size > bytes.length - position) {
      throw FormatException('Invalid size $size in ORC data');
    }
    return size;
  }

  Uint8List take(int length) =>
      Uint8List.sublistView(bytes, position, position += size(length));

  int fixed(int width) {
    final view = take(width);
    var value = 0;
    for (var i = width - 1; i >= 0; i--) {
      value = value << 8 | view[i];
    }
    return value;
  }
}

// -------------------------------------------------------- compression --

const _orcCompressions = [
  'UNCOMPRESSED',
  'ZLIB',
  'SNAPPY',
  'LZO',
  'LZ4',
  'ZSTD',
  'BROTLI',
];

libcompress.CompressionCodec _orcCodec(int kind, {int? maxSize, int? level}) =>
    switch (kind) {
      1 =>
        level == null
            ? libcompress.DeflateCodec(maxSize: maxSize)
            : libcompress.DeflateCodec(level: level),
      2 => libcompress.SnappyCodec(maxSize: maxSize),
      4 => libcompress.Lz4Codec(
        format: libcompress.Lz4Format.raw,
        maxSize: maxSize,
      ),
      5 =>
        level == null
            ? libcompress.ZstdCodec(maxSize: maxSize)
            : libcompress.ZstdCodec(level: level),
      3 || 6 => throw ArrowNotImplementedError(
        '${_orcCompressions[kind]} compression is not supported for ORC',
      ),
      _ => throw FormatException('Unknown ORC compression kind $kind'),
    };

/// The bytes of an ORC stream compressed with [kind] in chunks of at most
/// [blockSize] bytes, each behind a 3-byte header.
Uint8List _orcDecompress(int kind, int blockSize, Uint8List bytes) {
  if (kind == 0) return bytes;
  final codec = _orcCodec(kind, maxSize: blockSize);
  final out = BytesBuilder(copy: false);
  var position = 0;
  while (position < bytes.length) {
    if (bytes.length - position < 3) {
      throw const FormatException('Truncated ORC compression header');
    }
    final header =
        bytes[position] | bytes[position + 1] << 8 | bytes[position + 2] << 16;
    position += 3;
    final length = header >> 1;
    if (length > bytes.length - position) {
      throw const FormatException('ORC compressed chunk past its stream');
    }
    final chunk = Uint8List.sublistView(bytes, position, position += length);
    if (header & 1 == 1) {
      out.add(chunk);
    } else {
      try {
        out.add(codec.decompress(chunk));
      } on FormatException {
        rethrow;
      } on Exception catch (error) {
        throw FormatException('Corrupt ORC compressed chunk: $error');
      }
    }
  }
  return out.toBytes();
}

// ---------------------------------------------------------------- tail --

const _orcWriterIds = [
  'ORC_JAVA',
  'ORC_CPP',
  'PRESTO',
  'SCRITCHLEY_GO',
  'TRINO',
  'CUDF',
];
const _orcWriterNames = [
  'ORC Java',
  'ORC C++',
  'Presto',
  'Scritchley Go',
  'Trino',
  'CUDF',
];
const _orcWriterVersions = [
  'ORIGINAL',
  'HIVE_8732',
  'HIVE_4243',
  'HIVE_12055',
  'HIVE_13083',
  'ORC_101',
  'ORC_135',
  'ORC_517',
  'ORC_203',
  'ORC_14',
];

/// An ORC type: one column of the flattened type tree.
final class _OrcType {
  _OrcType(_OrcMessage m)
    : kind = m.uint(1) ?? 0,
      subtypes = m.uints(2),
      names = m.texts(3),
      maximumLength = m.uint(4) ?? 0,
      precision = m.uint(5) ?? 0,
      scale = m.uint(6) ?? 0,
      attributes = {
        for (final pair in m.messages(7))
          pair.text(1) ?? '': pair.text(2) ?? '',
      };
  final int kind;
  final List<int> subtypes;
  final List<String> names;
  final int maximumLength;
  final int precision;
  final int scale;
  final Map<String, String> attributes;
}

const _orcBoolean = 0;
const _orcByte = 1;
const _orcShort = 2;
const _orcInt = 3;
const _orcLong = 4;
const _orcFloat = 5;
const _orcDouble = 6;
const _orcString = 7;
const _orcBinary = 8;
const _orcTimestamp = 9;
const _orcList = 10;
const _orcMap = 11;
const _orcStruct = 12;
const _orcUnion = 13;
const _orcDecimal = 14;
const _orcDate = 15;
const _orcVarchar = 16;
const _orcChar = 17;
const _orcInstant = 18;

/// A stripe of the footer.
typedef _OrcStripeInfo = ({
  int offset,
  int indexLength,
  int dataLength,
  int footerLength,
  int rows,
});

/// The postscript, footer and stripe statistics of an ORC file.
final class _OrcTail {
  _OrcTail._(
    this.fileLength,
    this.postscriptLength,
    this.postscript,
    this.footerLength,
    this.footer,
    this.metadataLength,
  ) : compression = postscript.uint(2) ?? 0,
      blockSize = postscript.uint(3) ?? 256 * 1024,
      types = [for (final t in footer.messages(4)) _OrcType(t)],
      stripes = [
        for (final s in footer.messages(3))
          (
            offset: s.uint(1) ?? 0,
            indexLength: s.uint(2) ?? 0,
            dataLength: s.uint(3) ?? 0,
            footerLength: s.uint(4) ?? 0,
            rows: s.uint(5) ?? 0,
          ),
      ] {
    _checkTypes();
  }

  static _OrcTail read(_PqSource source) {
    final length = source.length;
    if (length <= 3) throw const FormatException('File size too small');
    final last = source.read(length - 1, 1)[0];
    if (last == 0 || last + 1 > length) {
      throw FormatException('Invalid ORC postscript length: $last');
    }
    final postscriptBytes = source.read(length - 1 - last, last);
    final magic = postscriptBytes.length >= 3
        ? Uint8List.sublistView(postscriptBytes, last - 3)
        : Uint8List(0);
    if (!_listEquals(magic, const [79, 82, 67]) &&
        !_listEquals(source.read(0, 3), const [79, 82, 67])) {
      throw const FormatException('Not an ORC file');
    }
    final postscript = _OrcMessage(postscriptBytes);
    final footerLength = postscript.uint(1) ?? 0;
    final metadataLength = postscript.uint(5) ?? 0;
    final compression = postscript.uint(2) ?? 0;
    final blockSize = postscript.uint(3) ?? 256 * 1024;
    if (footerLength + metadataLength + last + 1 > length) {
      throw const FormatException('Invalid ORC footer length');
    }
    final footerStart = length - 1 - last - footerLength;
    final footer = _OrcMessage(
      _orcDecompress(
        compression,
        blockSize,
        source.read(footerStart, footerLength),
      ),
    );
    final tail = _OrcTail._(
      length,
      last,
      postscript,
      footerLength,
      footer,
      metadataLength,
    );
    tail._metadataBytes = () => _OrcMessage(
      _orcDecompress(
        compression,
        blockSize,
        source.read(footerStart - metadataLength, metadataLength),
      ),
    );
    return tail;
  }

  final int fileLength;
  final int postscriptLength;
  final _OrcMessage postscript;
  final int footerLength;
  final _OrcMessage footer;
  final int metadataLength;
  final int compression;
  final int blockSize;
  final List<_OrcType> types;
  final List<_OrcStripeInfo> stripes;
  late final _OrcMessage Function() _metadataBytes;
  late final List<_OrcMessage> stripeStatistics = metadataLength == 0
      ? const []
      : _metadataBytes().messages(1);

  /// Parent of each type, -1 for the root.
  late final List<int> parents;

  void _checkTypes() {
    parents = List.filled(types.length, -2);
    if (types.isEmpty) return;
    parents[0] = -1;
    for (var id = 0; id < types.length; id++) {
      final type = types[id];
      if (parents[id] == -2) {
        throw const FormatException('ORC type tree is not connected');
      }
      final arity = switch (type.kind) {
        _orcList => 1,
        _orcMap => 2,
        _orcStruct || _orcUnion => null,
        _ => 0,
      };
      if (arity != null && type.subtypes.length != arity ||
          type.kind == _orcStruct &&
              type.names.length != type.subtypes.length ||
          type.kind == _orcUnion && type.subtypes.length > 127 ||
          type.kind > _orcInstant) {
        throw FormatException('Invalid ORC type ${type.kind} of column $id');
      }
      for (final child in type.subtypes) {
        if (child <= id || child >= types.length || parents[child] != -2) {
          throw const FormatException('Invalid ORC type tree');
        }
        parents[child] = id;
      }
    }
  }

  int get rows => footer.uint(6) ?? 0;

  List<int> get version => postscript.uints(4);
}
