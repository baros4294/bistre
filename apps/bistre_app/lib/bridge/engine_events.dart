import 'dart:convert';

import 'api.dart' as frb;
import 'engine_harness_records.dart';
import 'engine_records.dart';

export 'engine_records.dart' show DeltaChunk;

/// Exhaustive Dart 3 sealed event hierarchy decoded from FRB event frames.
sealed class BistreEvent {
  const BistreEvent({this.eventSeq, this.daemonEpoch});

  /// Monotonic per-daemon sequence number when provided by the IPC envelope (`A-039`).
  final int? eventSeq;

  /// Daemon process/session epoch guarding sequence resets across restarts (`A-039`).
  final int? daemonEpoch;

  static BistreEvent fromFrame(frb.EventFrame frame) => switch (frame.kind) {
    0 => DeltaBatchEvent(
      threadId: frame.threadId,
      nodeId: frame.nodeId,
      textDelta: frame.text,
    ),
    1 => ThinkingDeltaEvent(
      threadId: frame.threadId,
      nodeId: frame.nodeId,
      delta: frame.text,
    ),
    3 => const EventsLaggedEvent(),
    _ => _decodeJsonEvent(frame.text),
  };

  static BistreEvent _decodeJsonEvent(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) return fromJson(decoded);
    } on FormatException {
      return const UnknownEngineEvent('malformed_json');
    }
    return const UnknownEngineEvent('non_object');
  }

  static BistreEvent fromJson(Map<String, Object?> m) {
    String s(String k, [String d = '']) => m[k] as String? ?? d;
    int n(String k, [int d = 0]) => (m[k] as num?)?.toInt() ?? d;
    bool b(String k) => m[k] as bool? ?? false;
    Map<String, Object?> obj(String k) =>
        (m[k] as Map<String, Object?>?) ?? const <String, Object?>{};
    final kind = s('kind', 'unknown');
    final seq = (m['seq'] as num?)?.toInt();
    final epoch = (m['daemon_epoch'] as num?)?.toInt();
    return switch (kind) {
      'run_started' => RunStartedEvent(
        threadId: s('thread_id'),
        nodeId: s('node_id'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'delta_batch' => _decodeDeltaBatch(m, seq: seq, epoch: epoch),
      'thinking_delta' => ThinkingDeltaEvent(
        threadId: s('thread_id'),
        nodeId: s('node_id'),
        delta: s('delta'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'run_finished' => RunFinishedEvent(
        threadId: s('thread_id'),
        nodeId: s('node_id'),
        cancelled: b('cancelled'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'run_state_changed' => RunStateChangedEvent(
        threadId: obj('run')['thread_id'] as String? ?? '',
        payloadJson: jsonEncode(obj('run')),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'steering_queue_changed' => SteeringQueueChangedEvent(
        threadId: s('thread_id'),
        pendingCount: n('pending_count'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'power_status_changed' => PowerStatusChangedEvent(
        payloadJson: jsonEncode(m['status'] ?? const <String, Object?>{}),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'node_committed' => NodeCommittedEvent(
        EngineNode.fromJson(obj('node')),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'draft_saved' => DraftSavedEvent(
        threadId: s('thread_id'),
        updatedAtMs: n('updated_at_ms'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'diagnostic_raised' => DiagnosticRaisedEvent(
        key: s('key', 'diag.internal.error'),
        detailCode: m['detail_code'] as String?,
        threadId: m['thread_id'] as String?,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'live_voice_state' => LiveVoiceStateEvent(
        sessionId: s('session_id'),
        state: s('state'),
        detail: m['detail'] as String?,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'live_voice_transcript' => LiveVoiceTranscriptEvent(
        sessionId: s('session_id'),
        role: s('role'),
        text: s('text'),
        isFinal: b('is_final'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'live_voice_audio' => LiveVoiceAudioEvent(
        sessionId: s('session_id'),
        wavBase64: s('wav_base64'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'host_action_requested' => HostActionRequestedEvent(
        requestId: s('request_id'),
        threadId: s('thread_id'),
        runId: s('run_id'),
        actionJson: s('action_json', '{}'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'tool_approval_requested' => ToolApprovalRequestedEvent(
        threadId: s('thread_id'),
        runId: s('run_id'),
        callId: s('call_id'),
        toolName: s('tool_name'),
        argumentsJson: s('arguments_json', '{}'),
        riskTier: s('risk_tier', 'tier2_external_side_effect'),
        allowlistPrefix: m['allowlist_prefix'] as String?,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'tool_execution_updated' => ToolExecutionUpdatedEvent(
        threadId: s('thread_id'),
        runId: s('run_id'),
        callId: s('call_id'),
        toolName: s('tool_name'),
        argumentsJson: s('arguments_json'),
        riskTier: s('risk_tier', 'tier0_read_only'),
        status: s('status'),
        summary: s('summary'),
        outputText: s('output_text'),
        diffText: m['diff_text'] as String?,
        checkpointId: m['checkpoint_id'] as String?,
        durationMs: n('duration_ms'),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'update_download_progress' => UpdateDownloadProgressEvent(
        UpdateDownloadProgress(
          version: s('version'),
          downloadedBytes: n('downloaded_bytes'),
          totalBytes: n('total_bytes'),
          phase: s('phase', 'downloading'),
        ),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'background_task_updated' => BackgroundTaskUpdatedEvent(
        EngineBackgroundTask.fromJson(obj('task')),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'goal_updated' => GoalUpdatedEvent(
        threadId: s('thread_id'),
        objective: s('objective'),
        status: s('status', 'active'),
        completed: b('completed'),
        summary: s('summary'),
        verification: s('verification'),
        checkCount: n('check_count'),
        maxChecks: n('max_checks', 3),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'window_action_requested' => WindowActionRequestedEvent(
        action: s('action'),
        activationToken: m['activation_token'] as String?,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'event_stream_restored' => EventStreamRestoredEvent(
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      _ => UnknownEngineEvent(kind, eventSeq: seq, daemonEpoch: epoch),
    };
  }

  static DeltaBatchEvent _decodeDeltaBatch(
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
}

final class RunStartedEvent extends BistreEvent {
  const RunStartedEvent({
    required this.threadId,
    required this.nodeId,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, nodeId;
}

final class DeltaBatchEvent extends BistreEvent {
  const DeltaBatchEvent({
    required this.threadId,
    required this.nodeId,
    required this.textDelta,
    this.chunks = const <DeltaChunk>[],
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, nodeId, textDelta;
  final List<DeltaChunk> chunks;
  List<DeltaChunk> get effectiveChunks => chunks.isNotEmpty
      ? chunks
      : (textDelta.isEmpty && nodeId.isEmpty
            ? const <DeltaChunk>[]
            : <DeltaChunk>[DeltaChunk(nodeId: nodeId, textDelta: textDelta)]);
}

final class ThinkingDeltaEvent extends BistreEvent {
  const ThinkingDeltaEvent({
    required this.threadId,
    required this.nodeId,
    required this.delta,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, nodeId, delta;
}

final class RunFinishedEvent extends BistreEvent {
  const RunFinishedEvent({
    required this.threadId,
    required this.nodeId,
    required this.cancelled,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, nodeId;
  final bool cancelled;
}

final class RunStateChangedEvent extends BistreEvent {
  const RunStateChangedEvent({
    required this.threadId,
    required this.payloadJson,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, payloadJson;
}

final class SteeringQueueChangedEvent extends BistreEvent {
  const SteeringQueueChangedEvent({
    required this.threadId,
    required this.pendingCount,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId;
  final int pendingCount;
}

final class PowerStatusChangedEvent extends BistreEvent {
  const PowerStatusChangedEvent({
    required this.payloadJson,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String payloadJson;
}

final class NodeCommittedEvent extends BistreEvent {
  const NodeCommittedEvent(this.node, {super.eventSeq, super.daemonEpoch});
  final EngineNode node;
}

final class EventsLaggedEvent extends BistreEvent {
  const EventsLaggedEvent({super.eventSeq, super.daemonEpoch});
}

final class LiveVoiceStateEvent extends BistreEvent {
  const LiveVoiceStateEvent({
    required this.sessionId,
    required this.state,
    this.detail,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String sessionId, state;
  final String? detail;
}

final class LiveVoiceTranscriptEvent extends BistreEvent {
  const LiveVoiceTranscriptEvent({
    required this.sessionId,
    required this.role,
    required this.text,
    required this.isFinal,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String sessionId, role, text;
  final bool isFinal;
}

final class LiveVoiceAudioEvent extends BistreEvent {
  const LiveVoiceAudioEvent({
    required this.sessionId,
    required this.wavBase64,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String sessionId, wavBase64;
}

final class HostActionRequestedEvent extends BistreEvent {
  const HostActionRequestedEvent({
    required this.requestId,
    required this.threadId,
    required this.runId,
    required this.actionJson,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String requestId, threadId, runId, actionJson;
}

final class ToolApprovalRequestedEvent extends BistreEvent {
  const ToolApprovalRequestedEvent({
    required this.threadId,
    required this.runId,
    required this.callId,
    required this.toolName,
    required this.argumentsJson,
    required this.riskTier,
    this.allowlistPrefix,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, runId, callId, toolName, argumentsJson, riskTier;
  final String? allowlistPrefix;
}

final class ToolExecutionUpdatedEvent extends BistreEvent {
  const ToolExecutionUpdatedEvent({
    required this.threadId,
    required this.runId,
    required this.callId,
    required this.toolName,
    this.argumentsJson = '',
    required this.riskTier,
    required this.status,
    required this.summary,
    required this.outputText,
    this.diffText,
    this.checkpointId,
    this.durationMs = 0,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, runId, callId, toolName, argumentsJson, riskTier;
  final String status, summary, outputText;
  final String? diffText, checkpointId;
  final int durationMs;
}

final class UnknownEngineEvent extends BistreEvent {
  const UnknownEngineEvent(this.kind, {super.eventSeq, super.daemonEpoch});
  final String kind;
}

final class DraftSavedEvent extends BistreEvent {
  const DraftSavedEvent({
    required this.threadId,
    required this.updatedAtMs,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId;
  final int updatedAtMs;
}

final class DiagnosticRaisedEvent extends BistreEvent {
  const DiagnosticRaisedEvent({
    required this.key,
    this.detailCode,
    this.threadId,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String key;
  final String? detailCode, threadId;
}

final class WindowActionRequestedEvent extends BistreEvent {
  const WindowActionRequestedEvent({
    required this.action,
    this.activationToken,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String action;
  final String? activationToken;
}

final class EventStreamRestoredEvent extends BistreEvent {
  const EventStreamRestoredEvent({super.eventSeq, super.daemonEpoch});
}

final class UpdateDownloadProgressEvent extends BistreEvent {
  const UpdateDownloadProgressEvent(
    this.progress, {
    super.eventSeq,
    super.daemonEpoch,
  });
  final UpdateDownloadProgress progress;
}

final class BackgroundTaskUpdatedEvent extends BistreEvent {
  const BackgroundTaskUpdatedEvent(
    this.task, {
    super.eventSeq,
    super.daemonEpoch,
  });
  final EngineBackgroundTask task;
}

final class GoalUpdatedEvent extends BistreEvent {
  const GoalUpdatedEvent({
    required this.threadId,
    required this.objective,
    required this.status,
    required this.completed,
    required this.summary,
    required this.verification,
    required this.checkCount,
    required this.maxChecks,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, objective, status, summary, verification;
  final bool completed;
  final int checkCount, maxChecks;
}
