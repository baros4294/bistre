import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:bistre_app/bridge/history_bin.dart';
import 'package:flutter_test/flutter_test.dart';

final class _BinWriter {
  final BytesBuilder _buf = BytesBuilder(copy: false);

  void u8(int v) => _buf.addByte(v & 0xFF);
  void flag(bool v) => u8(v ? 1 : 0);

  void u32(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    _buf.add(b.buffer.asUint8List());
  }

  void u64(int v) {
    final b = ByteData(8)..setUint64(0, v, Endian.little);
    _buf.add(b.buffer.asUint8List());
  }

  void i64(int v) {
    final b = ByteData(8)..setInt64(0, v, Endian.little);
    _buf.add(b.buffer.asUint8List());
  }

  void str(String s) {
    final bytes = utf8.encode(s);
    u32(bytes.length);
    _buf.add(bytes);
  }

  void optStr(String? s) {
    if (s == null) {
      u8(0);
    } else {
      u8(1);
      str(s);
    }
  }

  void optU32(int? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      u32(v);
    }
  }

  Uint8List takeBytes() => _buf.takeBytes();
}

void main() {
  test('decodeThreadsBin decodes all fields, optionals, and empty list', () {
    final empty = _BinWriter()..u32(0);
    expect(decodeThreadsBin(empty.takeBytes()), isEmpty);

    final w = _BinWriter()
      ..u32(2)
      ..str('t-1')
      ..str('w-1')
      ..str('Plan Thread')
      ..u8(1)
      ..str('rust')
      ..str('a-1')
      ..flag(true)
      ..optStr('n-9')
      ..optStr('p-1')
      ..optStr('test-chat-model')
      ..optStr('Be concise')
      ..optU32(700)
      ..optU32(2048)
      ..optU32(950)
      ..i64(1700000000010)
      ..i64(1700000000020)
      ..str('t-2')
      ..str('w-1')
      ..str('Act Thread')
      ..u8(0)
      ..str('general')
      ..str('default_assistant')
      ..flag(false)
      ..optStr(null)
      ..optStr(null)
      ..optStr(null)
      ..optStr(null)
      ..optU32(null)
      ..optU32(null)
      ..optU32(null)
      ..i64(100)
      ..i64(200);

    final threads = decodeThreadsBin(w.takeBytes());
    expect(threads.length, 2);
    expect(threads[0].id, 't-1');
    expect(threads[0].mode, 'plan');
    expect(threads[0].isPinned, isTrue);
    expect(threads[0].activeHeadNodeId, 'n-9');
    expect(threads[0].modelIdOverride, 'test-chat-model');
    expect(threads[0].temperatureMilli, 700);
    expect(threads[0].maxOutputTokens, 2048);
    expect(threads[0].topPMilli, 950);
    expect(threads[0].updatedAtMs, 1700000000020);
    expect(threads[1].mode, 'act');
    expect(threads[1].hasAnyOverride, isFalse);
    expect(threads[1].createdAtMs, 100);
  });

  test(
    'decodeTreeOutlineBin decodes roles, optional parentId, and empty list',
    () {
      final empty = _BinWriter()..u32(0);
      expect(decodeTreeOutlineBin(empty.takeBytes()), isEmpty);

      final w = _BinWriter()
        ..u32(2)
        ..str('n-1')
        ..optStr(null)
        ..u8(1)
        ..str('Hello preview')
        ..i64(1000)
        ..str('n-2')
        ..optStr('n-1')
        ..u8(2)
        ..str('Reply preview')
        ..i64(2000);

      final nodes = decodeTreeOutlineBin(w.takeBytes());
      expect(nodes.length, 2);
      expect(nodes[0].id, 'n-1');
      expect(nodes[0].parentId, isNull);
      expect(nodes[0].role, 'user');
      expect(nodes[0].preview, 'Hello preview');
      expect(nodes[1].parentId, 'n-1');
      expect(nodes[1].role, 'assistant');
      expect(nodes[1].createdAtMs, 2000);
    },
  );

  test('decodeProjectedNodesBin decodes attachments, chips, and flags', () {
    final empty = _BinWriter()..u32(0);
    expect(decodeProjectedNodesBin(empty.takeBytes()), isEmpty);

    final w = _BinWriter()
      ..u32(1)
      ..str('n-2')
      ..str('t-1')
      ..optStr('n-1')
      ..u8(2)
      ..str('Reply 日本語')
      ..optStr('{"model":"test-chat-model"}')
      ..i64(1700000000099)
      ..u32(1)
      ..str('notes.md')
      ..str('text/markdown')
      ..u64(4096)
      ..str('attachments/ab/notes.md')
      ..u32(1)
      ..u8(0)
      ..str('src/lib.rs')
      ..str('lib.rs')
      ..flag(true)
      ..flag(true)
      ..flag(false);

    final nodes = decodeProjectedNodesBin(w.takeBytes());
    expect(nodes.length, 1);
    final n = nodes.single;
    expect(n.id, 'n-2');
    expect(n.threadId, 't-1');
    expect(n.parentId, 'n-1');
    expect(n.role, 'assistant');
    expect(n.content, 'Reply 日本語');
    expect(n.providerMetaJson, '{"model":"test-chat-model"}');
    expect(n.createdAtMs, 1700000000099);
    expect(n.attachments.length, 1);
    expect(n.attachments.single.name, 'notes.md');
    expect(n.attachments.single.sizeBytes, 4096);
    expect(n.contextChips.length, 1);
    expect(n.contextChips.single.kind, 'file');
    expect(n.contextChips.single.truncated, isTrue);
    expect(n.interrupted, isTrue);
    expect(n.truncated, isFalse);
  });

  test(
    'binary history decoders reject truncated, trailing, and invalid tags',
    () {
      final validOutline =
          (_BinWriter()
                ..u32(1)
                ..str('n-1')
                ..optStr(null)
                ..u8(1)
                ..str('hi')
                ..i64(1))
              .takeBytes();

      final withTrailing = Uint8List.fromList(<int>[...validOutline, 0xFF]);
      final truncated = validOutline.sublist(0, validOutline.length - 1);

      expect(() => decodeTreeOutlineBin(Uint8List(0)), throwsFormatException);
      expect(() => decodeTreeOutlineBin(withTrailing), throwsFormatException);
      expect(() => decodeTreeOutlineBin(truncated), throwsFormatException);

      final badOptTag =
          (_BinWriter()
                ..u32(1)
                ..str('n-1')
                ..u8(2))
              .takeBytes();
      expect(() => decodeTreeOutlineBin(badOptTag), throwsFormatException);

      final badBoolNode =
          (_BinWriter()
                ..u32(1)
                ..str('n-1')
                ..str('t-1')
                ..optStr(null)
                ..u8(1)
                ..str('body')
                ..optStr(null)
                ..i64(1)
                ..u32(0)
                ..u32(0)
                ..u8(2)
                ..u8(0))
              .takeBytes();
      expect(() => decodeProjectedNodesBin(badBoolNode), throwsFormatException);
      expect(() => decodeThreadsBin(Uint8List(0)), throwsFormatException);
    },
  );
}
