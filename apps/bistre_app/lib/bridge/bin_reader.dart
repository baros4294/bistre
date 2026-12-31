import 'dart:convert' show utf8;
import 'dart:typed_data';

const int _kMaxBinaryArrayItems = 1000000;

/// Bounds-checked little-endian binary reader matching Rust `bistre_protocol`
/// `BinWriter` frames. Avoids intermediate `Map<String, Object?>` allocations.
final class BinReader {
  BinReader(this._bytes) : _data = ByteData.sublistView(_bytes);

  final Uint8List _bytes;
  final ByteData _data;
  int _offset = 0;

  void _require(int count) {
    if (count < 0 || _offset + count > _bytes.length) {
      throw const FormatException('binary_frame_truncated');
    }
  }

  void expectVersion(int expected) {
    if (readU8() != expected) {
      throw const FormatException('binary_frame_version');
    }
  }

  int readU8() {
    _require(1);
    return _bytes[_offset++];
  }

  bool readBool() => switch (readU8()) {
    0 => false,
    1 => true,
    _ => throw const FormatException('binary_bool_tag'),
  };

  int readU32() {
    _require(4);
    final v = _data.getUint32(_offset, Endian.little);
    _offset += 4;
    return v;
  }

  int readI32() {
    _require(4);
    final v = _data.getInt32(_offset, Endian.little);
    _offset += 4;
    return v;
  }

  int? readOptI32() => switch (readU8()) {
    0 => null,
    1 => readI32(),
    _ => throw const FormatException('binary_opt_i32_tag'),
  };

  bool? readOptBool() => switch (readU8()) {
    0 => null,
    1 => false,
    2 => true,
    _ => throw const FormatException('binary_opt_bool_tag'),
  };

  int? readOptU32() => switch (readU8()) {
    0 => null,
    1 => readU32(),
    _ => throw const FormatException('binary_opt_u32_tag'),
  };

  int readU64() {
    _require(8);
    final v = _data.getUint64(_offset, Endian.little);
    _offset += 8;
    return v;
  }

  int? readOptU64() => switch (readU8()) {
    0 => null,
    1 => readU64(),
    _ => throw const FormatException('binary_opt_u64_tag'),
  };

  int readI64() {
    _require(8);
    final v = _data.getInt64(_offset, Endian.little);
    _offset += 8;
    return v;
  }

  int? readOptI64() => switch (readU8()) {
    0 => null,
    1 => readI64(),
    _ => throw const FormatException('binary_opt_i64_tag'),
  };

  T? readOpt<T>(T Function(BinReader) read) => switch (readU8()) {
    0 => null,
    1 => read(this),
    _ => throw const FormatException('binary_opt_tag'),
  };

  List<T> readList<T>(T Function(BinReader) read) {
    final n = readLen();
    if (n == 0) return List<T>.empty();
    return List<T>.generate(n, (_) => read(this), growable: false);
  }

  int readLen() {
    final n = readU32();
    if (n > _kMaxBinaryArrayItems) {
      throw const FormatException('binary_array_len');
    }
    return n;
  }

  Uint8List readBytes() {
    final len = readU32();
    _require(len);
    final start = _offset;
    _offset += len;
    return Uint8List.sublistView(_bytes, start, _offset);
  }

  /// Reads a length-prefixed byte slice into an owned [Uint8List] copy so
  /// callers that retain the slice do not pin the parent buffer.
  Uint8List readBytesCopy() {
    final len = readU32();
    _require(len);
    final start = _offset;
    _offset += len;
    return len == 0 ? Uint8List(0) : _bytes.sublist(start, _offset);
  }

  String readString() {
    final len = readU32();
    _require(len);
    final start = _offset;
    _offset += len;
    if (len == 0) return '';
    return utf8.decode(Uint8List.sublistView(_bytes, start, _offset));
  }

  String? readOptString() => switch (readU8()) {
    0 => null,
    1 => readString(),
    _ => throw const FormatException('binary_opt_str_tag'),
  };

