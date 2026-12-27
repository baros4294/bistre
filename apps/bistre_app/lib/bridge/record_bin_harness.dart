import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_thread_records.dart' show EnginePowerGuardStatus;

T _decodeFull<T>(Uint8List bytes, T Function(BinReader) read) {
  final r = BinReader(bytes);
  final value = read(r);
  r.finish();
  return value;
}

String _readRiskTier(BinReader r) => switch (r.readU8()) {
  0 => 'tier0_read_only',
  1 => 'tier1_reversible_edit',
  2 => 'tier2_external_side_effect',
  3 => 'tier3_blocked',
  _ => throw const FormatException('binary_risk_tier'),
};

EngineSubagentTranscriptSlice _readSubagentTranscriptSlice(BinReader r) =>
    EngineSubagentTranscriptSlice(
      subRunId: r.readString(),
      mode: r.readString(),
      totalEntries: r.readU32(),
      nextCursor: r.readOptU32(),
      indexRows: r.readList(
        (r) => EngineSubagentTranscriptIndexRow(
          step: r.readU32(),
          eventType: r.readString(),
          toolName: r.readOptString(),
          status: r.readString(),
          charLen: r.readU32(),
          errorFlag: r.readBool(),
          targetSummary: r.readOptString(),
        ),
      ),
      entries: r.readList(
        (r) => EngineSubagentTranscriptEntry(
          id: r.readString(),
          step: r.readU32(),
          role: r.readString(),
          content: r.readString(),
          toolName: r.readOptString(),
          status: r.readString(),
          createdAtMs: r.readI64(),
          truncated: r.readBool(),
        ),
      ),
    );

EngineSubagentTranscriptSlice decodeSubagentTranscriptSliceBin(
  Uint8List bytes,
) => _decodeFull(bytes, _readSubagentTranscriptSlice);

EngineSubagentControlResult decodeSubagentControlResultBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineSubagentControlResult(
        subRunId: r.readString(),
        action: r.readString(),
        ok: r.readBool(),
        status: r.readString(),
        heldBy: r.readOptString(),
        stopReason: r.readOptString(),
        mailboxSeq: r.readOptI64(),
        message: r.readString(),
        inspect: r.readOpt(_readSubagentTranscriptSlice),
      ),
    );

EngineWorktreePreviewResult decodeWorktreePreviewResultBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineWorktreePreviewResult(
        subRunId: r.readString(),
        status: r.readString(),
        unifiedDiff: r.readString(),
        filesChanged: r.readStrings(),
        worktreePath: r.readOptString(),
      ),
    );

EngineWorktreeConflictResult decodeWorktreeConflictResultBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineWorktreeConflictResult(
        subRunId: r.readString(),
        status: r.readString(),
        applied: r.readBool(),
        discarded: r.readBool(),
        unifiedDiff: r.readOptString(),
        message: r.readString(),
      ),
    );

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
    _decodeFull(bytes, _readSkillStateEntry);

List<EngineSkillStateEntry> decodeSkillStateEntriesBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) => r.readList(_readSkillStateEntry));

EnginePowerGuardStatus decodePowerGuardStatusBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EnginePowerGuardStatus(
        platform: r.readString(),
        keepAwakeActive: r.readBool(),
        batteryOverrideActive: r.readBool(),
        daemonConnected: r.readBool(),
        onAcPower: r.readBool(),
        sleepPreventedReason: r.readString(),
        androidFgsActive: r.readBool(),
        androidBatteryUnrestricted: r.readBool(),
        activeRunCount: r.readU32(),
      ),
    );

EngineWorkspaceHooksStatus? decodeOptWorkspaceHooksStatusBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => r.readOpt(
        (r) => EngineWorkspaceHooksStatus(
          hooks: r.readList((r) {
            final event = r.readString();
            final command = r.readString();
            final toolFilter = r.readOptString();
            r.readU64(); // timeout_secs
            return EngineWorkspaceHook(
              event: event,
              command: command,
              toolFilter: toolFilter,
            );
          }),
          digest: r.readString(),
          approved: r.readBool(),
        ),
      ),
    );

List<BistreEvent> decodePendingToolApprovalsBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => r.readList<BistreEvent>(
    (r) => ToolApprovalRequestedEvent(
      threadId: r.readString(),
      runId: r.readString(),
      callId: r.readString(),
      toolName: r.readString(),
      argumentsJson: r.readString(),
      riskTier: _readRiskTier(r),
      allowlistPrefix: r.readOptString(),
    ),
  ),
);

EngineMcpServerConfig _readMcpServerConfig(BinReader r) {
  final id = r.readString();
  final name = r.readString();
  final transport = r.readString();
  final command = r.readString();
  final args = r.readStrings();
  final url = r.readString();
  final enabled = r.readBool();
  final envLen = r.readLen();
  final env = envLen == 0
      ? const <String, String>{}
      : <String, String>{
          for (var i = 0; i < envLen; i++) r.readString(): r.readString(),
        };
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

EngineMcpDiscoveryReport decodeMcpDiscoveryReportBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      final protocol = r.readString();
      final toolNames = r.readList((r) {
        r.readString(); // server_id
        final name = r.readString();
        r.readString(); // description
        return name;
      });
      r.readStrings(); // quarantined_stdout_lines
      return EngineMcpDiscoveryReport(
        negotiatedProtocol: protocol,
        toolNames: toolNames,
      );
    });

EngineMcpRegistryPage decodeMcpRegistryPageBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => EngineMcpRegistryPage(
    entries: r.readList(
      (r) => EngineMcpRegistryEntry(
        name: r.readString(),
        description: r.readString(),
        version: r.readString(),
        server: _readMcpServerConfig(r),
      ),
    ),
    nextCursor: r.readOptString(),
  ),
);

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
    _decodeFull(bytes, _readMemoryEntry);

List<EngineMemoryEntry> decodeMemoryEntriesBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) => r.readList(_readMemoryEntry));

EngineSkillIndex _readSkillIndex(BinReader r) => EngineSkillIndex(
  name: r.readString(),
  description: r.readString(),
  path: r.readString(),
);

EngineSkillIndex decodeSkillIndexBin(Uint8List bytes) =>
    _decodeFull(bytes, _readSkillIndex);

List<EngineSkillIndex> decodeSkillIndexesBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) => r.readList(_readSkillIndex));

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
    _decodeFull(bytes, _readCronJob);

List<EngineCronJob> decodeCronJobsBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) => r.readList(_readCronJob));
