import 'dart:convert';
import 'dart:typed_data';

import 'package:bistre_app/bridge/api.dart' as frb;
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/session_store.dart';
import 'package:bistre_app/platform/vault_key_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _BinBuf {
  final BytesBuilder _b = BytesBuilder(copy: false);
  void u8(int v) => _b.addByte(v);
  void boolVal(bool v) => _b.addByte(v ? 1 : 0);
  void u32(int v) => _b.add(
    (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List(),
  );
  void i64(int v) =>
      _b.add((ByteData(8)..setInt64(0, v, Endian.little)).buffer.asUint8List());
  void u64(int v) => _b.add(
    (ByteData(8)..setUint64(0, v, Endian.little)).buffer.asUint8List(),
  );
  void optU64(int? v) {
    if (v == null) {
      u8(0);
    } else {
      u8(1);
      u64(v);
    }
  }

  void str(String s) {
    final bytes = utf8.encode(s);
    u32(bytes.length);
    _b.add(bytes);
  }

  void optStr(String? s) {
    if (s == null) {
      u8(0);
    } else {
      u8(1);
      str(s);
    }
  }

  Uint8List take() => _b.takeBytes();
}

frb.EventFrame _binFrame(
  int opcode,
  void Function(_BinBuf w) writeBody, {
  int? seq,
  int? epoch,
}) {
  final w = _BinBuf()
    ..u8(1) // version
    ..u8(opcode)
    ..optU64(seq)
    ..optU64(epoch);
  writeBody(w);
  return frb.EventFrame(
    kind: 4,
    threadId: '',
    nodeId: '',
    text: '',
    payload: w.take(),
  );
}