  List<String> readStrings() {
    final n = readLen();
    if (n == 0) return const <String>[];
    return List<String>.generate(n, (_) => readString(), growable: false);
  }

  Map<String, String> readStringMap() {
    final n = readLen();
    if (n == 0) return const <String, String>{};
    return <String, String>{
      for (var i = 0; i < n; i++) readString(): readString(),
    };
  }

  T readTag<T>(List<T> values, String errorTag) {
    final tag = readU8();
    if (tag >= values.length) throw FormatException(errorTag);
    return values[tag];
  }

  T readTagOr<T>(List<T> values, T fallback) {
    final tag = readU8();
    return tag < values.length ? values[tag] : fallback;
  }

  void finish() {
    if (_offset != _bytes.length) {
      throw const FormatException('binary_frame_trailing_bytes');
    }
  }
}

/// Decodes a complete binary frame with [read], asserting no trailing bytes.
T decodeBinFull<T>(
  Uint8List bytes,
  T Function(BinReader) read, {
  int? version,
}) {
  final r = BinReader(bytes);
  if (version != null) r.expectVersion(version);
  final value = read(r);
  r.finish();
  return value;
}

/// Decodes a complete length-prefixed binary list frame using [readItem].
List<T> decodeBinList<T>(Uint8List bytes, T Function(BinReader) readItem) {
  final r = BinReader(bytes);
  final value = r.readList(readItem);
  r.finish();
  return value;
}

/// Little-endian binary writer matching Rust `bistre_protocol` `BinReader`
/// frames. Writes directly into a flat growable byte buffer.
final class BinWriter {
  final BytesBuilder _buf = BytesBuilder();
  final Uint8List _scratch = Uint8List(8);
  late final ByteData _scratchData = ByteData.sublistView(_scratch);
  late final Uint8List _u32View = Uint8List.sublistView(_scratch, 0, 4);

  void writeU8(int v) => _buf.addByte(v & 0xFF);

  void writeBool(bool v) => _buf.addByte(v ? 1 : 0);

  void writeU32(int v) {
    final clamped = v < 0 ? 0 : (v > 0xFFFFFFFF ? 0xFFFFFFFF : v);
    _scratchData.setUint32(0, clamped, Endian.little);
    _buf.add(_u32View);
  }

  void writeOptU32(int? v) {
    if (v == null) {
      writeU8(0);
      return;
    }
    writeU8(1);
    writeU32(v);
  }

  void writeI32(int v) {
    _scratchData.setInt32(0, v, Endian.little);
    _buf.add(_u32View);
  }

  void writeU64(int v) {
    _scratchData.setUint64(0, v < 0 ? 0 : v, Endian.little);
    _buf.add(_scratch);
  }

  void writeI64(int v) {
    _scratchData.setInt64(0, v, Endian.little);
    _buf.add(_scratch);
  }

  void writeOptI64(int? v) {
    if (v == null) {
      writeU8(0);
      return;
    }
    writeU8(1);
    writeI64(v);
  }

  void writeOptBool(bool? v) {
    if (v == null) {
      writeU8(0);
      return;
    }
    writeU8(v ? 2 : 1);
  }

  void writeBytes(Uint8List bytes) {
    writeU32(bytes.length);
    if (bytes.isNotEmpty) {
      _buf.add(bytes);
    }
  }

  void writeString(String s) {
    if (s.isEmpty) {
      writeU32(0);
      return;
    }
    final encoded = utf8.encode(s);
    writeU32(encoded.length);
    _buf.add(encoded);
  }

  void writeOptString(String? s) {
    if (s == null) {
      writeU8(0);
      return;
    }
    writeU8(1);
    writeString(s);
  }

  void writeStrings(List<String> items) {
    writeU32(items.length);
    for (final s in items) {
      writeString(s);
    }
  }

  Uint8List takeBytes() => _buf.takeBytes();
}
