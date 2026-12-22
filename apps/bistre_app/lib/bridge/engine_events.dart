import 'dart:async';
import 'dart:convert';

import 'api.dart' as frb;
import 'engine_event_decoder.dart';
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

  static BistreEvent fromJson(Map<String, Object?> m) =>
      decodeEngineEventJson(m);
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
    this.chunks = const [],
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

final class SubagentTranscriptUpdatedEvent extends BistreEvent {
  const SubagentTranscriptUpdatedEvent({
    required this.threadId,
    required this.parentRunId,
    required this.subRunId,
    required this.role,
    required this.content,
    required this.stepIndex,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, parentRunId, subRunId, role, content;
  final int stepIndex;
}

final class SubagentMailboxUpdatedEvent extends BistreEvent {
  const SubagentMailboxUpdatedEvent({
    required this.threadId,
    required this.subRunId,
    required this.seq,
    required this.sender,
    required this.deliveryMode,
    required this.consumed,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String threadId, subRunId, sender, deliveryMode;
  final int seq;
  final bool consumed;
}

final class ContextStateInvalidatedEvent extends BistreEvent {
  const ContextStateInvalidatedEvent({
    this.threadId,
    required this.domain,
    super.eventSeq,
    super.daemonEpoch,
  });
  final String? threadId;
  final String domain;
}

int _eventSubSeq = 0;

/// Opens the FRB event stream and notifies Rust via `unsubscribeEvents` if the
/// latest active subscription is cancelled.
Stream<BistreEvent> openCancelableFrbEventStream() => wrapCancelableEventStream(
  () => frb.subscribeEvents().map(BistreEvent.fromFrame),
  frb.unsubscribeEvents,
);

/// Wraps a raw FRB event stream so cancelling the latest subscription notifies
/// the Rust side via [onLatestCancel] without firing for superseded streams.
Stream<BistreEvent> wrapCancelableEventStream(
  Stream<BistreEvent> Function() open,
  Future<void> Function() onLatestCancel,
) {
  final seq = ++_eventSubSeq;
  StreamSubscription<BistreEvent>? inner;
  late final StreamController<BistreEvent> ctrl;
  ctrl = StreamController<BistreEvent>(
    sync: true,
    onListen: () {
      inner = open().listen(
        ctrl.add,
        onError: ctrl.addError,
        onDone: ctrl.close,
      );
    },
    onPause: () => inner?.pause(),
    onResume: () => inner?.resume(),
    onCancel: () {
      if (_eventSubSeq == seq) {
        unawaited(
          onLatestCancel().catchError((Object e) {
            assert(e.toString().isNotEmpty);
          }),
        );
      }
      return inner?.cancel();
    },
  );
  return ctrl.stream;
}
