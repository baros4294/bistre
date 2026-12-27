import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'snapshot_bin_fields.dart';

/// Decodes compact little-endian binary `EventFrame` (`kind = 4`) payloads for
/// all non-delta `EngineEvent` variants without intermediate JSON maps.
BistreEvent decodeEngineEventBin(Uint8List bytes) {
  final r = BinReader(bytes)..expectVersion(1);
  final opcode = r.readU8();
  final env = (seq: r.readOptU64(), epoch: r.readOptU64());
  final event = switch (opcode) {
    1 => RunStartedEvent(
      threadId: r.readString(),
      nodeId: r.readString(),
      envelope: env,
    ),
    2 => _readRunFinished(r, env),
    3 => NodeCommittedEvent(_readProjectedNode(r), envelope: env),
    4 => _readToolExecutionUpdated(r, env),
    5 => DiagnosticRaisedEvent(
      key: r.readString(),
      detailCode: r.readOptString(),
      envelope: env,
    ),
    6 => DraftSavedEvent(
      threadId: r.readString(),
      updatedAtMs: r.readI64(),
      envelope: env,
    ),
    7 => SteeringQueueChangedEvent(
      threadId: r.readString(),
      pendingCount: r.readU32(),
      envelope: env,
    ),
    8 => ContextStateInvalidatedEvent(
      threadId: r.readOptString(),
      domain: r.readString(),
      envelope: env,
    ),
    9 => EventStreamRestoredEvent(envelope: env),
    10 => BackgroundTaskUpdatedEvent(readBackgroundTaskBin(r), envelope: env),
    _ => _readColdEvent(r, opcode, env),
  };
  r.finish();
  return event;
}

BistreEvent _readColdEvent(BinReader r, int opcode, EventEnvelope env) =>
    switch (opcode) {
      11 => ToolApprovalRequestedEvent(
        threadId: r.readString(),
        runId: r.readString(),
        callId: r.readString(),
        toolName: r.readString(),
        argumentsJson: r.readString(),
        riskTier: _readRiskTier(r),
        allowlistPrefix: r.readOptString(),
        envelope: env,
      ),
      12 => GoalUpdatedEvent(
        threadId: r.readString(),
        objective: r.readString(),
        status: r.readString(),
        completed: r.readBool(),
        summary: r.readString(),
        verification: r.readString(),
        checkCount: r.readU32(),
        maxChecks: r.readU32(),
        envelope: env,
      ),
      13 => UpdateDownloadProgressEvent(
        UpdateDownloadProgress(
          version: r.readString(),
          downloadedBytes: r.readU64(),
          totalBytes: r.readU64(),
          phase: r.readString(),
        ),
        envelope: env,
      ),
      14 => WindowActionRequestedEvent(
        action: r.readString(),
        activationToken: r.readOptString(),
        envelope: env,
      ),
      15 => HostActionRequestedEvent(
        requestId: r.readString(),
        threadId: r.readString(),
        runId: r.readString(),
        actionJson: r.readString(),
        envelope: env,
      ),
      16 => LiveVoiceStateEvent(
        sessionId: r.readString(),
        state: r.readString(),
        detail: r.readOptString(),
        envelope: env,
      ),
      17 => LiveVoiceTranscriptEvent(
        sessionId: r.readString(),
        role: r.readString(),
        text: r.readString(),
        isFinal: r.readBool(),
        envelope: env,
      ),
      18 => LiveVoiceAudioEvent(
        sessionId: r.readString(),
        wavBase64: r.readString(),
        envelope: env,
      ),
      19 => SubagentTranscriptUpdatedEvent(
        threadId: r.readString(),
        parentRunId: r.readString(),
        subRunId: r.readString(),
        role: r.readString(),
        content: r.readString(),
        stepIndex: r.readU32(),
        envelope: env,
      ),
      20 => SubagentMailboxUpdatedEvent(
        threadId: r.readString(),
        subRunId: r.readString(),
        seq: r.readI64(),
        sender: r.readString(),
        deliveryMode: r.readString(),
        consumed: r.readBool(),
        envelope: env,
      ),
      21 => RunStateChangedEvent(
        threadId: r.readString(),
        payloadJson: '{}',
        envelope: env,
      ),
      22 => PowerStatusChangedEvent(payloadJson: '{}', envelope: env),
      _ => throw const FormatException('binary_event_opcode'),
    };

RunFinishedEvent _readRunFinished(BinReader r, EventEnvelope env) {
  final threadId = r.readString();
  final nodeId = r.readString();
  final flags = r.readU8();
  if ((flags & ~0x03) != 0) {
    throw const FormatException('binary_run_finished_flags');
  }
  return RunFinishedEvent(
    threadId: threadId,
    nodeId: nodeId,
    cancelled: (flags & 0x01) != 0,
    failed: (flags & 0x02) != 0,
    envelope: env,
  );
}

String _readRiskTier(BinReader r) => switch (r.readU8()) {
  0 => 'tier0_read_only',
  1 => 'tier1_reversible_edit',
  2 => 'tier2_external_side_effect',
  3 => 'tier3_blocked',
  _ => throw const FormatException('binary_risk_tier'),
};

ToolExecutionUpdatedEvent _readToolExecutionUpdated(
  BinReader r,
  EventEnvelope env,
) => ToolExecutionUpdatedEvent(
  threadId: r.readString(),
  runId: r.readString(),
  callId: r.readString(),
  toolName: r.readString(),
  argumentsJson: r.readString(),
  riskTier: _readRiskTier(r),
  status: r.readString(),
  summary: r.readString(),
  outputText: r.readString(),
  diffText: r.readOptString(),
  checkpointId: r.readOptString(),
  durationMs: r.readI64(),
  envelope: env,
);

EngineNode _readProjectedNode(BinReader r) {
  final id = r.readString();
  final threadId = r.readString();
  final parentId = r.readOptString();
  final role = r.readString();
  final content = r.readString();
  final providerMetaJson = r.readOptString();
  final createdAtMs = r.readI64();
  final attachments = r.readList(
    (r) => EngineNodeAttachment(
      name: r.readString(),
      mimeType: r.readString(),
      sizeBytes: r.readU64(),
      blobRelPath: r.readString(),
    ),
  );
  final contextChips = r.readList(
    (r) => EngineContextChip(
      kind: r.readString(),
      target: r.readString(),
      label: r.readString(),
      truncated: r.readBool(),
    ),
  );
  return EngineNode(
    id: id,
    threadId: threadId,
    parentId: parentId,
    role: role,
    content: content,
    providerMetaJson: providerMetaJson,
    createdAtMs: createdAtMs,
    attachments: attachments,
    contextChips: contextChips,
    interrupted: r.readBool(),
    truncated: r.readBool(),
  );
}
