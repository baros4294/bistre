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
    final kind = m['kind'] as String? ?? 'unknown';
    final seq = (m['seq'] as num?)?.toInt();
    final epoch = (m['daemon_epoch'] as num?)?.toInt();
    return switch (kind) {
      'run_started' => RunStartedEvent(
        threadId: m['thread_id'] as String? ?? '',
        nodeId: m['node_id'] as String? ?? '',
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'delta_batch' => _decodeDeltaBatch(m, seq: seq, epoch: epoch),
      'thinking_delta' => ThinkingDeltaEvent(
        threadId: m['thread_id'] as String? ?? '',
        nodeId: m['node_id'] as String? ?? '',
        delta: m['delta'] as String? ?? '',
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'run_finished' => RunFinishedEvent(
        threadId: m['thread_id'] as String? ?? '',
        nodeId: m['node_id'] as String? ?? '',
        cancelled: m['cancelled'] as bool? ?? false,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'run_state_changed' => _decodeRunStateChanged(m, seq: seq, epoch: epoch),
      'steering_queue_changed' => SteeringQueueChangedEvent(
        threadId: m['thread_id'] as String? ?? '',
        pendingCount: (m['pending_count'] as num?)?.toInt() ?? 0,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'power_status_changed' => PowerStatusChangedEvent(
        payloadJson: jsonEncode(m['status'] ?? const <String, Object?>{}),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'node_committed' => NodeCommittedEvent(
        EngineNode.fromJson(
          (m['node'] as Map<String, Object?>?) ?? const <String, Object?>{},
        ),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'draft_saved' => DraftSavedEvent(
        threadId: m['thread_id'] as String? ?? '',
        updatedAtMs: (m['updated_at_ms'] as num?)?.toInt() ?? 0,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'diagnostic_raised' => DiagnosticRaisedEvent(
        key: m['key'] as String? ?? 'diag.internal.error',
        detailCode: m['detail_code'] as String?,
        threadId: m['thread_id'] as String?,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'live_voice_state' => LiveVoiceStateEvent(
        sessionId: m['session_id'] as String? ?? '',
        state: m['state'] as String? ?? '',
        detail: m['detail'] as String?,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'live_voice_transcript' => LiveVoiceTranscriptEvent(
        sessionId: m['session_id'] as String? ?? '',
        role: m['role'] as String? ?? '',
        text: m['text'] as String? ?? '',
        isFinal: m['is_final'] as bool? ?? false,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'live_voice_audio' => LiveVoiceAudioEvent(
        sessionId: m['session_id'] as String? ?? '',
        wavBase64: m['wav_base64'] as String? ?? '',
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'host_action_requested' => HostActionRequestedEvent(
        requestId: m['request_id'] as String? ?? '',
        threadId: m['thread_id'] as String? ?? '',
        runId: m['run_id'] as String? ?? '',
        actionJson: m['action_json'] as String? ?? '{}',
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'tool_approval_requested' => ToolApprovalRequestedEvent(
        threadId: m['thread_id'] as String? ?? '',
        runId: m['run_id'] as String? ?? '',
        callId: m['call_id'] as String? ?? '',
        toolName: m['tool_name'] as String? ?? '',
        argumentsJson: m['arguments_json'] as String? ?? '{}',
        riskTier: m['risk_tier'] as String? ?? 'tier2_external_side_effect',
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'tool_execution_updated' => ToolExecutionUpdatedEvent(
        threadId: m['thread_id'] as String? ?? '',
        runId: m['run_id'] as String? ?? '',
        callId: m['call_id'] as String? ?? '',
        toolName: m['tool_name'] as String? ?? '',
        argumentsJson: m['arguments_json'] as String? ?? '',
        riskTier: m['risk_tier'] as String? ?? 'tier0_read_only',
        status: m['status'] as String? ?? '',
        summary: m['summary'] as String? ?? '',
        outputText: m['output_text'] as String? ?? '',
        diffText: m['diff_text'] as String?,
        checkpointId: m['checkpoint_id'] as String?,
        durationMs: (m['duration_ms'] as num?)?.toInt() ?? 0,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'update_download_progress' => UpdateDownloadProgressEvent(
        UpdateDownloadProgress(
          version: m['version'] as String? ?? '',
          downloadedBytes: (m['downloaded_bytes'] as num?)?.toInt() ?? 0,
          totalBytes: (m['total_bytes'] as num?)?.toInt() ?? 0,
          phase: m['phase'] as String? ?? 'downloading',
        ),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'background_task_updated' => BackgroundTaskUpdatedEvent(
        EngineBackgroundTask.fromJson(
          (m['task'] as Map<String, Object?>?) ?? const <String, Object?>{},
        ),
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'goal_updated' => GoalUpdatedEvent(
        threadId: m['thread_id'] as String? ?? '',
        objective: m['objective'] as String? ?? '',
        status: m['status'] as String? ?? 'active',
        completed: m['completed'] as bool? ?? false,
        summary: m['summary'] as String? ?? '',
        verification: m['verification'] as String? ?? '',
        checkCount: (m['check_count'] as num?)?.toInt() ?? 0,
        maxChecks: (m['max_checks'] as num?)?.toInt() ?? 3,
        eventSeq: seq,
        daemonEpoch: epoch,
      ),
      'window_action_requested' => WindowActionRequestedEvent(
        action: m['action'] as String? ?? '',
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

  static RunStateChangedEvent _decodeRunStateChanged(
    Map<String, Object?> m, {
    int? seq,
    int? epoch,
  }) {
    final run =
        (m['run'] as Map<String, Object?>?) ?? const <String, Object?>{};
    return RunStateChangedEvent(
      threadId: run['thread_id'] as String? ?? '',
      payloadJson: jsonEncode(run),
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
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, runId, callId, toolName, argumentsJson, riskTier;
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
