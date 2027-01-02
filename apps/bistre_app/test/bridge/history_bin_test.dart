import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:bistre_app/bridge/bin_reader.dart';
import 'package:bistre_app/bridge/engine_records.dart';
import 'package:bistre_app/bridge/history_bin.dart';
import 'package:bistre_app/bridge/record_bin.dart';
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

  void optI64(int? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      i64(v);
    }
  }

  Uint8List takeBytes() => _buf.takeBytes();
}

void main() {
  test('decodeThreadsBin decodes all fields, optionals, empty list', () {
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

  test('decodeTreeOutlineBin decodes roles, optional parentId, empty list', () {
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
  });

  test('decodeProjectedNodesBin decodes attachments, chips, flags', () {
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

  test('binary history decoders reject truncated, trailing, invalid tags', () {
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
  });

  test('decodeAgentRunBin, decodeAgentRunsBin decode fields, blocks', () {
    final empty = _BinWriter()..u32(0);
    expect(decodeAgentRunsBin(empty.takeBytes()), isEmpty);

    void writeSampleRun(_BinWriter w) {
      w
        ..str('run-1')
        ..str('t-1')
        ..optStr('run-0')
        ..optStr('n-1')
        ..u8(1)
        ..u8(5)
        ..u32(3)
        ..u32(12)
        ..u8(2)
        ..optStr('/tmp/wt')
        ..optI64(5000)
        ..i64(1700000000001)
        ..str('partial text')
        ..str('partial think')
        ..i64(420)
        ..optStr('diag.err')
        ..i64(1700000000000)
        ..i64(1700000000002)
        ..u32(1)
        ..optStr('owner-1')
        ..optStr('user')
        ..optStr('max_steps')
        ..optStr('abc123')
        ..optStr(null)
        ..optStr('coder');
    }

    final singleWriter = _BinWriter();
    writeSampleRun(singleWriter);
    final singleBytes = singleWriter.takeBytes();
    final run = decodeAgentRunBin(singleBytes);
    expect(run.id, 'run-1');
    expect(run.threadId, 't-1');
    expect(run.parentRunId, 'run-0');
    expect(run.rootNodeId, 'n-1');
    expect(run.mode, 'plan');
    expect(run.status, EngineRunStatus.indeterminateHalt);
    expect(run.stepIndex, 3);
    expect(run.maxSteps, 12);
    expect(run.unattendedPolicy, 'sandbox_worktree_auto');
    expect(run.worktreePath, '/tmp/wt');
    expect(run.retryAfterMs, 5000);
    expect(run.partialTextBuffer, 'partial text');
    expect(run.partialThinkingBuffer, 'partial think');
    expect(run.costMicros, 420);
    expect(run.errorKey, 'diag.err');
    expect(run.spawnDepth, 1);
    expect(run.heldBy, 'user');
    expect(run.stopReason, 'max_steps');

    final listWriter = _BinWriter()..u32(1);
    writeSampleRun(listWriter);
    final runs = decodeAgentRunsBin(listWriter.takeBytes());
    expect(runs.length, 1);
    expect(runs.single.id, 'run-1');

    expect(() => decodeAgentRunBin(Uint8List(0)), throwsFormatException);
    expect(
      () => decodeAgentRunBin(Uint8List.fromList(<int>[...singleBytes, 0])),
      throwsFormatException,
    );
    expect(
      () => decodeAgentRunBin(singleBytes.sublist(0, singleBytes.length - 1)),
      throwsFormatException,
    );
  });

  test(
    'decodeAgentRunBin decodes all 14 EngineRunStatus wire tags, blocks',
    () {
      Uint8List encodeRunWithStatusTag(int tag) {
        final w = _BinWriter()
          ..str('run-tag-$tag')
          ..str('t-1')
          ..optStr(null)
          ..optStr(null)
          ..u8(0)
          ..u8(tag)
          ..u32(0)
          ..u32(10)
          ..u8(0)
          ..optStr(null)
          ..optI64(null)
          ..i64(1000)
          ..str('')
          ..str('')
          ..i64(0)
          ..optStr(null)
          ..i64(1000)
          ..i64(1000)
          ..u32(0)
          ..optStr(null)
          ..optStr(null)
          ..optStr(null)
          ..optStr(null)
          ..optStr(null)
          ..optStr(null);
        return w.takeBytes();
      }

      final decoded = <EngineRunStatus>[
        for (var tag = 0; tag < EngineRunStatus.values.length; tag++)
          decodeAgentRunBin(encodeRunWithStatusTag(tag)).status,
      ];
      expect(decoded, EngineRunStatus.values);
      expect([
        for (final s in decoded) EngineRunStatus.tryParse(s.wireValue),
      ], EngineRunStatus.values);
      expect(
        EngineRunStatus.tryParse('awaiting_approval'),
        EngineRunStatus.waitingApproval,
      );
      expect(EngineRunStatus.tryParse('unknown_status'), isNull);
      for (final invalidTag in const <int>[14, 255]) {
        expect(
          () => decodeAgentRunBin(encodeRunWithStatusTag(invalidTag)),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'binary_run_status_tag',
            ),
          ),
        );
      }
    },
  );

  test('BinReader shared tag, string map, full/list decode helpers', () {
    final w = BinWriter()
      ..writeU8(1)
      ..writeU8(1)
      ..writeU8(99)
      ..writeU32(2)
      ..writeString('k1')
      ..writeString('v1')
      ..writeString('k2')
      ..writeString('v2');
    final result = decodeBinFull(w.takeBytes(), (r) {
      final exact = r.readTag(const ['a', 'b'], 'bad_tag');
      final fallback = r.readTagOr(const ['x', 'y'], 'fallback');
      final map = r.readStringMap();
      return (exact, fallback, map);
    }, version: 1);
    expect(result.$1, 'b');
    expect(result.$2, 'fallback');
    expect(result.$3, <String, String>{'k1': 'v1', 'k2': 'v2'});

    final badTag = BinWriter()
      ..writeU8(1)
      ..writeU8(5);
    expect(
      () => decodeBinFull(
        badTag.takeBytes(),
        (r) => r.readTag(const ['a', 'b'], 'custom_tag_err'),
        version: 1,
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'custom_tag_err',
        ),
      ),
    );

    final listBytes = BinWriter()
      ..writeU32(2)
      ..writeString('first')
      ..writeString('second');
    expect(
      decodeBinList(listBytes.takeBytes(), (r) => r.readString()),
      <String>['first', 'second'],
    );
  });

  test('decodeWalletSpendBreakdownBin, decodeRunStepsBin, decodeTodoItemBin, decodeDraftRecordBin', () {
    final spendWriter = _BinWriter()
      ..u64(3)
      ..u64(1200)
      ..u64(450)
      ..i64(98765)
      ..u32(1)
      ..str('test-chat-model')
      ..u64(3)
      ..u64(1200)
      ..u64(450)
      ..i64(98765)
      ..u32(1)
      ..str('openai')
      ..u64(3)
      ..u64(1200)
      ..u64(450)
      ..i64(98765)
      ..u32(1)
      ..str('chat')
      ..u64(3)
      ..u64(1200)
      ..u64(450)
      ..i64(98765)
      ..u32(1)
      ..str('2026-06-01')
      ..u64(3)
      ..u64(1200)
      ..u64(450)
      ..i64(98765);
    final spend = decodeWalletSpendBreakdownBin(spendWriter.takeBytes());
    expect(spend.totalRequests, 3);
    expect(spend.totalCostMicros, 98765);
    expect(spend.byModel.single.key, 'test-chat-model');
    expect(spend.byProvider.single.key, 'openai');
    expect(spend.byPurpose.single.key, 'chat');
    expect(spend.byDay.single.dayUtc, '2026-06-01');

    final stepsWriter = _BinWriter()
      ..u32(2)
      ..str('step-2')
      ..str('run-1')
      ..u32(2)
      ..str('tool_result')
      ..str('read')
      ..u8(0)
      ..str('run-1:tool:call-2')
      ..str('completed')
      ..str('{"path":"a"}')
      ..str('{"ok":true}')
      ..i64(14)
      ..i64(200)
      ..optI64(214)
      ..str('step-1')
      ..str('run-1')
      ..u32(1)
      ..str('tool_call')
      ..str('grep')
      ..u8(0)
      ..str('run-1:tool:call-1')
      ..str('running')
      ..str('{}')
      ..str('{}')
      ..i64(0)
      ..i64(100)
      ..optI64(null);
    final steps = decodeRunStepsBin(stepsWriter.takeBytes());
    expect(steps.map((s) => s.id), <String>['step-1', 'step-2']);
    expect(steps.first.riskTier, 'tier0_read_only');
    expect(steps.last.completedAtMs, 214);

    final todoWriter = _BinWriter()
      ..str('todo-1')
      ..str('t-1')
      ..str('Ship binary RPCs')
      ..str('Zero JSON DTOs')
      ..u8(2)
      ..u8(3)
      ..i64(10)
      ..optStr('n-1')
      ..optStr('n-2')
      ..u32(1)
      ..u8(1)
      ..str('crates/bistre-core/src/lib.rs')
      ..optStr('lib.rs')
      ..i64(1000)
      ..i64(2000);
    final todo = decodeTodoItemBin(todoWriter.takeBytes());
    expect(todo.id, 'todo-1');
    expect(todo.status, 'completed');
    expect(todo.priority, 3);
    expect(todo.proofLinks.single.kind, 'file');

    final draftWriter = _BinWriter()
      ..str('t-1')
      ..str('Draft body')
      ..i64(4242);
    final draft = decodeDraftRecordBin(draftWriter.takeBytes());
    expect(draft.threadId, 't-1');
    expect(draft.text, 'Draft body');
    expect(draft.updatedAtMs, 4242);
  });
}
