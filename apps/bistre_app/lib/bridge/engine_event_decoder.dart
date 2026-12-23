import 'dart:convert';

import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_settings_record.dart';

Map<String, Object?> _obj(Map<String, Object?> m, String k) =>
    (m[k] as Map<String, Object?>?) ?? const <String, Object?>{};

typedef _EvtDecoder = BistreEvent Function(
  Map<String, Object?> m,
  EventEnvelope env,
);

/// Decodes JSON `EngineEvent` payloads into typed [BistreEvent] variants.
BistreEvent decodeEngineEventJson(Map<String, Object?> m) {
  final kind = jsonStr(m, 'kind', 'unknown');
  final env = (
    seq: jsonOptInt(m, 'event_seq'),
    epoch: jsonOptInt(m, 'daemon_epoch'),
  );
  final decode = _eventDecoders[kind];
  return decode != null
      ? decode(m, env)
      : UnknownEngineEvent(kind, envelope: env);
}

final Map<String, _EvtDecoder> _eventDecoders = {
  'run_started': (m, env) => RunStartedEvent(
    threadId: jsonStr(m, 'thread_id'),
    nodeId: jsonStr(m, 'node_id'),
    envelope: env,
  ),
  'delta_batch': (m, env) {
    final chunks = DeltaChunk.coalesceFromJson(m['chunks']);
    final first = chunks.firstOrNull;
    return DeltaBatchEvent(
      threadId: jsonStr(m, 'thread_id'),
      nodeId: first?.nodeId ?? '',
      textDelta: first?.textDelta ?? '',
      chunks: chunks,
      envelope: env,
    );
  },
  'thinking_delta': (m, env) => ThinkingDeltaEvent(
    threadId: jsonStr(m, 'thread_id'),
    nodeId: jsonStr(m, 'node_id'),
    delta: jsonStr(m, 'delta'),
    envelope: env,
  ),
  'run_finished': (m, env) => RunFinishedEvent(
    threadId: jsonStr(m, 'thread_id'),
    nodeId: jsonStr(m, 'node_id'),
    cancelled: jsonBool(m, 'cancelled'),
    failed: jsonBool(m, 'failed'),
    envelope: env,
  ),
  'run_state_changed': (m, env) => RunStateChangedEvent(
    threadId: jsonStr(_obj(m, 'run'), 'thread_id'),
    payloadJson: jsonEncode(_obj(m, 'run')),
    envelope: env,
  ),
  'steering_queue_changed': (m, env) => SteeringQueueChangedEvent(
    threadId: jsonStr(m, 'thread_id'),
    pendingCount: jsonInt(m, 'pending_count'),
    envelope: env,
  ),
  'power_status_changed': (m, env) => PowerStatusChangedEvent(
    payloadJson: jsonEncode(m['status'] ?? const <String, Object?>{}),
    envelope: env,
  ),
  'node_committed': (m, env) =>
      NodeCommittedEvent(EngineNode.fromJson(_obj(m, 'node')), envelope: env),
  'draft_saved': (m, env) => DraftSavedEvent(
    threadId: jsonStr(m, 'thread_id'),
    updatedAtMs: jsonInt(m, 'updated_at_ms'),
    envelope: env,
  ),
  'diagnostic_raised': (m, env) => DiagnosticRaisedEvent(
    key: jsonStr(m, 'key', 'diag.internal.error'),
    detailCode: m['detail_code'] as String?,
    threadId: m['thread_id'] as String?,
    envelope: env,
  ),
  'live_voice_state': (m, env) => LiveVoiceStateEvent(
    sessionId: jsonStr(m, 'session_id'),
    state: jsonStr(m, 'state'),
    detail: m['detail'] as String?,
    envelope: env,
  ),
  'live_voice_transcript': (m, env) => LiveVoiceTranscriptEvent(
    sessionId: jsonStr(m, 'session_id'),
    role: jsonStr(m, 'role'),
    text: jsonStr(m, 'text'),
    isFinal: jsonBool(m, 'is_final'),
    envelope: env,
  ),
  'live_voice_audio': (m, env) => LiveVoiceAudioEvent(
    sessionId: jsonStr(m, 'session_id'),
    wavBase64: jsonStr(m, 'wav_base64'),
    envelope: env,
  ),
  'host_action_requested': (m, env) => HostActionRequestedEvent(
    requestId: jsonStr(m, 'request_id'),
    threadId: jsonStr(m, 'thread_id'),
    runId: jsonStr(m, 'run_id'),
    actionJson: jsonStr(m, 'action_json', '{}'),
    envelope: env,
  ),
  'tool_approval_requested': (m, env) => ToolApprovalRequestedEvent(
    threadId: jsonStr(m, 'thread_id'),
    runId: jsonStr(m, 'run_id'),
    callId: jsonStr(m, 'call_id'),
    toolName: jsonStr(m, 'tool_name'),
    argumentsJson: jsonStr(m, 'arguments_json', '{}'),
    riskTier: jsonStr(m, 'risk_tier', 'tier2_external_side_effect'),
    allowlistPrefix: m['allowlist_prefix'] as String?,
    envelope: env,
  ),
  'tool_execution_updated': (m, env) => ToolExecutionUpdatedEvent(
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
    envelope: env,
  ),
  'update_download_progress': (m, env) => UpdateDownloadProgressEvent(
    UpdateDownloadProgress(
      version: jsonStr(m, 'version'),
      downloadedBytes: jsonInt(m, 'downloaded_bytes'),
      totalBytes: jsonInt(m, 'total_bytes'),
      phase: jsonStr(m, 'phase', 'downloading'),
    ),
    envelope: env,
  ),
  'background_task_updated': (m, env) => BackgroundTaskUpdatedEvent(
    EngineBackgroundTask.fromJson(_obj(m, 'task')),
    envelope: env,
  ),
  'goal_updated': (m, env) => GoalUpdatedEvent(
    threadId: jsonStr(m, 'thread_id'),
    objective: jsonStr(m, 'objective'),
    status: jsonStr(m, 'status', 'active'),
    completed: jsonBool(m, 'completed'),
    summary: jsonStr(m, 'summary'),
    verification: jsonStr(m, 'verification'),
    checkCount: jsonInt(m, 'check_count'),
    maxChecks: jsonInt(m, 'max_checks', 3),
    envelope: env,
  ),
  'window_action_requested': (m, env) => WindowActionRequestedEvent(
    action: jsonStr(m, 'action'),
    activationToken: m['activation_token'] as String?,
    envelope: env,
  ),
  'event_stream_restored': (_, env) => EventStreamRestoredEvent(envelope: env),
  'subagent_transcript_updated': (m, env) => SubagentTranscriptUpdatedEvent(
    threadId: jsonStr(m, 'thread_id'),
    parentRunId: jsonStr(m, 'parent_run_id'),
    subRunId: jsonStr(m, 'sub_run_id'),
    role: jsonStr(m, 'role', 'assistant'),
    content: jsonStr(m, 'content'),
    stepIndex: jsonInt(m, 'step_index'),
    envelope: env,
  ),
  'subagent_mailbox_updated': (m, env) => SubagentMailboxUpdatedEvent(
    threadId: jsonStr(m, 'thread_id'),
    subRunId: jsonStr(m, 'sub_run_id'),
    seq: jsonInt(m, 'seq'),
    sender: jsonStr(m, 'sender'),
    deliveryMode: jsonStr(m, 'delivery_mode', 'queued'),
    consumed: jsonBool(m, 'consumed'),
    envelope: env,
  ),
  'context_state_invalidated': (m, env) => ContextStateInvalidatedEvent(
    threadId: m['thread_id'] as String?,
    domain: jsonStr(m, 'domain'),
    envelope: env,
  ),
};
