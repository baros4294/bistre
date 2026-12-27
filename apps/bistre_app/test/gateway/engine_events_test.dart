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

frb.EventFrame _binFrame(int opcode, void Function(_BinBuf w) writeBody) {
  final w = _BinBuf()
    ..u8(1) // version
    ..u8(opcode)
    ..u8(0) // seq = None
    ..u8(0); // epoch = None
  writeBody(w);
  return frb.EventFrame(
    kind: 4,
    threadId: '',
    nodeId: '',
    text: '',
    payload: w.take(),
  );
}

frb.EventFrame _jsonFrame(Map<String, Object?> payload, {int kind = 2}) =>
    frb.EventFrame(
      kind: kind,
      threadId: '',
      nodeId: '',
      text: jsonEncode(payload),
    );

void main() {
  test('BistreEvent.fromFrame decodes fast-path kinds 0, 1, 3 and JSON fallback errors', () {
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

    final malformed = BistreEvent.fromFrame(
      const frb.EventFrame(
        kind: 2,
        threadId: '',
        nodeId: '',
        text: '{not-valid',
      ),
    );
    expect(malformed, isA<UnknownEngineEvent>());
    expect((malformed as UnknownEngineEvent).kind, 'malformed_json');

    for (final nonObj in const <String>['[]', '42', '"hello"', 'null']) {
      final decoded = BistreEvent.fromFrame(
        frb.EventFrame(kind: 2, threadId: '', nodeId: '', text: nonObj),
      );
      expect((decoded as UnknownEngineEvent).kind, 'non_object');
    }

    final unknown = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'future_event',
        'event_seq': 9,
        'daemon_epoch': 2,
      }, kind: 99),
    );
    final unk = unknown as UnknownEngineEvent;
    expect((unk.kind, unk.eventSeq, unk.daemonEpoch), ('future_event', 9, 2));
  });

  test('BistreEvent.fromFrame decodes run lifecycle, delta_batch, steering, power, node, and draft events', () {
    final started = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'run_started',
        'thread_id': 't1',
        'node_id': 'n1',
        'event_seq': 1,
        'daemon_epoch': 4,
      }),
    ) as RunStartedEvent;
    expect(
      (started.threadId, started.nodeId, started.eventSeq, started.daemonEpoch),
      ('t1', 'n1', 1, 4),
    );

    final batch = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'delta_batch',
        'thread_id': 't1',
        'chunks': [
          {'node_id': 'n1', 'text_delta': 'a'},
          {'node_id': 'n1', 'text_delta': 'b'},
        ],
      }),
    ) as DeltaBatchEvent;
    expect((batch.threadId, batch.nodeId, batch.textDelta), ('t1', 'n1', 'ab'));

    final thinking = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'thinking_delta',
        'thread_id': 't1',
        'node_id': 'n1',
        'delta': 'step',
      }),
    ) as ThinkingDeltaEvent;
    expect((thinking.threadId, thinking.delta), ('t1', 'step'));

    final finished = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'run_finished',
        'thread_id': 't1',
        'node_id': 'n1',
        'cancelled': true,
      }),
    ) as RunFinishedEvent;
    expect((finished.threadId, finished.cancelled), ('t1', true));

    final stateChanged = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'run_state_changed',
        'run': {'thread_id': 't2', 'status': 'running'},
      }),
    ) as RunStateChangedEvent;
    expect(stateChanged.threadId, 't2');
    expect(stateChanged.payloadJson, contains('running'));

    final steering = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'steering_queue_changed',
        'thread_id': 't2',
        'pending_count': 3,
      }),
    ) as SteeringQueueChangedEvent;
    expect((steering.threadId, steering.pendingCount), ('t2', 3));

    final power = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'power_status_changed',
        'status': {'on_ac_power': false},
      }),
    ) as PowerStatusChangedEvent;
    expect(power.payloadJson, contains('on_ac_power'));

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
      _jsonFrame({
        'kind': 'draft_saved',
        'thread_id': 't2',
        'updated_at_ms': 2000,
      }),
    ) as DraftSavedEvent;
    expect((draft.threadId, draft.updatedAtMs), ('t2', 2000));
  });

  test('BistreEvent.fromFrame decodes voice, diagnostic, host action, and tool events', () {
    final diag = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'diagnostic_raised',
        'key': 'diag.wallet.ceiling_exceeded',
        'detail_code': 'cap',
        'thread_id': 't1',
      }),
    ) as DiagnosticRaisedEvent;
    expect(
      (diag.key, diag.detailCode, diag.threadId),
      ('diag.wallet.ceiling_exceeded', 'cap', 't1'),
    );

    final voiceState = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'live_voice_state',
        'session_id': 's1',
        'state': 'connected',
        'detail': 'ok',
      }),
    ) as LiveVoiceStateEvent;
    expect(
      (voiceState.sessionId, voiceState.state, voiceState.detail),
      ('s1', 'connected', 'ok'),
    );

    final transcript = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'live_voice_transcript',
        'session_id': 's1',
        'role': 'user',
        'text': 'hello',
        'is_final': true,
      }),
    ) as LiveVoiceTranscriptEvent;
    expect(
      (transcript.role, transcript.text, transcript.isFinal),
      ('user', 'hello', true),
    );

    final audio = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'live_voice_audio',
        'session_id': 's1',
        'wav_base64': 'UklGRg==',
      }),
    ) as LiveVoiceAudioEvent;
    expect((audio.sessionId, audio.wavBase64), ('s1', 'UklGRg=='));

    final host = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'host_action_requested',
        'request_id': 'r1',
        'thread_id': 't1',
        'run_id': 'run1',
        'action_json': '{"op":"click"}',
      }),
    ) as HostActionRequestedEvent;
    expect(
      (host.requestId, host.runId, host.actionJson),
      ('r1', 'run1', '{"op":"click"}'),
    );

    final approval = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'tool_approval_requested',
        'thread_id': 't1',
        'run_id': 'run1',
        'call_id': 'c1',
        'tool_name': 'shell',
        'arguments_json': '{"cmd":"ls"}',
        'risk_tier': 'tier3_shell',
        'allowlist_prefix': 'ls',
      }),
    ) as ToolApprovalRequestedEvent;
    expect(
      (
        approval.callId,
        approval.toolName,
        approval.riskTier,
        approval.allowlistPrefix,
      ),
      ('c1', 'shell', 'tier3_shell', 'ls'),
    );

    final exec = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'tool_execution_updated',
        'thread_id': 't1',
        'run_id': 'run1',
        'call_id': 'c1',
        'tool_name': 'edit',
        'status': 'completed',
        'summary': 'edited',
        'output_text': 'ok',
        'diff_text': '+a',
        'checkpoint_id': 'cp1',
        'duration_ms': 45,
      }),
    ) as ToolExecutionUpdatedEvent;
    expect(
      (exec.status, exec.diffText, exec.checkpointId, exec.durationMs),
      ('completed', '+a', 'cp1', 45),
    );
  });

  test('BistreEvent.fromFrame decodes OTA, background task, goal, window, subagent, and context events', () {
    final ota = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'update_download_progress',
        'version': '2.8.0',
        'downloaded_bytes': 512,
        'total_bytes': 1024,
        'phase': 'verifying',
      }),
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
      _jsonFrame({
        'kind': 'goal_updated',
        'thread_id': 't1',
        'objective': 'ship',
        'status': 'verified',
        'completed': true,
        'summary': 'all green',
        'verification': 'tests',
        'check_count': 2,
        'max_checks': 5,
      }),
    ) as GoalUpdatedEvent;
    expect(
      (goal.objective, goal.completed, goal.checkCount, goal.maxChecks),
      ('ship', true, 2, 5),
    );

    final win = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'window_action_requested',
        'action': 'focus',
        'activation_token': 'tok',
      }),
    ) as WindowActionRequestedEvent;
    expect((win.action, win.activationToken), ('focus', 'tok'));

    expect(
      BistreEvent.fromFrame(_jsonFrame({'kind': 'event_stream_restored'})),
      isA<EventStreamRestoredEvent>(),
    );

    final subTx = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'subagent_transcript_updated',
        'thread_id': 't1',
        'parent_run_id': 'r0',
        'sub_run_id': 'r1',
        'role': 'assistant',
        'content': 'hello',
        'step_index': 3,
      }),
    ) as SubagentTranscriptUpdatedEvent;
    expect(
      (subTx.parentRunId, subTx.subRunId, subTx.stepIndex),
      ('r0', 'r1', 3),
    );

    final mailbox = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'subagent_mailbox_updated',
        'thread_id': 't1',
        'sub_run_id': 'r1',
        'seq': 7,
        'sender': 'user',
        'delivery_mode': 'interrupt',
        'consumed': true,
      }),
    ) as SubagentMailboxUpdatedEvent;
    expect(
      (mailbox.seq, mailbox.deliveryMode, mailbox.consumed),
      (7, 'interrupt', true),
    );

    final inv = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'context_state_invalidated',
        'thread_id': 't1',
        'domain': 'skills',
      }),
    ) as ContextStateInvalidatedEvent;
    expect((inv.threadId, inv.domain), ('t1', 'skills'));
  });

  test(
    'RunFinishedEvent decodes failed flag and defaults to false when omitted',
    () {
      final failed = BistreEvent.fromFrame(
        _jsonFrame({
          'kind': 'run_finished',
          'thread_id': 't1',
          'node_id': 'n1',
          'cancelled': false,
          'failed': true,
        }),
      ) as RunFinishedEvent;
      expect(
        (failed.threadId, failed.cancelled, failed.failed),
        ('t1', false, true),
      );

      final ok = BistreEvent.fromFrame(
        _jsonFrame({
          'kind': 'run_finished',
          'thread_id': 't1',
          'node_id': 'n2',
          'cancelled': false,
          'failed': false,
        }),
      ) as RunFinishedEvent;
      expect((ok.nodeId, ok.failed), ('n2', false));

      final legacy = BistreEvent.fromFrame(
        _jsonFrame({
          'kind': 'run_finished',
          'thread_id': 't1',
          'node_id': 'n3',
          'cancelled': true,
        }),
      ) as RunFinishedEvent;
      expect(
        (legacy.nodeId, legacy.cancelled, legacy.failed),
        ('n3', true, false),
      );
    },
  );

  test('decodeEngineEventJson isolates envelope event_seq from SubagentMailboxUpdated.seq and accepts concurrent subagents', () {
    final subA = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'subagent_mailbox_updated',
        'thread_id': 't1',
        'sub_run_id': 'sub-a',
        'seq': 10,
        'event_seq': 101,
        'daemon_epoch': 5,
        'sender': 'parent',
        'delivery_mode': 'queued',
        'consumed': false,
      }),
    ) as SubagentMailboxUpdatedEvent;
    final subB = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'subagent_mailbox_updated',
        'thread_id': 't1',
        'sub_run_id': 'sub-b',
        'seq': 1,
        'event_seq': 102,
        'daemon_epoch': 5,
        'sender': 'parent',
        'delivery_mode': 'queued',
        'consumed': false,
      }),
    ) as SubagentMailboxUpdatedEvent;
    final dupSubA = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'subagent_mailbox_updated',
        'thread_id': 't1',
        'sub_run_id': 'sub-a',
        'seq': 10,
        'event_seq': 101,
        'daemon_epoch': 5,
        'sender': 'parent',
        'delivery_mode': 'queued',
        'consumed': false,
      }),
    ) as SubagentMailboxUpdatedEvent;
    final nextEpoch = BistreEvent.fromFrame(
      _jsonFrame({
        'kind': 'subagent_mailbox_updated',
        'thread_id': 't1',
        'sub_run_id': 'sub-c',
        'seq': 1,
        'event_seq': 1,
        'daemon_epoch': 6,
        'sender': 'parent',
        'delivery_mode': 'queued',
        'consumed': false,
      }),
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

  test('obtainAndroidVaultKey preserves typed Keystore errors and EngineHealth vault state', () async {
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

    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(
        code: 'vault_key_permanently_invalidated',
        message: 'Biometric change invalidated key',
        details: <String, Object?>{'permanent': true},
      );
    });
    final perm = await obtainAndroidVaultKey(
      isAndroidOverride: true,
      channelOverride: channel,
    );
    final permFail = perm as AndroidVaultKeyFailure;
    expect(permFail.code, 'vault_key_permanently_invalidated');
    expect(permFail.permanent, isTrue);
    expect(permFail.diagnosticDetail, contains('permanent'));

    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(
        code: 'vault_key_transient_failure',
        message: 'Keystore temporarily locked',
        details: <String, Object?>{'permanent': false},
      );
    });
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
  });
}
