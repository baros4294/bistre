import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_thread_records.dart' show EnginePowerGuardStatus;
import 'snapshot_bin_fields.dart' show readRiskTierBin;

EngineSubagentTranscriptIndexRow _readTranscriptIndexRow(BinReader r) =>
    EngineSubagentTranscriptIndexRow(
      step: r.readU32(),
      eventType: r.readString(),
      toolName: r.readOptString(),
      status: r.readString(),
      charLen: r.readU32(),
      errorFlag: r.readBool(),
      targetSummary: r.readOptString(),
    );

EngineSubagentTranscriptEntry _readTranscriptEntry(BinReader r) =>
    EngineSubagentTranscriptEntry(
      id: r.readString(),
      step: r.readU32(),
      role: r.readString(),
      content: r.readString(),
      toolName: r.readOptString(),
      status: r.readString(),
      createdAtMs: r.readI64(),
      truncated: r.readBool(),
    );

EngineSubagentTranscriptSlice _readSubagentTranscriptSlice(BinReader r) =>
    EngineSubagentTranscriptSlice(
      subRunId: r.readString(),
      mode: r.readString(),
      totalEntries: r.readU32(),
      nextCursor: r.readOptU32(),
      indexRows: r.readList(_readTranscriptIndexRow),
      entries: r.readList(_readTranscriptEntry),
    );

EngineSubagentTranscriptSlice decodeSubagentTranscriptSliceBin(
  Uint8List bytes,
) => decodeBinFull(bytes, _readSubagentTranscriptSlice);

EngineSubagentControlResult _readSubagentControlResult(BinReader r) =>
    EngineSubagentControlResult(
      subRunId: r.readString(),
      action: r.readString(),
      ok: r.readBool(),
      status: r.readString(),
      heldBy: r.readOptString(),
      stopReason: r.readOptString(),
      mailboxSeq: r.readOptI64(),
      message: r.readString(),
      inspect: r.readOpt(_readSubagentTranscriptSlice),
    );

EngineSubagentControlResult decodeSubagentControlResultBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readSubagentControlResult);

EngineWorktreePreviewResult _readWorktreePreviewResult(BinReader r) =>
    EngineWorktreePreviewResult(
      subRunId: r.readString(),
      status: r.readString(),
      unifiedDiff: r.readString(),
      filesChanged: r.readStrings(),
      worktreePath: r.readOptString(),
    );

EngineWorktreePreviewResult decodeWorktreePreviewResultBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readWorktreePreviewResult);

EngineWorktreeConflictResult _readWorktreeConflictResult(BinReader r) =>
    EngineWorktreeConflictResult(
      subRunId: r.readString(),
      status: r.readString(),
      applied: r.readBool(),
      discarded: r.readBool(),
      unifiedDiff: r.readOptString(),
      message: r.readString(),
    );

EngineWorktreeConflictResult decodeWorktreeConflictResultBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readWorktreeConflictResult);

EngineSkillStateEntry _readSkillStateEntry(BinReader r) =>
    EngineSkillStateEntry(
      slug: r.readString(),
      name: r.readString(),
      description: r.readString(),
      source: r.readString(),
      enabledGlobal: r.readBool(),
      enabledThread: r.readOptBool(),
      effectiveEnabled: r.readBool(),
      loaded: r.readBool(),
      notSent: r.readBool(),
      readOnly: r.readBool(),
      disableModelInvocation: r.readBool(),
    );

EngineSkillStateEntry decodeSkillStateEntryBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readSkillStateEntry);

List<EngineSkillStateEntry> decodeSkillStateEntriesBin(Uint8List bytes) =>
    decodeBinList(bytes, _readSkillStateEntry);

EnginePowerGuardStatus _readPowerGuardStatus(BinReader r) =>
    EnginePowerGuardStatus(
      platform: r.readString(),
      keepAwakeActive: r.readBool(),
      batteryOverrideActive: r.readBool(),
      daemonConnected: r.readBool(),
      onAcPower: r.readBool(),
      sleepPreventedReason: r.readString(),
      androidFgsActive: r.readBool(),
      androidBatteryUnrestricted: r.readBool(),
      activeRunCount: r.readU32(),
    );

EnginePowerGuardStatus decodePowerGuardStatusBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readPowerGuardStatus);

EngineWorkspaceHook _readWorkspaceHook(BinReader r) {
  final hook = EngineWorkspaceHook(
    event: r.readString(),
    command: r.readString(),
    toolFilter: r.readOptString(),
  );
  r.readU64(); // timeout_secs
  return hook;
}

