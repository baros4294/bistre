import 'dart:typed_data';

import '../platform/vault_key_contract.dart';
import 'api.dart' as ffi_api;
import 'engine_catalog_rpc.dart' show frbRpcBin;
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_local_stt_records.dart';
import 'engine_records.dart';
import 'record_bin.dart';

/// Mixin implementing agent-run, power-guard, tool-approval, checkpoint, MCP,
/// memory, skill, cron, background-task, and voice RPCs on [FrbBistreEngineGateway].
mixin FrbHarnessRpcMixin {
  Future<List<int>> synthesizeSpeech({
    required String providerId,
    required String modelId,
    required String text,
    String? voice,
  }) async {
    await VaultKeyHooks.ensureTlsVerifierInitialized();
    return ffi_api.synthesizeSpeech(
      providerId: providerId,
      modelId: modelId,
      text: text,
      voice: voice,
    );
  }

  Future<String> startLiveVoiceSession({
    required String providerId,
    required String modelId,
    required String voice,
    required String systemPrompt,
  }) => frbRpcStr('start_live_voice_session', [
    providerId,
    modelId,
    voice,
    systemPrompt,
  ]);

  Future<void> sendLiveVoicePcmChunk({
    required String sessionId,
    required String pcmBase64,
  }) => frbRpcJson('send_live_voice_pcm_chunk', [sessionId, pcmBase64]);

  Future<void> stopLiveVoiceSession(String id) =>
      frbRpcJson('stop_live_voice_session', [id]);

  Future<String> transcribeDictationAudio(List<int> wavBytes) async {
    await VaultKeyHooks.ensureTlsVerifierInitialized();
    return ffi_api.transcribeDictationAudio(wavBytes: wavBytes);
  }

  Future<EngineLocalSttStatus> localSttStatus() =>
      frbRpcBin('local_stt_status', decodeLocalSttStatusBin);

  Future<EngineLocalSttStatus> localSttDownloadModel(String modelId) =>
      frbRpcBin('local_stt_download_model', decodeLocalSttStatusBin, [modelId]);

  Future<EngineLocalSttStatus> localSttCancelDownload(String modelId) =>
      frbRpcBin('local_stt_cancel_download', decodeLocalSttStatusBin, [
        modelId,
      ]);

  Future<EngineLocalSttStatus> localSttSelectModel(String modelId) =>
      frbRpcBin('local_stt_select_model', decodeLocalSttStatusBin, [modelId]);

  Future<EngineLocalSttStatus> localSttRemoveModel(String modelId) =>
      frbRpcBin('local_stt_remove_model', decodeLocalSttStatusBin, [modelId]);

  Future<EngineLocalSttStatus> localSttUnload() =>
      frbRpcBin('local_stt_unload', decodeLocalSttStatusBin);

  Future<bool> cancelActiveRun(String id) =>
      frbRpcBool('cancel_active_run', [id]);
  Future<bool> retryRunNow(String id) => frbRpcBool('retry_run_now', [id]);

  Future<List<EngineAgentRun>> listAgentRuns({
    String? threadId,
    bool onlyActive = false,
    int limit = 50,
  }) => frbRpcBin('list_agent_runs', decodeAgentRunsBin, [
    threadId,
    onlyActive,
    limit,
  ]);

  Future<List<EngineRunStep>> listRunSteps(String runId) async {
    final raw = await frbRpcJson('list_run_steps', [runId]);
    if (raw is! List<Object?>) {
      throw const FormatException('list_run_steps: expected list');
    }
    return decodeEngineRunSteps(raw);
  }

  Future<EnginePowerGuardStatus> powerGuardStatus() =>
      frbRpcBin('power_guard_status', decodePowerGuardStatusBin);

  Future<int> notifyPowerEvent(String k, {bool? onAc}) =>
      frbRpcInt('notify_power_event', [
        {'event': k, if (k == 'power_source_changed') 'on_ac': onAc ?? true},
      ]);

  Future<EnginePowerGuardStatus> setAndroidPowerState({
    required bool fgsActive,
    required bool batteryUnrestricted,
  }) => frbRpcBin('set_android_power_state', decodePowerGuardStatusBin, [
    fgsActive,
    batteryUnrestricted,
  ]);

  Future<EngineAgentRun> resolveIndeterminateRun({
    required String runId,
    required bool confirmCompleted,
  }) => frbRpcBin('resolve_indeterminate_run', decodeAgentRunBin, [
    runId,
    confirmCompleted,
  ]);

  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(String root) =>
      frbRpcBin('workspace_hooks_status', decodeOptWorkspaceHooksStatusBin, [
        root,
      ]);

  Future<void> approveWorkspaceHooks(String workspaceRoot, String digest) =>
      frbRpcJson('approve_workspace_hooks', [workspaceRoot, digest]);

  Future<List<BistreEvent>> pendingToolApprovals() =>
      frbRpcBin('pending_tool_approvals', decodePendingToolApprovalsBin);

  Future<bool> respondToolApproval({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  }) => frbRpcBool('respond_tool_approval', [
    threadId,
    runId,
    callId,
    <String, Object?>{
      'decision': normalizeApprovalDecision(decision),
      'feedback': ?feedback,
      'save_allowlist': saveAllowlist,
    },
  ]);

  Future<bool> respondHostAction({
    required String requestId,
    required bool ok,
    required String outputText,
    String? imageBase64,
  }) => frbRpcBool('respond_host_action', [
    requestId,
    ok,
    outputText,
    imageBase64,
  ]);

  Future<List<EngineCheckpoint>> listCheckpoints(
    String threadId, {
    int limit = 50,
  }) => frbRpcBin('list_checkpoints', decodeCheckpointsBin, [threadId, limit]);

  Future<Uint8List?> getCheckpointBlob(String checkpointId) =>
      ffi_api.getCheckpointBlob(checkpointId: checkpointId);

  Future<void> setMcpToken({required String serverId, required String token}) =>
      frbRpcJson('set_mcp_token', [serverId, token]);
  Future<bool> hasMcpToken(String id) => frbRpcBool('has_mcp_token', [id]);

  Future<EngineMcpDiscoveryReport> discoverMcpServer(EngineMcpServerConfig s) =>
      frbRpcBin('discover_mcp_server', decodeMcpDiscoveryReportBin, [
        s.toWireMap(),
      ]);

  Future<EngineMcpRegistryPage> searchMcpRegistry(String q, {String? cursor}) =>
      frbRpcBin('search_mcp_registry', decodeMcpRegistryPageBin, [q, cursor]);

  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope}) =>
      frbRpcBin('list_memory_entries', decodeMemoryEntriesBin, [scope]);

  Future<EngineMemoryEntry> upsertMemoryEntry({
    String? id,
    required String scope,
    required String scopeId,
    required String key,
    required String content,
    bool pinned = false,
  }) => frbRpcBin('upsert_memory_entry', decodeMemoryEntryBin, [
    id,
    scope,
    scopeId,
    key,
    content,
    pinned,
  ]);

  Future<void> deleteMemoryEntry(String id) =>
      frbRpcJson('delete_memory_entry', [id]);

  Future<List<EngineSkillIndex>> listAppSkills() =>
      frbRpcBin('list_app_skills', decodeSkillIndexesBin);

  Future<EngineSkillIndex> installSkill(String source) =>
      frbRpcBin('install_skill', decodeSkillIndexBin, [source]);

  Future<EngineSkillIndex> saveReplyAsSkill({
    required String threadId,
    required String nodeId,
  }) =>
      frbRpcBin('save_reply_as_skill', decodeSkillIndexBin, [threadId, nodeId]);

  Future<void> removeAppSkill(String p) => frbRpcJson('remove_app_skill', [p]);

  Future<List<EngineSkillIndex>> discoverSkills({String? threadId}) =>
      frbRpcBin('discover_skills', decodeSkillIndexesBin, [threadId]);

  Future<String> loadSkillBody(String skillPath, {String? threadId}) =>
      frbRpcStr('load_skill_body', [threadId, skillPath]);

  Future<List<EngineCronJob>> listCronJobs() =>
      frbRpcBin('list_cron_jobs', decodeCronJobsBin);

  Future<EngineCronJob> upsertCronJob(EngineCronJob j) =>
      frbRpcBin('upsert_cron_job', decodeCronJobBin, [j.toWireMap()]);

  Future<void> deleteCronJob(String id) => frbRpcJson('delete_cron_job', [id]);

  Future<String> startScheduledRun(EngineCronJob j) =>
      frbRpcStr('start_scheduled_run', [j.toWireMap()]);

  Future<List<EngineBackgroundTask>> listBackgroundTasks({
    String? threadId,
    int limit = 50,
  }) => frbRpcBin('list_background_tasks', decodeBackgroundTasksBin, [
    threadId,
    limit,
  ]);

  Future<bool> killBackgroundTask(String id) =>
      frbRpcBool('kill_background_task', [id]);

  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String id) =>
      frbRpcBin('get_background_task_output', decodeOptBackgroundTaskBin, [id]);
}
