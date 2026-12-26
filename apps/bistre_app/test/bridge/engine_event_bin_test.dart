import 'dart:typed_data';

import 'package:bistre_app/bridge/api.dart' as frb;
import 'package:bistre_app/bridge/bin_reader.dart';
import 'package:bistre_app/bridge/engine_events.dart';
import 'package:flutter_test/flutter_test.dart';

void _writeOptU64(BinWriter w, int? v) {
  if (v == null) {
    w.writeU8(0);
    return;
  }
  w.writeU8(1);
  w.writeU64(v);
}

void _writeHeader(
  BinWriter w,
  int opcode, {
  int version = 1,
  int? seq,
  int? epoch,
}) {
  w.writeU8(version);
  w.writeU8(opcode);
  _writeOptU64(w, seq);
  _writeOptU64(w, epoch);
}

frb.EventFrame _binFrame(Uint8List bytes) =>
    frb.EventFrame(kind: 4, threadId: '', nodeId: '', text: '', payload: bytes);

void main() {
  test('EventFrame kind=4 decodes all 9 hot opcodes and optional fields', () {
    // 1. RunStarted
    final w1 = BinWriter();
    _writeHeader(w1, 1, seq: 11, epoch: 7);
    w1.writeString('t1');
    w1.writeString('n1');
    final started = BistreEvent.fromFrame(_binFrame(w1.takeBytes()));
    expect(started, isA<RunStartedEvent>());
    final s = started as RunStartedEvent;
    expect(
      (s.threadId, s.nodeId, s.eventSeq, s.daemonEpoch),
      ('t1', 'n1', 11, 7),
    );

    // 2. RunFinished (flags = cancelled | (failed << 1))
    for (final (flags, cancelled, failed) in const <(int, bool, bool)>[
      (0, false, false),
      (1, true, false),
      (2, false, true),
      (3, true, true),
    ]) {
      final w2 = BinWriter();
      _writeHeader(w2, 2, seq: 12);
      w2.writeString('t1');
      w2.writeString('n2');
      w2.writeU8(flags);
      final finished =
          BistreEvent.fromFrame(_binFrame(w2.takeBytes())) as RunFinishedEvent;
      expect(
        (
          finished.threadId,
          finished.nodeId,
          finished.cancelled,
          finished.failed,
          finished.eventSeq,
          finished.daemonEpoch,
        ),
        ('t1', 'n2', cancelled, failed, 12, null),
      );
    }

    // 3. NodeCommitted (with optional fields present)
    final w3 = BinWriter();
    _writeHeader(w3, 3, seq: 13, epoch: 3);
    w3.writeString('n3');
    w3.writeString('t1');
    w3.writeOptString('n2');
    w3.writeString('assistant');
    w3.writeString('reply body');
    w3.writeOptString('{"model_id":"test-model"}');
    w3.writeI64(1700000000123);
    w3.writeU32(1);
    w3.writeString('notes.md');
    w3.writeString('text/markdown');
    w3.writeU64(512);
    w3.writeString('attachments/notes.md');
    w3.writeU32(1);
    w3.writeString('file');
    w3.writeString('src/main.rs');
    w3.writeString('main.rs');
    w3.writeBool(true);
    w3.writeBool(true);
    w3.writeBool(false);
    final committed =
        BistreEvent.fromFrame(_binFrame(w3.takeBytes())) as NodeCommittedEvent;
    expect(
      (
        committed.node.id,
        committed.node.threadId,
        committed.node.parentId,
        committed.node.role,
        committed.node.content,
        committed.node.providerMetaJson,
        committed.node.createdAtMs,
        committed.node.interrupted,
        committed.node.truncated,
        committed.eventSeq,
        committed.daemonEpoch,
      ),
      (
        'n3',
        't1',
        'n2',
        'assistant',
        'reply body',
        '{"model_id":"test-model"}',
        1700000000123,
        true,
        false,
        13,
        3,
      ),
    );
    expect(committed.node.attachments.length, 1);
    expect(
      (
        committed.node.attachments.first.name,
        committed.node.attachments.first.mimeType,
        committed.node.attachments.first.sizeBytes,
        committed.node.attachments.first.blobRelPath,
      ),
      ('notes.md', 'text/markdown', 512, 'attachments/notes.md'),
    );
    expect(committed.node.contextChips.length, 1);
    expect(
      (
        committed.node.contextChips.first.kind,
        committed.node.contextChips.first.target,
        committed.node.contextChips.first.label,
        committed.node.contextChips.first.truncated,
      ),
      ('file', 'src/main.rs', 'main.rs', true),
    );

    // 3b. NodeCommitted (with optional fields null and empty lists)
    final w3b = BinWriter();
    _writeHeader(w3b, 3);
    w3b.writeString('n4');
    w3b.writeString('t1');
    w3b.writeOptString(null);
    w3b.writeString('user');
    w3b.writeString('hi');
    w3b.writeOptString(null);
    w3b.writeI64(42);
    w3b.writeU32(0);
    w3b.writeU32(0);
    w3b.writeBool(false);
    w3b.writeBool(false);
    final committedMin =
        BistreEvent.fromFrame(_binFrame(w3b.takeBytes())) as NodeCommittedEvent;
    expect(
      (
        committedMin.node.parentId,
        committedMin.node.providerMetaJson,
        committedMin.node.attachments.isEmpty,
        committedMin.node.contextChips.isEmpty,
      ),
      (null, null, true, true),
    );

    // 4. ToolExecutionUpdated (all risk tiers + optional diff/checkpoint)
    for (final (tierByte, tierStr) in const <(int, String)>[
      (0, 'tier0_read_only'),
      (1, 'tier1_reversible_edit'),
      (2, 'tier2_external_side_effect'),
      (3, 'tier3_blocked'),
    ]) {
      final w4 = BinWriter();
      _writeHeader(w4, 4, seq: 14, epoch: 3);
      w4.writeString('t1');
      w4.writeString('r1');
      w4.writeString('c1');
      w4.writeString('edit_file');
      w4.writeString('{"path":"a.rs"}');
      w4.writeU8(tierByte);
      w4.writeString('completed');
      w4.writeString('edited');
      w4.writeString('ok');
      w4.writeOptString(tierByte == 0 ? null : '+line');
      w4.writeOptString(tierByte == 0 ? null : 'cp-1');
      w4.writeI64(45);
      final exec = BistreEvent.fromFrame(
        _binFrame(w4.takeBytes()),
      ) as ToolExecutionUpdatedEvent;
      expect(
        (
          exec.threadId,
          exec.runId,
          exec.callId,
          exec.toolName,
          exec.argumentsJson,
          exec.riskTier,
          exec.status,
          exec.summary,
          exec.outputText,
          exec.diffText,
          exec.checkpointId,
          exec.durationMs,
        ),
        (
          't1',
          'r1',
          'c1',
          'edit_file',
          '{"path":"a.rs"}',
          tierStr,
          'completed',
          'edited',
          'ok',
          tierByte == 0 ? null : '+line',
          tierByte == 0 ? null : 'cp-1',
          45,
        ),
      );
    }

    // 5. DiagnosticRaised (with and without detail_code)
    final w5a = BinWriter();
    _writeHeader(w5a, 5, seq: 15, epoch: 3);
    w5a.writeString('diag.wallet.ceiling_exceeded');
    w5a.writeOptString('daily_cap');
    final diagA = BistreEvent.fromFrame(
      _binFrame(w5a.takeBytes()),
    ) as DiagnosticRaisedEvent;
    expect(
      (diagA.key, diagA.detailCode, diagA.eventSeq, diagA.daemonEpoch),
      ('diag.wallet.ceiling_exceeded', 'daily_cap', 15, 3),
    );

    final w5b = BinWriter();
    _writeHeader(w5b, 5);
    w5b.writeString('diag.internal.error');
    w5b.writeOptString(null);
    final diagB = BistreEvent.fromFrame(
      _binFrame(w5b.takeBytes()),
    ) as DiagnosticRaisedEvent;
    expect((diagB.key, diagB.detailCode), ('diag.internal.error', null));

    // 6. DraftSaved
    final w6 = BinWriter();
    _writeHeader(w6, 6, seq: 16, epoch: 3);
    w6.writeString('t1');
    w6.writeI64(9876543);
    final draft =
        BistreEvent.fromFrame(_binFrame(w6.takeBytes())) as DraftSavedEvent;
    expect((draft.threadId, draft.updatedAtMs), ('t1', 9876543));

    // 7. SteeringQueueChanged
    final w7 = BinWriter();
    _writeHeader(w7, 7, seq: 17, epoch: 3);
    w7.writeString('t1');
    w7.writeU32(4);
    final steering = BistreEvent.fromFrame(
      _binFrame(w7.takeBytes()),
    ) as SteeringQueueChangedEvent;
    expect((steering.threadId, steering.pendingCount), ('t1', 4));

    // 8. ContextStateInvalidated (with null and non-null thread_id)
    final w8a = BinWriter();
    _writeHeader(w8a, 8);
    w8a.writeOptString(null);
    w8a.writeString('memory');
    final invA = BistreEvent.fromFrame(
      _binFrame(w8a.takeBytes()),
    ) as ContextStateInvalidatedEvent;
    expect((invA.threadId, invA.domain), (null, 'memory'));

    final w8b = BinWriter();
    _writeHeader(w8b, 8, seq: 18, epoch: 4);
    w8b.writeOptString('t9');
    w8b.writeString('skills');
    final invB = BistreEvent.fromFrame(
      _binFrame(w8b.takeBytes()),
    ) as ContextStateInvalidatedEvent;
    expect(
      (invB.threadId, invB.domain, invB.eventSeq, invB.daemonEpoch),
      ('t9', 'skills', 18, 4),
    );

    // 9. EventStreamRestored
    final w9 = BinWriter();
    _writeHeader(w9, 9, seq: 19, epoch: 8);
    final restored = BistreEvent.fromFrame(_binFrame(w9.takeBytes()));
    expect(restored, isA<EventStreamRestoredEvent>());
    expect((restored.eventSeq, restored.daemonEpoch), (19, 8));
  });

  test('EventFrame kind=4 rejects malformed, truncated, invalid-tag, and trailing-byte frames', () {
    void expectMalformed(frb.EventFrame frame) {
      final decoded = BistreEvent.fromFrame(frame);
      expect(decoded, isA<UnknownEngineEvent>());
      expect((decoded as UnknownEngineEvent).kind, 'malformed_binary');
    }

    // Null or empty payload
    expectMalformed(
      const frb.EventFrame(kind: 4, threadId: '', nodeId: '', text: ''),
    );
    expectMalformed(_binFrame(Uint8List(0)));

    // Unsupported wire version
    final badVer = BinWriter();
    _writeHeader(badVer, 9, version: 2);
    expectMalformed(_binFrame(badVer.takeBytes()));

    // Unknown opcode
    final badOp = BinWriter();
    _writeHeader(badOp, 99);
    expectMalformed(_binFrame(badOp.takeBytes()));

    // Invalid opt_u64 tag in header
    final badOptTag = BinWriter();
    badOptTag.writeU8(1);
    badOptTag.writeU8(9);
    badOptTag.writeU8(2);
    badOptTag.writeU8(0);
    expectMalformed(_binFrame(badOptTag.takeBytes()));

    // Truncated RunStarted payload
    final truncated = BinWriter();
    _writeHeader(truncated, 1);
    truncated.writeString('t1');
    expectMalformed(_binFrame(truncated.takeBytes()));

    // Invalid RunFinished reserved flag bits
    final badFlags = BinWriter();
    _writeHeader(badFlags, 2);
    badFlags.writeString('t1');
    badFlags.writeString('n1');
    badFlags.writeU8(0x04);
    expectMalformed(_binFrame(badFlags.takeBytes()));

    // Invalid ToolRiskTier tag
    final badTier = BinWriter();
    _writeHeader(badTier, 4);
    badTier.writeString('t1');
    badTier.writeString('r1');
    badTier.writeString('c1');
    badTier.writeString('tool');
    badTier.writeString('{}');
    badTier.writeU8(9);
    badTier.writeString('running');
    badTier.writeString('s');
    badTier.writeString('o');
    badTier.writeOptString(null);
    badTier.writeOptString(null);
    badTier.writeI64(0);
    expectMalformed(_binFrame(badTier.takeBytes()));

    // Trailing byte after valid EventStreamRestored
    final trailing = BinWriter();
    _writeHeader(trailing, 9);
    trailing.writeU8(0xFF);
    expectMalformed(_binFrame(trailing.takeBytes()));
  });
}