EngineWorkspaceHooksStatus _readWorkspaceHooksStatus(BinReader r) =>
    EngineWorkspaceHooksStatus(
      hooks: r.readList(_readWorkspaceHook),
      digest: r.readString(),
      approved: r.readBool(),
    );

EngineWorkspaceHooksStatus? decodeOptWorkspaceHooksStatusBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final value = r.readOpt(_readWorkspaceHooksStatus);
  r.finish();
  return value;
}

BistreEvent _readPendingToolApproval(BinReader r) => ToolApprovalRequestedEvent(
  threadId: r.readString(),
  runId: r.readString(),
  callId: r.readString(),
  toolName: r.readString(),
  argumentsJson: r.readString(),
  riskTier: readRiskTierBin(r),
  allowlistPrefix: r.readOptString(),
);

List<BistreEvent> decodePendingToolApprovalsBin(Uint8List bytes) =>
    decodeBinList(bytes, _readPendingToolApproval);

EngineMcpServerConfig _readMcpServerConfig(BinReader r) {
  final id = r.readString();
  final name = r.readString();
  final transport = r.readString();
  final command = r.readString();
  final args = r.readStrings();
  final url = r.readString();
  final enabled = r.readBool();
  final env = r.readStringMap();
  final envSecretKeys = r.readStrings();
  final authMode = r.readString();
  return EngineMcpServerConfig(
    id: id,
    name: name,
    transport: transport,
    command: command,
    args: args,
    url: url,
    enabled: enabled,
    env: env,
    envSecretKeys: envSecretKeys,
    authMode: authMode.isEmpty ? 'bearer' : authMode,
  );
}

String _readDiscoveryToolName(BinReader r) {
  r.readString(); // server_id
  final name = r.readString();
  r.readString(); // description
  return name;
}

EngineMcpDiscoveryReport decodeMcpDiscoveryReportBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final protocol = r.readString();
  final toolNames = r.readList(_readDiscoveryToolName);
  r.readStrings(); // quarantined_stdout_lines
  r.finish();
  return EngineMcpDiscoveryReport(
    negotiatedProtocol: protocol,
    toolNames: toolNames,
  );
}

EngineMcpRegistryEntry _readMcpRegistryEntry(BinReader r) =>
    EngineMcpRegistryEntry(
      name: r.readString(),
      description: r.readString(),
      version: r.readString(),
      server: _readMcpServerConfig(r),
    );

EngineMcpRegistryPage _readMcpRegistryPage(BinReader r) =>
    EngineMcpRegistryPage(
      entries: r.readList(_readMcpRegistryEntry),
      nextCursor: r.readOptString(),
    );

EngineMcpRegistryPage decodeMcpRegistryPageBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readMcpRegistryPage);

EngineMemoryEntry _readMemoryEntry(BinReader r) {
  final id = r.readString();
  final scope = r.readString();
  final scopeId = r.readString();
  final key = r.readString();
  final content = r.readString();
  r.readOptString(); // source_thread_id
  return EngineMemoryEntry(
    id: id,
    scope: scope,
    scopeId: scopeId,
    key: key,
    content: content,
    pinned: r.readBool(),
    updatedAtMs: r.readI64(),
  );
}

EngineMemoryEntry decodeMemoryEntryBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readMemoryEntry);

List<EngineMemoryEntry> decodeMemoryEntriesBin(Uint8List bytes) =>
    decodeBinList(bytes, _readMemoryEntry);

EngineSkillIndex _readSkillIndex(BinReader r) => EngineSkillIndex(
  name: r.readString(),
  description: r.readString(),
  path: r.readString(),
);

EngineSkillIndex decodeSkillIndexBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readSkillIndex);

List<EngineSkillIndex> decodeSkillIndexesBin(Uint8List bytes) =>
    decodeBinList(bytes, _readSkillIndex);

EngineCronJob _readCronJob(BinReader r) => EngineCronJob(
  id: r.readString(),
  name: r.readString(),
  workspaceId: r.readString(),
  assistantId: r.readString(),
  scheduleExpr: r.readString(),
  prompt: r.readString(),
  mode: r.readString(),
  unattendedPolicy: r.readString(),
  useWorktree: r.readBool(),
  enabled: r.readBool(),
  nextRunMs: r.readI64(),
  lastRunId: r.readOptString(),
  lastStatus: r.readString(),
);

EngineCronJob decodeCronJobBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readCronJob);

List<EngineCronJob> decodeCronJobsBin(Uint8List bytes) =>
    decodeBinList(bytes, _readCronJob);
