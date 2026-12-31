import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/bridge/engine_render_projection.dart';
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

  void strings(List<String> items) {
    u32(items.length);
    for (final s in items) {
      str(s);
    }
  }

  Uint8List takeBytes() => _buf.takeBytes();
}

const int _kSampleRowHash = 0x123456789ABCDEF0;

void _writeSampleRow(_BinWriter w, {int contentHash = _kSampleRowHash}) {
  w
    ..str('row:node:n-1')
    ..u8(4) // branch_fold_banner
    ..optStr('n-1')
    ..optStr(null)
    ..optU32(0)
    ..strings(const <String>['n-1'])
    ..u8(4) // branch_fold
    ..i64(1700000000000)
    ..optStr('Folded branch')
    ..str('Summary body')
    ..u32(0) // context_chips
    ..u32(0) // attachments
    ..optStr(null) // provider_meta_json
    ..u32(1)
    ..u8(9) // unfold_branch
    ..u8(1 << 6) // style: canAct
    ..u8(1 << 4) // flags: branch_fold
    ..optStr('n-head')
    ..u32(3)
    ..str('3 turns folded')
    ..u64(contentHash);
}

Uint8List _sampleProjectionBin({int contentHash = _kSampleRowHash}) {
  final w = _BinWriter()
    ..u8(2) // version
    ..u32(1) // schema_version
    ..str('t-1')
    ..u32(1); // 1 row
  _writeSampleRow(w, contentHash: contentHash);
  w
    ..u32(1) // visible_node_count
    ..u32(1) // nav_turn_count
    ..u32(0) // committed_tool_call_ids
    ..u32(0) // trailing_live_steps
    ..u64(0) // trailing_duration_ms
    ..flag(false) // trailing_has_signature
    ..flag(false) // has_earlier
    ..optStr(null); // oldest_node_id
  return w.takeBytes();
}

Uint8List _sampleUnfoldBin({int contentHash = _kSampleRowHash}) {
  final w = _BinWriter()
    ..u8(2) // version
    ..str('t-1')
    ..str('n-head')
    ..optStr('fold-1')
    ..u32(1) // 1 projected node
    ..str('n-1')
    ..str('t-1')
    ..optStr(null)
    ..u8(1) // user
    ..str('Earlier prompt')
    ..optStr(null)
    ..i64(1700000000000)
    ..u32(0) // attachments
    ..u32(0) // chips
    ..flag(false) // interrupted
    ..flag(false) // truncated
    ..u32(1); // 1 row
  _writeSampleRow(w, contentHash: contentHash);
  return w.takeBytes();
}

void main() {
  test('EngineRenderProjection.fromBin decodes v2 rows with contentHash', () {
    final proj = EngineRenderProjection.fromBin(_sampleProjectionBin());
    expect(proj.threadId, 't-1');
    expect(proj.rows, hasLength(1));
    final row = proj.rows.single;
    expect(row.key, 'row:node:n-1');
    expect(row.contentHash, _kSampleRowHash);
    expect(row.branchFold?.foldedCount, 3);
  });

  test('EngineRenderProjection.fromBin rejects v1 frames', () {
    final v1 = Uint8List.fromList(_sampleProjectionBin())..[0] = 1;
    expect(() => EngineRenderProjection.fromBin(v1), throwsFormatException);
  });

  test('EngineUnfoldBranchResult.fromBin decodes nodes, render rows', () {
    final res = EngineUnfoldBranchResult.fromBin(_sampleUnfoldBin());
    expect(res.threadId, 't-1');
    expect(res.foldedBranchHead, 'n-head');
    expect(res.foldNodeId, 'fold-1');
    expect(res.nodes, hasLength(1));
    expect(res.nodes.single.content, 'Earlier prompt');
    expect(res.rows, hasLength(1));
    final row = res.rows.single;
    expect(row.kind, 'branch_fold_banner');
    expect(row.actions, const <String>['unfold_branch']);
    expect(row.style.canAct, isTrue);
    expect(row.branchFold?.foldedBranchHead, 'n-head');
    expect(row.branchFold?.foldedCount, 3);
    expect(row.branchFold?.summary, '3 turns folded');
    expect(row.contentHash, _kSampleRowHash);
  });

  test('EngineUnfoldBranchResult.fromBin fails closed on malformed bytes', () {
    final valid = _sampleUnfoldBin();
    final badVer = Uint8List.fromList(valid)..[0] = 99;
    expect(
      () => EngineUnfoldBranchResult.fromBin(Uint8List(0)),
      throwsFormatException,
    );
    expect(
      () => EngineUnfoldBranchResult.fromBin(badVer),
      throwsFormatException,
    );
    expect(
      () =>
          EngineUnfoldBranchResult.fromBin(valid.sublist(0, valid.length - 1)),
      throwsFormatException,
    );
    expect(
      () => EngineUnfoldBranchResult.fromBin(
        Uint8List.fromList(<int>[...valid, 0xFF]),
      ),
      throwsFormatException,
    );
  });

  test('display frame binary codecs decode DisplayRunKind, CalloutKind', () {
    final w = _BinWriter()
      ..u8(1) // wire version
      ..u32(1) // schema_version
      ..u64(7) // frame_seq
      ..u8(1) // content_dir = ltr
      ..u32(8); // 1 paragraph + 7 blockquotes
    w
      ..str('p:0')
      ..u8(1) // Paragraph
      ..u8(0) // dir = auto
      ..str('runs')
      ..u32(8); // 8 runs covering tags 0..6 and unknown (99)
    for (final tag in const <int>[0, 1, 2, 3, 4, 5, 6, 99]) {
      w
        ..u8(tag)
        ..u8(0) // style
        ..str('t$tag')
        ..optStr(null)
        ..optStr(null);
    }
    for (final tag in const <int>[0, 1, 2, 3, 4, 5, 99]) {
      w
        ..str('q:$tag')
        ..u8(7) // BlockQuote
        ..u8(tag)
        ..u32(0); // nested blocks
    }
    final frame = decodeDisplayFrameBin(w.takeBytes());
    final runs = (frame.blocks.first as ParagraphDisplayBlock).runs;
    expect(runs.map((r) => r.kind).toList(), DisplayRunKind.values);
    final callouts = frame.blocks
        .skip(1)
        .cast<BlockQuoteDisplayBlock>()
        .map((b) => b.callout)
        .toList();
    expect(callouts, const <CalloutKind?>[null, ...CalloutKind.values]);

    final dw = _BinWriter()
      ..u8(1) // wire version
      ..u32(1) // schema_version
      ..u32(1) // added
      ..u32(1) // removed
      ..optStr('L1-6')
      ..u32(6); // lines
    for (final tag in const <int>[0, 1, 2, 3, 4, 99]) {
      dw
        ..u8(tag)
        ..str('l$tag');
    }
    dw
      ..u32(1) // split_rows
      ..optStr('-a')
      ..optStr('+b')
      ..u8(3) // removed
      ..u8(2) // added
      ..flag(false);
    final diff = decodeDiffDisplayFrameBin(dw.takeBytes());
    expect(diff.lines.map((l) => l.kind).toList(), DiffLineKind.values);
    expect(
      (diff.splitRows.single.leftKind, diff.splitRows.single.rightKind),
      (DiffLineKind.removed, DiffLineKind.added),
    );
  });
}
