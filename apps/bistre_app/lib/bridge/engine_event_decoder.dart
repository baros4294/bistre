import 'dart:convert';

import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_settings_record.dart';

Map<String, Object?> _obj(Map<String, Object?> m, String k) =>
    (m[k] as Map<String, Object?>?) ?? const <String, Object?>{};

typedef _EvtDecoder = BistreEvent Function(
  Map<String, Object?> m,
  int? seq,
  int? epoch,
);

/// Decodes JSON `EngineEvent` payloads into typed [BistreEvent] variants.
BistreEvent decodeEngineEventJson(Map<String, Object?> m) {
  final kind = jsonStr(m, 'kind', 'unknown');
  final seq = jsonOptInt(m, 'seq'), epoch = jsonOptInt(m, 'daemon_epoch');
  final decode = _eventDecoders[kind];
  return decode != null
      ? decode(m, seq, epoch)
      : UnknownEngineEvent(kind, eventSeq: seq, daemonEpoch: epoch);
}

final Map<String, _EvtDecoder> _eventDecoders = {
  'run_started': (m, seq, epoch) => RunStartedEvent(
    threadId: jsonStr(m, 'thread_id'),
    nodeId: jsonStr(m, 'node_id'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'delta_batch': (m, seq, epoch) {
    final chunks = DeltaChunk.coalesceFromJson(m['chunks']);
    final first = chunks.firstOrNull;
    return DeltaBatchEvent(
      threadId: jsonStr(m, 'thread_id'),
      nodeId: first?.nodeId ?? '',
      textDelta: first?.textDelta ?? '',
      chunks: chunks,
      eventSeq: seq,
      daemonEpoch: epoch,
    );
  },
  'thinking_delta': (m, seq, epoch) => ThinkingDeltaEvent(
    threadId: jsonStr(m, 'thread_id'),
    nodeId: jsonStr(m, 'node_id'),
    delta: jsonStr(m, 'delta'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'run_finished': (m, seq, epoch) => RunFinishedEvent(
    threadId: jsonStr(m, 'thread_id'),
    nodeId: jsonStr(m, 'node_id'),
    cancelled: jsonBool(m, 'cancelled'),
    failed: jsonBool(m, 'failed'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'run_state_changed': (m, seq, epoch) => RunStateChangedEvent(
    threadId: jsonStr(_obj(m, 'run'), 'thread_id'),
    payloadJson: jsonEncode(_obj(m, 'run')),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'steering_queue_changed': (m, seq, epoch) => SteeringQueueChangedEvent(
    threadId: jsonStr(m, 'thread_id'),
    pendingCount: jsonInt(m, 'pending_count'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'power_status_changed': (m, seq, epoch) => PowerStatusChangedEvent(
    payloadJson: jsonEncode(m['status'] ?? const <String, Object?>{}),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'node_committed': (m, seq, epoch) => NodeCommittedEvent(
    EngineNode.fromJson(_obj(m, 'node')),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'draft_saved': (m, seq, epoch) => DraftSavedEvent(
    threadId: jsonStr(m, 'thread_id'),
    updatedAtMs: jsonInt(m, 'updated_at_ms'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'diagnostic_raised': (m, seq, epoch) => DiagnosticRaisedEvent(
    key: jsonStr(m, 'key', 'diag.internal.error'),
    detailCode: m['detail_code'] as String?,
    threadId: m['thread_id'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'live_voice_state': (m, seq, epoch) => LiveVoiceStateEvent(
    sessionId: jsonStr(m, 'session_id'),
    state: jsonStr(m, 'state'),
    detail: m['detail'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'live_voice_transcript': (m, seq, epoch) => LiveVoiceTranscriptEvent(
    sessionId: jsonStr(m, 'session_id'),
    role: jsonStr(m, 'role'),
    text: jsonStr(m, 'text'),
    isFinal: jsonBool(m, 'is_final'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'live_voice_audio': (m, seq, epoch) => LiveVoiceAudioEvent(
    sessionId: jsonStr(m, 'session_id'),
    wavBase64: jsonStr(m, 'wav_base64'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'host_action_requested': (m, seq, epoch) => HostActionRequestedEvent(
    requestId: jsonStr(m, 'request_id'),
    threadId: jsonStr(m, 'thread_id'),
    runId: jsonStr(m, 'run_id'),
    actionJson: jsonStr(m, 'action_json', '{}'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'tool_approval_requested': (m, seq, epoch) => ToolApprovalRequestedEvent(
    threadId: jsonStr(m, 'thread_id'),
    runId: jsonStr(m, 'run_id'),
    callId: jsonStr(m, 'call_id'),
    toolName: jsonStr(m, 'tool_name'),
    argumentsJson: jsonStr(m, 'arguments_json', '{}'),
    riskTier: jsonStr(m, 'risk_tier', 'tier2_external_side_effect'),
    allowlistPrefix: m['allowlist_prefix'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'tool_execution_updated': (m, seq, epoch) => ToolExecutionUpdatedEvent(
    threadId: jsonStr(m, 'thread_id'),
    runId: jsonStr(m, 'run_id'),
    callId: jsonStr(m, 'call_id'),
    toolName: jsonStr(m, 'tool_name'),
    argumentsJson: jsonStr(m, 'arguments_json'),
    riskTier: jsonStr(m, 'risk_tier', 'tier0_read_only'),
    status: jsonStr(m, 'status'),
    summary: jsonStr(m, 'summary'),
    outputText: jsonStr(m, 'output_text'),
    diffText: m['diff_text'] as String?,
    checkpointId: m['checkpoint_id'] as String?,
    durationMs: jsonInt(m, 'duration_ms'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'update_download_progress': (m, seq, epoch) => UpdateDownloadProgressEvent(
    UpdateDownloadProgress(
      version: jsonStr(m, 'version'),
      downloadedBytes: jsonInt(m, 'downloaded_bytes'),
      totalBytes: jsonInt(m, 'total_bytes'),
      phase: jsonStr(m, 'phase', 'downloading'),
    ),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'background_task_updated': (m, seq, epoch) => BackgroundTaskUpdatedEvent(
    EngineBackgroundTask.fromJson(_obj(m, 'task')),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'goal_updated': (m, seq, epoch) => GoalUpdatedEvent(
    threadId: jsonStr(m, 'thread_id'),
    objective: jsonStr(m, 'objective'),
    status: jsonStr(m, 'status', 'active'),
    completed: jsonBool(m, 'completed'),
    summary: jsonStr(m, 'summary'),
    verification: jsonStr(m, 'verification'),
    checkCount: jsonInt(m, 'check_count'),
    maxChecks: jsonInt(m, 'max_checks', 3),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'window_action_requested': (m, seq, epoch) => WindowActionRequestedEvent(
    action: jsonStr(m, 'action'),
    activationToken: m['activation_token'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'event_stream_restored': (_, seq, epoch) =>
      EventStreamRestoredEvent(eventSeq: seq, daemonEpoch: epoch),
  'subagent_transcript_updated': (m, seq, epoch) =>
      SubagentTranscriptUpdatedEvent(
        threadId: jsonStr(m, 'thread_id'),
        parentRunId: jsonStr(m, 'parent_run_id'),
        subRunId: jsonStr(m, 'sub_run_id'),
        role: jsonStr(m, 'role', 'assistant'),
        content: jsonStr(m, 'content'),
        stepIndex: jsonInt(m, 'step_index'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
  'subagent_mailbox_updated': (m, seq, epoch) => SubagentMailboxUpdatedEvent(
    threadId: jsonStr(m, 'thread_id'),
    subRunId: jsonStr(m, 'sub_run_id'),
    seq: jsonInt(m, 'seq'),
    sender: jsonStr(m, 'sender'),
    deliveryMode: jsonStr(m, 'delivery_mode', 'queued'),
    consumed: jsonBool(m, 'consumed'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'context_state_invalidated': (m, seq, epoch) => ContextStateInvalidatedEvent(
    threadId: m['thread_id'] as String?,
    domain: jsonStr(m, 'domain'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
};
