import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'history_bin.dart';
import 'snapshot_bin_fields.dart';

export 'record_bin_extra.dart';
export 'record_bin_harness.dart';

T _decodeFull<T>(Uint8List bytes, T Function(BinReader) read) {
  final r = BinReader(bytes);
  final value = read(r);
  r.finish();
  return value;
}

EngineSteeringMessage? _readOptSteering(BinReader r) => switch (r.readU8()) {
  0 => null,
  1 => readSteeringMessageBin(r),
  _ => throw const FormatException('binary_opt_steering_tag'),
};

EngineBackgroundTask? _readOptBackgroundTask(BinReader r) =>
    switch (r.readU8()) {
      0 => null,
      1 => readBackgroundTaskBin(r),
      _ => throw const FormatException('binary_opt_bg_task_tag'),
    };

EngineHealth decodeHealthBin(Uint8List bytes) =>
    _decodeFull(bytes, readHealthBin);

EngineSettings decodeSettingsBin(Uint8List bytes) =>
    _decodeFull(bytes, readSettingsBin);

EngineProvider decodeProviderBin(Uint8List bytes) =>
    _decodeFull(bytes, readProviderBin);

List<EngineProvider> decodeProvidersBin(Uint8List bytes) =>
    _decodeFull(bytes, readProvidersBin);

EngineAssistant decodeAssistantBin(Uint8List bytes) =>
    _decodeFull(bytes, readAssistantBin);

List<EngineAssistant> decodeAssistantsBin(Uint8List bytes) =>
    _decodeFull(bytes, readAssistantsBin);

EngineSteeringMessage decodeSteeringMessageBin(Uint8List bytes) =>
    _decodeFull(bytes, readSteeringMessageBin);

EngineSteeringMessage? decodeOptSteeringMessageBin(Uint8List bytes) =>
    _decodeFull(bytes, _readOptSteering);

List<EngineSteeringMessage> decodeSteeringMessagesBin(Uint8List bytes) =>
    _decodeFull(bytes, readSteeringBin);

List<EngineCheckpoint> decodeCheckpointsBin(Uint8List bytes) =>
    _decodeFull(bytes, readCheckpointsBin);

List<EngineTodoItemRecord> decodeTodosBin(Uint8List bytes) =>
    _decodeFull(bytes, readTodosBin);

List<EngineBackgroundTask> decodeBackgroundTasksBin(Uint8List bytes) =>
    _decodeFull(bytes, readBackgroundTasksBin);

EngineBackgroundTask? decodeOptBackgroundTaskBin(Uint8List bytes) =>
    _decodeFull(bytes, _readOptBackgroundTask);

EngineThreadGoal? decodeOptGoalBin(Uint8List bytes) =>
    _decodeFull(bytes, readOptGoalBin);

DefaultModelsConfig decodeDefaultModelsBin(Uint8List bytes) =>
    _decodeFull(bytes, readDefaultModelsBin);

EngineThreadSummary decodeThreadSummaryBin(Uint8List bytes) =>
    _decodeFull(bytes, readThreadSummaryBin);

EngineRunStatus _readRunStatus(BinReader r) => switch (r.readU8()) {
  0 => EngineRunStatus.running,
  1 => EngineRunStatus.waitingApproval,
  2 => EngineRunStatus.waitingForTasks,
  3 => EngineRunStatus.backoffWait,
  4 => EngineRunStatus.sleepPaused,
  5 => EngineRunStatus.indeterminateHalt,
  6 => EngineRunStatus.completed,
  7 => EngineRunStatus.incomplete,
  8 => EngineRunStatus.cancelled,
  9 => EngineRunStatus.stopped,
  10 => EngineRunStatus.interrupted,
  11 => EngineRunStatus.reviewPending,
  12 => EngineRunStatus.conflictPreserved,
  13 => EngineRunStatus.failed,
  _ => throw const FormatException('binary_run_status_tag'),
};

String _readAgentUnattendedPolicy(BinReader r) => switch (r.readU8()) {
  0 => 'pause_and_notify',
  1 => 'deny_tier2_and_continue',
  2 => 'sandbox_worktree_auto',
  _ => throw const FormatException('binary_unattended_policy_tag'),
};

EngineAgentRun _readAgentRun(BinReader r) {
  final id = r.readString();
  final threadId = r.readString();
  final parentRunId = r.readOptString();
  final rootNodeId = r.readOptString();
  final mode = readThreadMode(r);
  final status = _readRunStatus(r);
  final stepIndex = r.readU32();
  final maxSteps = r.readU32();
  final unattendedPolicy = _readAgentUnattendedPolicy(r);
  final worktreePath = r.readOptString();
  final retryAfterMs = r.readOptI64();
  final lastHeartbeatMs = r.readI64();
  final partialTextBuffer = r.readString();
  final partialThinkingBuffer = r.readString();
  final costMicros = r.readI64();
  final errorKey = r.readOptString();
  final createdAtMs = r.readI64();
  final updatedAtMs = r.readI64();
  final spawnDepth = r.readU32();
  final subRunId = r.readOptString();
  final worktreeOwner = r.readOptString();
  final heldBy = r.readOptString();
  final stopReason = r.readOptString();
  // Consume trailing optional Rust-side metadata fields to keep wire framing exact.
  r.readOptString(); // base_commit_sha
  r.readOptString(); // conflict_diff
  r.readOptString(); // profile_name
  return EngineAgentRun(
    id: id,
    threadId: threadId,
    parentRunId: parentRunId,
    rootNodeId: rootNodeId,
    mode: mode,
    status: status,
    stepIndex: stepIndex,
    maxSteps: maxSteps,
    unattendedPolicy: unattendedPolicy,
    worktreePath: worktreePath,
    retryAfterMs: retryAfterMs,
    lastHeartbeatMs: lastHeartbeatMs,
    partialTextBuffer: partialTextBuffer,
    partialThinkingBuffer: partialThinkingBuffer,
    costMicros: costMicros,
    errorKey: errorKey,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs,
    spawnDepth: spawnDepth,
    subRunId: subRunId,
    worktreeOwner: worktreeOwner,
    heldBy: heldBy,
    stopReason: stopReason,
  );
}

List<EngineAgentRun> _readAgentRuns(BinReader r) {
  final count = r.readLen();
  if (count == 0) return const <EngineAgentRun>[];
  return List<EngineAgentRun>.generate(
    count,
    (_) => _readAgentRun(r),
    growable: false,
  );
}

EngineAgentRun decodeAgentRunBin(Uint8List bytes) =>
    _decodeFull(bytes, _readAgentRun);

List<EngineAgentRun> decodeAgentRunsBin(Uint8List bytes) =>
    _decodeFull(bytes, _readAgentRuns);