void main() {
  test('BistreEvent.fromFrame decodes fast-path kinds 0, 1, 3, binary', () {
    final delta = BistreEvent.fromFrame(
      const frb.EventFrame(kind: 0, threadId: 't1', nodeId: 'n1', text: 'hi'),
    );
    expect(delta, isA<DeltaBatchEvent>());
    final d = delta as DeltaBatchEvent;
    expect((d.threadId, d.nodeId, d.textDelta), ('t1', 'n1', 'hi'));
    expect(d.effectiveChunks.length, 1);

    final thinking = BistreEvent.fromFrame(
      const frb.EventFrame(kind: 1, threadId: 't1', nodeId: 'n2', text: 'plan'),
    );
    expect(thinking, isA<ThinkingDeltaEvent>());
    final th = thinking as ThinkingDeltaEvent;
    expect((th.threadId, th.nodeId, th.delta), ('t1', 'n2', 'plan'));

    final lagged = BistreEvent.fromFrame(
      const frb.EventFrame(kind: 3, threadId: '', nodeId: '', text: ''),
    );
    expect(lagged, isA<EventsLaggedEvent>());

    final malformedBin = BistreEvent.fromFrame(
      frb.EventFrame(
        kind: 4,
        threadId: '',
        nodeId: '',
        text: '',
        payload: Uint8List.fromList(const <int>[99]),
      ),
    );
    expect(malformedBin, isA<UnknownEngineEvent>());
    expect((malformedBin as UnknownEngineEvent).kind, 'malformed_binary');

    final emptyBin = BistreEvent.fromFrame(
      const frb.EventFrame(kind: 4, threadId: '', nodeId: '', text: ''),
    );
    expect((emptyBin as UnknownEngineEvent).kind, 'malformed_binary');

    final unknownKind = BistreEvent.fromFrame(
      const frb.EventFrame(kind: 99, threadId: '', nodeId: '', text: ''),
    );
    expect((unknownKind as UnknownEngineEvent).kind, 'unknown');
  });

  test(
    'BistreEvent.fromFrame decodes run lifecycle, steering, power, node',
    () {
      final started = BistreEvent.fromFrame(
        _binFrame(
          1,
          (w) => w
            ..str('t1')
            ..str('n1'),
          seq: 1,
          epoch: 4,
        ),
      ) as RunStartedEvent;
      expect(
        (
          started.threadId,
          started.nodeId,
          started.eventSeq,
          started.daemonEpoch,
        ),
        ('t1', 'n1', 1, 4),
      );

      final finished = BistreEvent.fromFrame(
        _binFrame(
          2,
          (w) => w
            ..str('t1')
            ..str('n1')
            ..u8(0x01),
        ),
      ) as RunFinishedEvent;
      expect((finished.threadId, finished.cancelled), ('t1', true));

      final stateChanged = BistreEvent.fromFrame(
        _binFrame(21, (w) => w.str('t2')),
      ) as RunStateChangedEvent;
      expect(stateChanged.threadId, 't2');
      expect(stateChanged.payloadJson, '{}');

      final steering = BistreEvent.fromFrame(
        _binFrame(
          7,
          (w) => w
            ..str('t2')
            ..u32(3),
        ),
      ) as SteeringQueueChangedEvent;
      expect((steering.threadId, steering.pendingCount), ('t2', 3));

      final power = BistreEvent.fromFrame(
        _binFrame(22, (_) {}),
      ) as PowerStatusChangedEvent;
      expect(power.payloadJson, '{}');

      final committed = BistreEvent.fromFrame(
        _binFrame(3, (w) {
          w
            ..str('n9')
            ..str('t2')
            ..optStr(null)
            ..str('assistant')
            ..str('done')
            ..optStr(null)
            ..i64(1000)
            ..u32(0) // attachments
            ..u32(0) // contextChips
            ..boolVal(false) // interrupted
            ..boolVal(false); // truncated
        }),
      ) as NodeCommittedEvent;
      expect((committed.node.id, committed.node.content), ('n9', 'done'));

      final draft = BistreEvent.fromFrame(
        _binFrame(
          6,
          (w) => w
            ..str('t2')
            ..i64(2000),
        ),
      ) as DraftSavedEvent;
      expect((draft.threadId, draft.updatedAtMs), ('t2', 2000));
    },
  );

  test(
    'BistreEvent.fromFrame decodes voice, diagnostic, host action, tool',
    () {
      final diag = BistreEvent.fromFrame(
        _binFrame(
          5,
          (w) => w
            ..str('diag.wallet.ceiling_exceeded')
            ..optStr('cap'),
        ),
      ) as DiagnosticRaisedEvent;
      expect(
        (diag.key, diag.detailCode, diag.threadId),
        ('diag.wallet.ceiling_exceeded', 'cap', null),
      );

      final voiceState = BistreEvent.fromFrame(
        _binFrame(
          16,
          (w) => w
            ..str('s1')
            ..str('connected')
            ..optStr('ok'),
        ),
      ) as LiveVoiceStateEvent;
      expect(
        (voiceState.sessionId, voiceState.state, voiceState.detail),
        ('s1', 'connected', 'ok'),
      );

      final transcript = BistreEvent.fromFrame(
        _binFrame(
          17,
          (w) => w
            ..str('s1')
            ..str('user')
            ..str('hello')
            ..boolVal(true),
        ),
      ) as LiveVoiceTranscriptEvent;
      expect(
        (transcript.role, transcript.text, transcript.isFinal),
        ('user', 'hello', true),
      );

      final audio = BistreEvent.fromFrame(
        _binFrame(
          18,
          (w) => w
            ..str('s1')
            ..str('UklGRg=='),
        ),
      ) as LiveVoiceAudioEvent;
      expect((audio.sessionId, audio.wavBase64), ('s1', 'UklGRg=='));

      final host = BistreEvent.fromFrame(
        _binFrame(
          15,
          (w) => w
            ..str('r1')
            ..str('t1')
            ..str('run1')
            ..str('{"op":"click"}'),
        ),
      ) as HostActionRequestedEvent;
      expect(
        (host.requestId, host.runId, host.actionJson),
        ('r1', 'run1', '{"op":"click"}'),
      );

      final approval = BistreEvent.fromFrame(
        _binFrame(
          11,
          (w) => w
            ..str('t1')
            ..str('run1')
            ..str('c1')
            ..str('shell')
            ..str('{"cmd":"ls"}')
            ..u8(2) // tier2_external_side_effect
            ..optStr('ls'),
        ),
      ) as ToolApprovalRequestedEvent;
      expect(
        (
          approval.callId,
          approval.toolName,
          approval.riskTier,
          approval.allowlistPrefix,
        ),
        ('c1', 'shell', 'tier2_external_side_effect', 'ls'),
      );

      final exec = BistreEvent.fromFrame(
        _binFrame(
          4,
          (w) => w
            ..str('t1')
            ..str('run1')
            ..str('c1')
            ..str('edit')
            ..str('{}')
            ..u8(1) // tier1_reversible_edit
            ..str('completed')
            ..str('edited')
            ..str('ok')
            ..optStr('+a')
            ..optStr('cp1')
            ..i64(45),
        ),
      ) as ToolExecutionUpdatedEvent;
      expect(
        (exec.status, exec.diffText, exec.checkpointId, exec.durationMs),
        ('completed', '+a', 'cp1', 45),
      );
    },
  );

  test('BistreEvent.fromFrame decodes OTA, background task, goal, window', () {
    final ota = BistreEvent.fromFrame(
      _binFrame(
        13,
        (w) => w
          ..str('2.8.0')
          ..u64(512)
          ..u64(1024)
          ..str('verifying'),
      ),
    ) as UpdateDownloadProgressEvent;
    expect(
      (ota.progress.version, ota.progress.isVerifying, ota.progress.fraction),
      ('2.8.0', true, 0.5),
    );

    final task = BistreEvent.fromFrame(
      _binFrame(10, (w) {
        w
          ..str('bg1')
          ..str('t1')
          ..optStr(null) // runId
          ..str('build')
          ..str('cargo test')
          ..u8(0) // status = running
          ..boolVal(false) // isDaemon
          ..u8(0) // exitCode = None
          ..str('') // outputTail
          ..optStr(null) // outputOverflowPath
          ..i64(100) // startedAtMs
          ..u8(0); // finishedAtMs = None
      }),
    ) as BackgroundTaskUpdatedEvent;
    expect((task.task.id, task.task.isRunning), ('bg1', true));

    final goal = BistreEvent.fromFrame(
      _binFrame(
        12,
        (w) => w
          ..str('t1')
          ..str('ship')
          ..str('verified')
          ..boolVal(true)
          ..str('all green')
          ..str('tests')
          ..u32(2)
          ..u32(5),
      ),
    ) as GoalUpdatedEvent;
    expect(
      (goal.objective, goal.completed, goal.checkCount, goal.maxChecks),
      ('ship', true, 2, 5),
    );

    final win = BistreEvent.fromFrame(
      _binFrame(
        14,
        (w) => w
          ..str('focus')
          ..optStr('tok'),
      ),
    ) as WindowActionRequestedEvent;
    expect((win.action, win.activationToken), ('focus', 'tok'));

    expect(
      BistreEvent.fromFrame(_binFrame(9, (_) {})),
      isA<EventStreamRestoredEvent>(),
    );

    final subTx = BistreEvent.fromFrame(
      _binFrame(
        19,
        (w) => w
          ..str('t1')
          ..str('r0')
          ..str('r1')
          ..str('assistant')
          ..str('hello')
          ..u32(3),
      ),
    ) as SubagentTranscriptUpdatedEvent;
    expect(
      (subTx.parentRunId, subTx.subRunId, subTx.stepIndex),
      ('r0', 'r1', 3),
    );

    final mailbox = BistreEvent.fromFrame(
      _binFrame(
        20,
        (w) => w
          ..str('t1')
          ..str('r1')
          ..i64(7)
          ..str('user')
          ..str('interrupt')
          ..boolVal(true),
      ),
    ) as SubagentMailboxUpdatedEvent;
    expect(
      (mailbox.seq, mailbox.deliveryMode, mailbox.consumed),
      (7, 'interrupt', true),
    );

    final inv = BistreEvent.fromFrame(
      _binFrame(
        8,
        (w) => w
          ..optStr('t1')
          ..str('skills'),
      ),
    ) as ContextStateInvalidatedEvent;
    expect((inv.threadId, inv.domain), ('t1', 'skills'));
  });

  test(
    'RunFinishedEvent decodes failed flag, defaults to false when omitted',
    () {
      final failed = BistreEvent.fromFrame(
        _binFrame(
          2,
          (w) => w
            ..str('t1')
            ..str('n1')
            ..u8(0x02),
        ),
      ) as RunFinishedEvent;
      expect(
        (failed.threadId, failed.cancelled, failed.failed),
        ('t1', false, true),
      );

      final ok = BistreEvent.fromFrame(
        _binFrame(
          2,
          (w) => w
            ..str('t1')
            ..str('n2')
            ..u8(0x00),
        ),
      ) as RunFinishedEvent;
      expect((ok.nodeId, ok.failed), ('n2', false));

      final cancelledOnly = BistreEvent.fromFrame(
        _binFrame(
          2,
          (w) => w
            ..str('t1')
            ..str('n3')
            ..u8(0x01),
        ),
      ) as RunFinishedEvent;
      expect(
        (cancelledOnly.nodeId, cancelledOnly.cancelled, cancelledOnly.failed),
        ('n3', true, false),
      );
    },
  );

  test('decodeEngineEventBin isolates envelope event_seq from', () {
    frb.EventFrame mailboxFrame(
      String subRunId,
      int mailboxSeq,
      int eventSeq,
      int epoch,
    ) => _binFrame(
      20,
      (w) => w
        ..str('t1')
        ..str(subRunId)
        ..i64(mailboxSeq)
        ..str('parent')
        ..str('queued')
        ..boolVal(false),
      seq: eventSeq,
      epoch: epoch,
    );

    final subA = BistreEvent.fromFrame(
      mailboxFrame('sub-a', 10, 101, 5),
    ) as SubagentMailboxUpdatedEvent;
    final subB = BistreEvent.fromFrame(
      mailboxFrame('sub-b', 1, 102, 5),
    ) as SubagentMailboxUpdatedEvent;
    final dupSubA = BistreEvent.fromFrame(
      mailboxFrame('sub-a', 10, 101, 5),
    ) as SubagentMailboxUpdatedEvent;
    final nextEpoch = BistreEvent.fromFrame(
      mailboxFrame('sub-c', 1, 1, 6),
    ) as SubagentMailboxUpdatedEvent;

    expect((subA.seq, subA.eventSeq, subA.daemonEpoch), (10, 101, 5));
    expect((subB.seq, subB.eventSeq, subB.daemonEpoch), (1, 102, 5));

    final store = SessionStore(shouldPace: () => false);
    expect(store.acceptEventWatermark(subA), isTrue);
    expect(store.acceptEventWatermark(subB), isTrue);
    expect(store.acceptEventWatermark(dupSubA), isFalse);
    expect(store.acceptEventWatermark(nextEpoch), isTrue);
    store.dispose();
  });

  test(
    'obtainAndroidVaultKey keeps typed Keystore errors, EngineHealth',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('dev.bistre.app/vault_key_test');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      expect(
        await obtainAndroidVaultKey(
          isAndroidOverride: false,
          channelOverride: channel,
        ),
        isA<AndroidVaultKeyNotApplicable>(),
      );

      final missing = await obtainAndroidVaultKey(
        isAndroidOverride: true,
        channelOverride: channel,
      );
      expect(
        (missing as AndroidVaultKeyFailure).code,
        'vault_key_channel_missing',
      );

      final keyBytes = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      messenger.setMockMethodCallHandler(channel, (_) async => keyBytes);
      final ready = await obtainAndroidVaultKey(
        isAndroidOverride: true,
        channelOverride: channel,
      );
      expect((ready as AndroidVaultKeyReady).bytes, keyBytes);

      messenger.setMockMethodCallHandler(
        channel,
        (_) => Future<Object?>.error(
          PlatformException(
            code: 'vault_key_permanently_invalidated',
            message: 'Biometric change invalidated key',
            details: <String, Object?>{'permanent': true},
          ),
        ),
      );
      final perm = await obtainAndroidVaultKey(
        isAndroidOverride: true,
        channelOverride: channel,
      );
      final permFail = perm as AndroidVaultKeyFailure;
      expect(permFail.code, 'vault_key_permanently_invalidated');
      expect(permFail.permanent, isTrue);
      expect(permFail.diagnosticDetail, contains('permanent'));

      messenger.setMockMethodCallHandler(
        channel,
        (_) => Future<Object?>.error(
          PlatformException(
            code: 'vault_key_transient_failure',
            message: 'Keystore temporarily locked',
            details: <String, Object?>{'permanent': false},
          ),
        ),
      );
      final trans = await obtainAndroidVaultKey(
        isAndroidOverride: true,
        channelOverride: channel,
      );
      final transFail = trans as AndroidVaultKeyFailure;
      expect(transFail.code, 'vault_key_transient_failure');
      expect(transFail.permanent, isFalse);
      expect(transFail.diagnosticDetail, contains('transient'));

      const health = EngineHealth(
        coreVersion: '0.1.0',
        schemaVersion: 1,
        walModeActive: true,
        threadCount: 2,
        nodeCount: 5,
        activeRuns: 0,
        statusKey: 'ready',
        vaultState: 'locked',
        vaultDetail: 'Secret Service keyring locked',
      );
      expect(health.vaultState, 'locked');
      expect(health.vaultDetail, 'Secret Service keyring locked');
    },
  );
}
