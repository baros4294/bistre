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

  int readLen() {
    final n = readU32();
    if (n > _kMaxBinaryArrayItems) {
      throw const FormatException('binary_array_len');
    }
    return n;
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

  void finish() {
    if (_offset != _bytes.length) {
      throw const FormatException('binary_frame_trailing_bytes');
    }
  }
}
