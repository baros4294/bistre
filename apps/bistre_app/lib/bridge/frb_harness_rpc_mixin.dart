import 'dart:typed_data';

import '../platform/vault_key_host.dart';
import 'api.dart' as ffi_api;
import 'engine_catalog_rpc.dart' show frbRpcBin;
import 'engine_events.dart';
import 'engine_harness_records.dart';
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
    await ensureAndroidTlsVerifierInitialized();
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
    await ensureAndroidTlsVerifierInitialized();
    return ffi_api.transcribeDictationAudio(wavBytes: wavBytes);
  }

  Future<bool> cancelActiveRun(String id) =>
      frbRpcBool('cancel_active_run', [id]);
  Future<bool> retryRunNow(String id) => frbRpcBool('retry_run_now', [id]);

  Future<List<EngineAgentRun>> listAgentRuns({
    String? threadId,
    bool onlyActive = false,
    int limit = 50,
  }) => frbRpcList('list_agent_runs', EngineAgentRun.fromJson, [
    threadId,
    onlyActive,
    limit,
  ]);

  Future<EnginePowerGuardStatus> powerGuardStatus() =>
      frbRpcObj('power_guard_status', EnginePowerGuardStatus.fromJson);

  Future<int> notifyPowerEvent(String k, {bool? onAc}) =>
      frbRpcInt('notify_power_event', [
        {'event': k, if (k == 'power_source_changed') 'on_ac': onAc ?? true},
      ]);

  Future<EnginePowerGuardStatus> setAndroidPowerState({
    required bool fgsActive,
    required bool batteryUnrestricted,
  }) => frbRpcObj('set_android_power_state', EnginePowerGuardStatus.fromJson, [
    fgsActive,
    batteryUnrestricted,
  ]);

  Future<EngineAgentRun> resolveIndeterminateRun({
    required String runId,
    required bool confirmCompleted,
  }) => frbRpcObj('resolve_indeterminate_run', EngineAgentRun.fromJson, [
    runId,
    confirmCompleted,
  ]);

  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(String root) =>
      frbRpcOpt('workspace_hooks_status', EngineWorkspaceHooksStatus.fromJson, [
        root,
      ]);

  Future<void> approveWorkspaceHooks(String workspaceRoot, String digest) =>
      frbRpcJson('approve_workspace_hooks', [workspaceRoot, digest]);

  Future<List<BistreEvent>> pendingToolApprovals() =>
      frbRpcList('pending_tool_approvals', BistreEvent.fromJson);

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
      frbRpcObj('discover_mcp_server', EngineMcpDiscoveryReport.fromJson, [
        s.toJson(),
      ]);

  Future<EngineMcpRegistryPage> searchMcpRegistry(String q, {String? cursor}) =>
      frbRpcObj('search_mcp_registry', EngineMcpRegistryPage.fromJson, [
        q,
        cursor,
      ]);

  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope}) =>
      frbRpcList('list_memory_entries', EngineMemoryEntry.fromJson, [scope]);

  Future<EngineMemoryEntry> upsertMemoryEntry({
    String? id,
    required String scope,
    required String scopeId,
    required String key,
    required String content,
    bool pinned = false,
  }) => frbRpcObj('upsert_memory_entry', EngineMemoryEntry.fromJson, [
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
      frbRpcList('list_app_skills', EngineSkillIndex.fromJson);

  Future<EngineSkillIndex> installSkill(String source) =>
      frbRpcObj('install_skill', EngineSkillIndex.fromJson, [source]);

  Future<EngineSkillIndex> saveReplyAsSkill({
    required String threadId,
    required String nodeId,
  }) => frbRpcObj('save_reply_as_skill', EngineSkillIndex.fromJson, [
    threadId,
    nodeId,
  ]);

  Future<void> removeAppSkill(String p) => frbRpcJson('remove_app_skill', [p]);

  Future<List<EngineSkillIndex>> discoverSkills({String? threadId}) =>
      frbRpcList('discover_skills', EngineSkillIndex.fromJson, [threadId]);

  Future<String> loadSkillBody(String skillPath, {String? threadId}) =>
      frbRpcStr('load_skill_body', [threadId, skillPath]);

  Future<List<EngineCronJob>> listCronJobs() =>
      frbRpcList('list_cron_jobs', EngineCronJob.fromJson);

  Future<EngineCronJob> upsertCronJob(EngineCronJob j) =>
      frbRpcObj('upsert_cron_job', EngineCronJob.fromJson, [j.toJson()]);

  Future<void> deleteCronJob(String id) => frbRpcJson('delete_cron_job', [id]);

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
