import 'dart:convert';

import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';

/// Decodes JSON `EngineEvent` payloads into typed [BistreEvent] variants.
BistreEvent decodeEngineEventJson(Map<String, Object?> m) {
  final kind = _s(m, 'kind', 'unknown');
  final seq = (m['seq'] as num?)?.toInt();
  final epoch = (m['daemon_epoch'] as num?)?.toInt();
  return _decodeCoreEvent(kind, m, seq: seq, epoch: epoch) ??
      _decodeAgentEvent(kind, m, seq: seq, epoch: epoch) ??
      UnknownEngineEvent(kind, eventSeq: seq, daemonEpoch: epoch);
}

String _s(Map<String, Object?> m, String k, [String d = '']) =>
    m[k] as String? ?? d;

int _n(Map<String, Object?> m, String k, [int d = 0]) =>
    (m[k] as num?)?.toInt() ?? d;

bool _b(Map<String, Object?> m, String k) => m[k] as bool? ?? false;

Map<String, Object?> _obj(Map<String, Object?> m, String k) =>
    (m[k] as Map<String, Object?>?) ?? const <String, Object?>{};

BistreEvent? _decodeCoreEvent(
  String kind,
  Map<String, Object?> m, {
  int? seq,
  int? epoch,
}) => switch (kind) {
  'run_started' => RunStartedEvent(
    threadId: _s(m, 'thread_id'),
    nodeId: _s(m, 'node_id'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'delta_batch' => _decodeDeltaBatch(m, seq: seq, epoch: epoch),
  'thinking_delta' => ThinkingDeltaEvent(
    threadId: _s(m, 'thread_id'),
    nodeId: _s(m, 'node_id'),
    delta: _s(m, 'delta'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'run_finished' => RunFinishedEvent(
    threadId: _s(m, 'thread_id'),
    nodeId: _s(m, 'node_id'),
    cancelled: _b(m, 'cancelled'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'run_state_changed' => RunStateChangedEvent(
    threadId: _obj(m, 'run')['thread_id'] as String? ?? '',
    payloadJson: jsonEncode(_obj(m, 'run')),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'steering_queue_changed' => SteeringQueueChangedEvent(
    threadId: _s(m, 'thread_id'),
    pendingCount: _n(m, 'pending_count'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'power_status_changed' => PowerStatusChangedEvent(
    payloadJson: jsonEncode(m['status'] ?? const <String, Object?>{}),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'node_committed' => NodeCommittedEvent(
    EngineNode.fromJson(_obj(m, 'node')),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'draft_saved' => DraftSavedEvent(
    threadId: _s(m, 'thread_id'),
    updatedAtMs: _n(m, 'updated_at_ms'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'diagnostic_raised' => DiagnosticRaisedEvent(
    key: _s(m, 'key', 'diag.internal.error'),
    detailCode: m['detail_code'] as String?,
    threadId: m['thread_id'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'live_voice_state' => LiveVoiceStateEvent(
    sessionId: _s(m, 'session_id'),
    state: _s(m, 'state'),
    detail: m['detail'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'live_voice_transcript' => LiveVoiceTranscriptEvent(
    sessionId: _s(m, 'session_id'),
    role: _s(m, 'role'),
    text: _s(m, 'text'),
    isFinal: _b(m, 'is_final'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'live_voice_audio' => LiveVoiceAudioEvent(
    sessionId: _s(m, 'session_id'),
    wavBase64: _s(m, 'wav_base64'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  _ => null,
};

BistreEvent? _decodeAgentEvent(
  String kind,
  Map<String, Object?> m, {
  int? seq,
  int? epoch,
}) => switch (kind) {
  'host_action_requested' => HostActionRequestedEvent(
    requestId: _s(m, 'request_id'),
    threadId: _s(m, 'thread_id'),
    runId: _s(m, 'run_id'),
    actionJson: _s(m, 'action_json', '{}'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'tool_approval_requested' => ToolApprovalRequestedEvent(
    threadId: _s(m, 'thread_id'),
    runId: _s(m, 'run_id'),
    callId: _s(m, 'call_id'),
    toolName: _s(m, 'tool_name'),
    argumentsJson: _s(m, 'arguments_json', '{}'),
    riskTier: _s(m, 'risk_tier', 'tier2_external_side_effect'),
    allowlistPrefix: m['allowlist_prefix'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'tool_execution_updated' => ToolExecutionUpdatedEvent(
    threadId: _s(m, 'thread_id'),
    runId: _s(m, 'run_id'),
    callId: _s(m, 'call_id'),
    toolName: _s(m, 'tool_name'),
    argumentsJson: _s(m, 'arguments_json'),
    riskTier: _s(m, 'risk_tier', 'tier0_read_only'),
    status: _s(m, 'status'),
    summary: _s(m, 'summary'),
    outputText: _s(m, 'output_text'),
    diffText: m['diff_text'] as String?,
    checkpointId: m['checkpoint_id'] as String?,
    durationMs: _n(m, 'duration_ms'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'update_download_progress' => UpdateDownloadProgressEvent(
    UpdateDownloadProgress(
      version: _s(m, 'version'),
      downloadedBytes: _n(m, 'downloaded_bytes'),
      totalBytes: _n(m, 'total_bytes'),
      phase: _s(m, 'phase', 'downloading'),
    ),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'background_task_updated' => BackgroundTaskUpdatedEvent(
    EngineBackgroundTask.fromJson(_obj(m, 'task')),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'goal_updated' => GoalUpdatedEvent(
    threadId: _s(m, 'thread_id'),
    objective: _s(m, 'objective'),
    status: _s(m, 'status', 'active'),
    completed: _b(m, 'completed'),
    summary: _s(m, 'summary'),
    verification: _s(m, 'verification'),
    checkCount: _n(m, 'check_count'),
    maxChecks: _n(m, 'max_checks', 3),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'window_action_requested' => WindowActionRequestedEvent(
    action: _s(m, 'action'),
    activationToken: m['activation_token'] as String?,
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'event_stream_restored' => EventStreamRestoredEvent(
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'subagent_transcript_updated' => SubagentTranscriptUpdatedEvent(
    threadId: _s(m, 'thread_id'),
    parentRunId: _s(m, 'parent_run_id'),
    subRunId: _s(m, 'sub_run_id'),
    role: _s(m, 'role', 'assistant'),
    content: _s(m, 'content'),
    stepIndex: _n(m, 'step_index'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'subagent_mailbox_updated' => SubagentMailboxUpdatedEvent(
    threadId: _s(m, 'thread_id'),
    subRunId: _s(m, 'sub_run_id'),
    seq: _n(m, 'seq'),
    sender: _s(m, 'sender'),
    deliveryMode: _s(m, 'delivery_mode', 'queued'),
    consumed: _b(m, 'consumed'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  'context_state_invalidated' => ContextStateInvalidatedEvent(
    threadId: m['thread_id'] as String?,
    domain: _s(m, 'domain'),
    eventSeq: seq,
    daemonEpoch: epoch,
  ),
  _ => null,
};

DeltaBatchEvent _decodeDeltaBatch(
  Map<String, Object?> m, {
  int? seq,
  int? epoch,
}) {
  final chunks = DeltaChunk.coalesceFromJson(m['chunks']);
  final first = chunks.isEmpty ? null : chunks.first;
  return DeltaBatchEvent(
    threadId: m['thread_id'] as String? ?? '',
    nodeId: first?.nodeId ?? '',
    textDelta: first?.textDelta ?? '',
    chunks: chunks,
    eventSeq: seq,
    daemonEpoch: epoch,
  );
}
