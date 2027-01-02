import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'history_bin.dart';
import 'snapshot_bin_fields.dart';

export 'record_bin_extra.dart';
export 'record_bin_harness.dart';

EngineSteeringMessage? _readOptSteering(BinReader r) =>
    r.readOpt(readSteeringMessageBin);

EngineBackgroundTask? _readOptBackgroundTask(BinReader r) =>
    r.readOpt(readBackgroundTaskBin);

EngineHealth decodeHealthBin(Uint8List bytes) =>
    decodeBinFull(bytes, readHealthBin);

EngineSettings decodeSettingsBin(Uint8List bytes) =>
    decodeBinFull(bytes, readSettingsBin);

EngineProvider decodeProviderBin(Uint8List bytes) =>
    decodeBinFull(bytes, readProviderBin);

List<EngineProvider> decodeProvidersBin(Uint8List bytes) =>
    decodeBinFull(bytes, readProvidersBin);

EngineAssistant decodeAssistantBin(Uint8List bytes) =>
    decodeBinFull(bytes, readAssistantBin);

List<EngineAssistant> decodeAssistantsBin(Uint8List bytes) =>
    decodeBinFull(bytes, readAssistantsBin);

EngineSteeringMessage decodeSteeringMessageBin(Uint8List bytes) =>
    decodeBinFull(bytes, readSteeringMessageBin);

EngineSteeringMessage? decodeOptSteeringMessageBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readOptSteering);

List<EngineSteeringMessage> decodeSteeringMessagesBin(Uint8List bytes) =>
    decodeBinFull(bytes, readSteeringBin);

List<EngineCheckpoint> decodeCheckpointsBin(Uint8List bytes) =>
    decodeBinFull(bytes, readCheckpointsBin);

EngineTodoItemRecord decodeTodoItemBin(Uint8List bytes) =>
    decodeBinFull(bytes, readTodoItemBin);

List<EngineTodoItemRecord> decodeTodosBin(Uint8List bytes) =>
    decodeBinFull(bytes, readTodosBin);

List<EngineBackgroundTask> decodeBackgroundTasksBin(Uint8List bytes) =>
    decodeBinFull(bytes, readBackgroundTasksBin);

EngineBackgroundTask? decodeOptBackgroundTaskBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readOptBackgroundTask);

EngineThreadGoal? decodeOptGoalBin(Uint8List bytes) =>
    decodeBinFull(bytes, readOptGoalBin);

DefaultModelsConfig decodeDefaultModelsBin(Uint8List bytes) =>
    decodeBinFull(bytes, readDefaultModelsBin);

EngineThreadSummary decodeThreadSummaryBin(Uint8List bytes) =>
    decodeBinFull(bytes, readThreadSummaryBin);

EngineAgentRun _readAgentRun(BinReader r) {
  final run = EngineAgentRun(
    id: r.readString(),
    threadId: r.readString(),
    parentRunId: r.readOptString(),
    rootNodeId: r.readOptString(),
    mode: readThreadMode(r),
    status: r.readTag(EngineRunStatus.values, 'binary_run_status_tag'),
    stepIndex: r.readU32(),
    maxSteps: r.readU32(),
    unattendedPolicy: readUnattendedPolicyBin(r),
    worktreePath: r.readOptString(),
    retryAfterMs: r.readOptI64(),
    lastHeartbeatMs: r.readI64(),
    partialTextBuffer: r.readString(),
    partialThinkingBuffer: r.readString(),
    costMicros: r.readI64(),
    errorKey: r.readOptString(),
    createdAtMs: r.readI64(),
    updatedAtMs: r.readI64(),
    spawnDepth: r.readU32(),
    worktreeOwner: r.readOptString(),
    heldBy: r.readOptString(),
    stopReason: r.readOptString(),
  );
  // Consume trailing optional Rust-side metadata fields to keep wire framing exact.
  r
    ..readOptString() // base_commit_sha
    ..readOptString() // conflict_diff
    ..readOptString(); // profile_name
  return run;
}

EngineAgentRun decodeAgentRunBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readAgentRun);

List<EngineAgentRun> decodeAgentRunsBin(Uint8List bytes) =>
    decodeBinList(bytes, _readAgentRun);
