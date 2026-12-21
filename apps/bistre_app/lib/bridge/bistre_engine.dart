import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;

import '../platform/vault_key_host.dart';
import 'api.dart' as frb;
import 'bistre_engine_gateway.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_spend_records.dart';
import 'engine_sync_records.dart';
import 'frb_generated.dart';

export 'bistre_engine_gateway.dart';
export 'engine_events.dart';
export 'engine_harness_records.dart';
export 'engine_records.dart';
export 'engine_spend_records.dart';
export 'engine_sync_records.dart';
export 'engine_usage.dart';

typedef FrbEngineGateway = FrbBistreEngineGateway;
typedef _J = Map<String, Object?>;

/// Production FFI gateway backed by `flutter_rust_bridge 2.13` Native Assets and
/// `bistre_core::dispatch_engine_rpc`.
class FrbBistreEngineGateway
    with FrbSyncRpcMixin, FrbRewindRpcMixin, FrbSubagentRpcMixin
    implements BistreEngineGateway {
  FrbBistreEngineGateway({ExternalLibrary? externalLibrary})
    : _externalLibrary = externalLibrary;

  final ExternalLibrary? _externalLibrary;
  bool _libInitialized = false;

  Future<Object?> _raw(String m, [List<Object?> p = const []]) async =>
      jsonDecode(
        await frb.rpcCall(
          method: m,
          paramsJson: p.isEmpty ? 'null' : jsonEncode(p),
        ),
      );

  Future<void> _void(String m, [List<Object?> p = const []]) => _raw(m, p);
  Future<bool> _bool(String m, [List<Object?> p = const []]) async =>
      (await _raw(m, p))! as bool;
  Future<int> _int(String m, [List<Object?> p = const []]) async =>
      ((await _raw(m, p))! as num).toInt();
  Future<int?> _optInt(String m, [List<Object?> p = const []]) async =>
      ((await _raw(m, p)) as num?)?.toInt();
  Future<String> _str(String m, [List<Object?> p = const []]) async =>
      (await _raw(m, p))! as String;
  Future<String?> _optStr(String m, [List<Object?> p = const []]) async =>
      (await _raw(m, p)) as String?;
  Future<List<String>> _strList(String m, [List<Object?> p = const []]) async =>
      ((await _raw(m, p))! as List<Object?>).cast<String>();

  Future<T> _obj<T>(
    String m,
    T Function(_J) f, [
    List<Object?> p = const [],
  ]) async => f((await _raw(m, p))! as _J);
  Future<T?> _optObj<T>(
    String m,
    T Function(_J) f, [
    List<Object?> p = const [],
  ]) async => switch (await _raw(m, p)) {
    final _J v => f(v),
    _ => null,
  };
  Future<List<T>> _list<T>(
    String m,
    T Function(_J) f, [
    List<Object?> p = const [],
  ]) async => [for (final e in (await _raw(m, p))! as List) f(e! as _J)];

  Future<EngineNode> _node(String m, [List<Object?> p = const []]) =>
      _obj(m, EngineNode.fromJson, p);
  Future<List<EngineNode>> _nodes(String m, [List<Object?> p = const []]) =>
      _list(m, EngineNode.fromJson, p);
  Future<EngineThread> _thread(String m, [List<Object?> p = const []]) =>
      _obj(m, EngineThread.fromJson, p);
  Future<EngineProvider> _provider(String m, [List<Object?> p = const []]) =>
      _obj(m, EngineProvider.fromJson, p);
  Future<EngineSettings> _settings(String m, [List<Object?> p = const []]) =>
      _obj(m, EngineSettings.fromJson, p);

  static String _mode(String raw) => raw == 'plan' ? 'plan' : 'act';

  static _J _withClearables(_J m, List<(String, bool, Object?)> xs) {
    for (final (k, c, v) in xs) {
      if (c || v != null) m[k] = c ? null : v;
    }
    return m;
  }

  @override
  Future<EngineHealth> init(String dataDir) async {
    if (!_libInitialized) {
      await BistreRustLib.init(externalLibrary: _externalLibrary);
      _libInitialized = true;
    }
    final key = await obtainAndroidVaultKey();
    try {
      return EngineHealth.fromJson(
        jsonDecode(await frb.initRuntime(dataDir: dataDir, vaultKey: key))
            as _J,
      );
    } finally {
      wipeVaultKeyBytes(key);
    }
  }

  @override
  Future<EngineBootSnapshot?> loadBootSnapshot({int nodeWindowLimit = 80}) =>
      _optObj('boot_snapshot', EngineBootSnapshot.fromJson, [nodeWindowLimit]);
  @override
  Future<EngineHealth> getHealth() => _obj('health', EngineHealth.fromJson);
  @override
  Future<EngineStorageStats> getStorageStats() =>
      _obj('storage_stats', EngineStorageStats.fromJson);
  @override
  Future<List<EngineProvider>> listProviders() =>
      _list('list_providers', EngineProvider.fromJson);
  @override
  Future<EngineProvider> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    required String customIconPath,
    String? apiKey,
  }) => _provider('create_provider', [
    name,
    dialect,
    baseUrl,
    defaultModel,
    iconSlug,
    customIconPath,
    apiKey,
  ]);
  @override
  Future<EngineProvider> updateProvider({
    required String providerId,
    String? name,
    String? baseUrl,
    String? defaultModel,
    bool? isEnabled,
    bool? useServerStateCache,
    String? iconSlug,
    String? customIconPath,
  }) => _provider('update_provider', [
    providerId,
    {
      'name': name,
      'base_url': baseUrl,
      'default_model': defaultModel,
      'key_hint': null,
      'is_enabled': isEnabled,
      'use_server_state_cache': useServerStateCache,
      'icon_slug': iconSlug,
      'custom_icon_path': customIconPath,
    },
  ]);
  @override
  Future<EngineProvider> setProviderApiKey({
    required String providerId,
    required String apiKey,
  }) => _provider('set_provider_api_key', [providerId, apiKey]);
  @override
  Future<EngineProvider> clearProviderApiKey(String id) =>
      _provider('clear_provider_api_key', [id]);
  @override
  Future<List<String>> getProviderApiKeys(String id) =>
      _strList('get_provider_api_keys', [id]);
  @override
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(String p, String m) =>
      _optObj('lookup_model_catalog_info', EngineModelCatalogInfo.fromJson, [
        p,
        m,
      ]);
  @override
  Future<void> deleteProvider(String p) => _void('delete_provider', [p]);
  @override
  Future<List<EngineProviderModel>> fetchProviderModels(String p) =>
      _list('fetch_provider_models', EngineProviderModel.fromJson, [p]);
  @override
  Future<List<EngineAssistant>> listAssistants() =>
      _list('list_assistants', EngineAssistant.fromJson);
  @override
  Future<EngineAssistant> createAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    required String defaultMode,
    required String badgeCode,
  }) => _obj('create_assistant', EngineAssistant.fromJson, [
    name,
    roleSubtitle,
    systemPrompt,
    _mode(defaultMode),
    badgeCode,
  ]);
  @override
  Future<EngineAssistant> updateAssistant({
    required String assistantId,
    String? name,
    String? roleSubtitle,
    String? systemPrompt,
    String? defaultMode,
    String? badgeCode,
    String? iconSlug,
    String? defaultProviderId,
    String? defaultModelId,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) => _obj('update_assistant', EngineAssistant.fromJson, [
    assistantId,
    _withClearables(
      {
        'name': name,
        'role_subtitle': roleSubtitle,
        'system_prompt': systemPrompt,
        'default_mode': defaultMode == null ? null : _mode(defaultMode),
        'badge_code': badgeCode,
        'icon_slug': iconSlug,
        'default_provider_id': defaultProviderId,
        'default_model_id': defaultModelId,
      },
      [
        ('temperature_milli', clearTemperature, temperatureMilli),
        ('max_output_tokens', clearMaxOutputTokens, maxOutputTokens),
        ('top_p_milli', clearTopP, topPMilli),
      ],
    ),
  ]);

  @override
  Future<void> deleteAssistant(String id) => _void('delete_assistant', [id]);
  @override
  Future<EngineThread> createThread(
    String title,
    String mode, {
    String? topic,
    String? assistantId,
    String? projectId,
  }) => _thread('create_thread', [
    projectId,
    title,
    _mode(mode),
    topic,
    assistantId,
  ]);
  @override
  Future<List<EngineProject>> listProjects() =>
      _list('list_projects', EngineProject.fromJson);
  @override
  Future<EngineProject> saveProject(EngineProject project) =>
      _obj('save_project', EngineProject.fromJson, [project.toJson()]);
  @override
  Future<void> deleteProject(String id) => _void('delete_project', [id]);
  @override
  Future<void> moveThreadToProject(String t, String? p) =>
      _void('move_thread_to_project', [t, p]);
  @override
  Future<int> moveThreadsToProjectBatch(List<String> ts, String? p) =>
      _int('move_threads_to_project_batch', [ts, p]);
  @override
  Future<EngineThread> updateThread({
    required String threadId,
    String? title,
    bool? isPinned,
    String? topic,
    String? mode,
    String? assistantId,
    String? providerIdOverride,
    bool clearProviderOverride = false,
    String? modelIdOverride,
    bool clearModelOverride = false,
    String? systemPromptOverride,
    bool clearSystemPromptOverride = false,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) => _thread('update_thread', [
    threadId,
    _withClearables(
      {
        'title': title,
        'is_pinned': isPinned,
        'topic': topic,
        'mode': mode == null ? null : _mode(mode),
        'assistant_id': assistantId,
      },
      [
        ('provider_id_override', clearProviderOverride, providerIdOverride),
        ('model_id_override', clearModelOverride, modelIdOverride),
        (
          'system_prompt_override',
          clearSystemPromptOverride,
          systemPromptOverride,
        ),
        ('temperature_milli', clearTemperature, temperatureMilli),
        ('max_output_tokens', clearMaxOutputTokens, maxOutputTokens),
        ('top_p_milli', clearTopP, topPMilli),
      ],
    ),
  ]);

  @override
  Future<void> deleteThread(String id) => _void('delete_thread', [id]);
  @override
  Future<int> setThreadsPinnedBatch(List<String> ids, bool p) =>
      _int('set_threads_pinned_batch', [ids, p]);
  @override
  Future<int> deleteThreadsBatch(List<String> ids) =>
      _int('delete_threads_batch', [ids]);
  @override
  Future<List<EngineThread>> listThreads() =>
      _list('list_threads', EngineThread.fromJson, [null]);
  @override
  Future<EngineNode> appendNode({
    required String threadId,
    String? parentId,
    required String role,
    required String content,
  }) => _node('append_node', [threadId, parentId, role, content, null]);
  @override
  Future<EngineNode> sendAndStreamReply({
    required String threadId,
    String? parentId,
    required String userContent,
  }) => _node('send_and_stream_reply', [threadId, parentId, userContent]);
  @override
  Future<String> continueTurn({
    required String threadId,
    required String assistantNodeId,
  }) => _str('continue_turn', [threadId, assistantNodeId]);
  @override
  Future<EngineNode> sendAndStreamReplyWithAttachments({
    required String threadId,
    String? parentId,
    required String userContent,
    required List<EngineAttachmentInput> attachments,
  }) => _node('send_and_stream_reply_with_attachments', [
    threadId,
    parentId,
    userContent,
    [for (final a in attachments) a.toJson()],
  ]);
  @override
  Future<EngineNode> steerActiveRunNow({
    required String threadId,
    required String content,
  }) => _node('steer_active_run_now', [threadId, content]);
  @override
  Future<int> importThreadsJson(String rawJson) =>
      _int('import_threads_json', [rawJson]);
  @override
  Future<String> exportSettingsJson() => _str('export_settings_json');
  @override
  Future<EngineSettings> importSettingsJson(
    String rawJson, {
    bool allowLoosening = false,
  }) => _settings('import_settings_json', [rawJson, allowLoosening]);
  @override
  Future<EngineSettings> resetUserSettings() =>
      _settings('reset_user_settings');
  @override
  Future<List<EngineStorageFileEntry>> listStorageFiles() =>
      _list('list_storage_files', EngineStorageFileEntry.fromJson);
  @override
  Future<bool> deleteStorageFile(String p) => _bool('delete_storage_file', [p]);
  @override
  Future<int> cleanUnusedStorageFiles() => _int('clean_unused_storage_files');
  @override
  Future<List<int>> synthesizeSpeech({
    required String providerId,
    required String modelId,
    required String text,
    String? voice,
  }) => frb.synthesizeSpeech(
    providerId: providerId,
    modelId: modelId,
    text: text,
    voice: voice,
  );
  @override
  Future<String> startLiveVoiceSession({
    required String providerId,
    required String modelId,
    required String voice,
    required String systemPrompt,
  }) => _str('start_live_voice_session', [
    providerId,
    modelId,
    voice,
    systemPrompt,
  ]);
  @override
  Future<void> sendLiveVoicePcmChunk({
    required String sessionId,
    required String pcmBase64,
  }) => _void('send_live_voice_pcm_chunk', [sessionId, pcmBase64]);
  @override
  Future<void> stopLiveVoiceSession(String id) =>
      _void('stop_live_voice_session', [id]);
  @override
  Future<String> regenerateReply({
    required String threadId,
    required String userNodeId,
  }) => _str('regenerate_reply', [threadId, userNodeId]);
  @override
  Future<EngineNode> editUserNodeAndStream({
    required String threadId,
    required String nodeId,
    required String newContent,
  }) => _node('edit_user_node_and_stream', [threadId, nodeId, newContent]);
  @override
  Future<void> deleteNode({required String threadId, required String nodeId}) =>
      _void('delete_node', [threadId, nodeId]);
  @override
  Future<EngineThread> forkThread({
    required String threadId,
    required String nodeId,
  }) => _thread('fork_thread', [threadId, nodeId]);
  @override
  Future<void> deleteFromNode({
    required String threadId,
    required String nodeId,
  }) => _void('delete_from_node', [threadId, nodeId]);
  @override
  Future<void> clearThreadMessages(String id) =>
      _void('clear_thread_messages', [id]);
  @override
  Future<List<String>> setNodeExcluded({
    required String threadId,
    required String nodeId,
    required bool excluded,
  }) => _strList('set_node_excluded', [threadId, nodeId, excluded]);
  @override
  Future<List<String>> listExcludedNodes(String id) =>
      _strList('list_excluded_nodes', [id]);
  @override
  Future<EngineNode> editReply({
    required String threadId,
    required String nodeId,
    required String content,
  }) => _node('edit_reply', [threadId, nodeId, content]);
  @override
  Future<String> askSideQuestion({
    required String threadId,
    required String question,
  }) => _str('ask_side_question', [threadId, question]);
  @override
  Future<EngineThread> summarizeIntoNewChat(String id) =>
      _thread('summarize_into_new_chat', [id]);
  @override
  Future<EngineThreadGoal?> getThreadGoal(String id) =>
      _optObj('get_thread_goal', EngineThreadGoal.fromJson, [id]);
  @override
  Future<EngineThreadGoal?> setThreadGoal({
    required String threadId,
    required String objective,
  }) => _optObj('set_thread_goal', EngineThreadGoal.fromJson, [
    threadId,
    objective,
  ]);
  @override
  Future<EngineRawExchange?> rawExchange(String requestId) =>
      _optObj('raw_exchange', EngineRawExchange.fromJson, [requestId]);
  @override
  Future<String> getDiagnosticLog() => _str('diagnostic_log');
  @override
  Future<void> clearDiagnosticLog() => _void('clear_diagnostic_log');
  @override
  Future<List<EngineChatFile>> listChatFiles(String threadId) =>
      _list('list_chat_files', EngineChatFile.fromJson, [threadId]);
  @override
  Future<List<EngineSkillIndex>> listAppSkills() =>
      _list('list_app_skills', EngineSkillIndex.fromJson);
  @override
  Future<EngineSkillIndex> installSkill(String source) =>
      _obj('install_skill', EngineSkillIndex.fromJson, [source]);
  @override
  Future<EngineSkillIndex> saveReplyAsSkill({
    required String threadId,
    required String nodeId,
  }) => _obj('save_reply_as_skill', EngineSkillIndex.fromJson, [
    threadId,
    nodeId,
  ]);
  @override
  Future<void> removeAppSkill(String p) => _void('remove_app_skill', [p]);
  @override
  Future<String> draftNextMessage({
    required String threadId,
    required String note,
  }) => _str('draft_next_message', [threadId, note]);
  @override
  Future<String> regenerateReplyGuided({
    required String threadId,
    required String userNodeId,
    required String guidance,
  }) => _str('regenerate_reply_guided', [threadId, userNodeId, guidance]);
  @override
  Future<int> exportChatsZip(String p) => _int('export_chats_zip', [p]);
  @override
  Future<int> importChatsZip(String p) => _int('import_chats_zip', [p]);
  @override
  Future<void> setMcpToken({required String serverId, required String token}) =>
      _void('set_mcp_token', [serverId, token]);
  @override
  Future<bool> hasMcpToken(String id) => _bool('has_mcp_token', [id]);
  @override
  Future<void> requestDataWipe() => _void('request_data_wipe');
  @override
  Future<bool> cancelDataWipe() => _bool('cancel_data_wipe');
  @override
  Future<bool> dataWipePending() => _bool('data_wipe_pending');
  @override
  Future<String> exportThread({
    required String threadId,
    required String format,
  }) => _str('export_thread', [threadId, format]);
  @override
  Future<bool> cancelActiveRun(String id) => _bool('cancel_active_run', [id]);
  @override
  Future<bool> retryRunNow(String id) => _bool('retry_run_now', [id]);
  @override
  Future<List<EngineNode>> listNodes(String id) => _nodes('list_nodes', [id]);
  @override
  Future<void> saveDraft(String id, String text) =>
      _void('save_draft', [id, text]);
  @override
  Future<String?> loadDraft(String id) async =>
      ((await _raw('load_draft', [id])) as Map?)?['text'] as String?;

  @override
  Future<EngineSettings> loadSettings() => _settings('load_settings');
  @override
  Future<EngineSettings> saveSettings(EngineSettings s) =>
      _settings('save_settings', [s.toJson()]);
  @override
  Future<int> getWalletDailySpendMicros() => _int('wallet_daily_spend_micros');
  @override
  Future<List<EnginePurposeUsage>> getWalletUsageByPurpose(DateTime s) => _list(
    'wallet_usage_by_purpose',
    EnginePurposeUsage.fromJson,
    [s.toUtc().millisecondsSinceEpoch],
  );
  @override
  Future<EngineWalletSpendBreakdown> getWalletSpendBreakdown(DateTime? s) =>
      _obj('wallet_spend_breakdown', EngineWalletSpendBreakdown.fromJson, [
        s?.toUtc().millisecondsSinceEpoch ?? 0,
      ]);
  @override
  Future<EngineUpdateCheck> checkForUpdates({String? feedUrlOverride}) =>
      _obj('check_for_updates', EngineUpdateCheck.fromJson, [feedUrlOverride]);
  @override
  Future<String> stageUpdate(String v) => _str('stage_update', [v]);
  @override
  Future<String> reinstallUpdate(String v) => _str('reinstall_update', [v]);
  @override
  Future<String?> pendingUpdateVersion() => _optStr('pending_update_version');
  @override
  Future<String> installStagedUpdate() async =>
      ((await _raw('install_staged_update'))! as Map)['android_apk_path']
          as String? ??
      '';

  @override
  Future<List<EngineSearchHit>> searchNodes(
    String query, {
    String? threadId,
    int limit = 20,
  }) =>
      _list('search_nodes', EngineSearchHit.fromJson, [query, threadId, limit]);
  @override
  Future<List<EngineAgentRun>> listAgentRuns({
    String? threadId,
    bool onlyActive = false,
    int limit = 50,
  }) => _list('list_agent_runs', EngineAgentRun.fromJson, [
    threadId,
    onlyActive,
    limit,
  ]);
  @override
  Future<EngineSteeringMessage> enqueueSteering({
    required String threadId,
    required String content,
  }) => _obj('enqueue_steering', EngineSteeringMessage.fromJson, [
    threadId,
    content,
  ]);
  @override
  Future<List<EngineSteeringMessage>> listPendingSteering(String id) =>
      _list('list_pending_steering', EngineSteeringMessage.fromJson, [id]);
  @override
  Future<void> deleteSteering(String id) => _void('delete_steering', [id]);
  @override
  Future<EnginePowerGuardStatus> powerGuardStatus() =>
      _obj('power_guard_status', EnginePowerGuardStatus.fromJson);
  @override
  Future<int> notifyPowerEvent(String k, {bool? onAc}) =>
      _int('notify_power_event', [
        {'event': k, if (k == 'power_source_changed') 'on_ac': onAc ?? true},
      ]);

  @override
  Future<EnginePowerGuardStatus> setAndroidPowerState({
    required bool fgsActive,
    required bool batteryUnrestricted,
  }) => _obj('set_android_power_state', EnginePowerGuardStatus.fromJson, [
    fgsActive,
    batteryUnrestricted,
  ]);
  @override
  Future<EngineAgentRun> resolveIndeterminateRun({
    required String runId,
    required bool confirmCompleted,
  }) => _obj('resolve_indeterminate_run', EngineAgentRun.fromJson, [
    runId,
    confirmCompleted,
  ]);
  @override
  Future<void> refreshPrices() => _void('refresh_prices');
  @override
  Future<int?> modelContextTokens(String providerId, String model) =>
      _optInt('model_context_tokens', [providerId, model]);
  @override
  Future<EngineContextBreakdown> contextBreakdown(
    String threadId,
    String leafNodeId, {
    String draft = '',
  }) => _obj('context_breakdown', EngineContextBreakdown.fromJson, [
    threadId,
    leafNodeId,
    draft,
  ]);
  @override
  Future<void> allowUnpricedOnce(String threadId) =>
      _void('allow_unpriced_once', [threadId]);
  @override
  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(String root) =>
      _optObj('workspace_hooks_status', EngineWorkspaceHooksStatus.fromJson, [
        root,
      ]);
  @override
  List<EngineDialectDescriptor> dialectDescriptors() =>
      EngineDialectDescriptor.listFromJson(
        frb.providerDialectDescriptorsJson(),
      );
  @override
  List<EngineProviderPreset> providerPresets() =>
      EngineProviderPreset.listFromJson(frb.providerPresetsJson());

  @override
  String defaultTitlePrompt() => frb.defaultTitlePrompt();
  @override
  EngineResolvedEndpoint resolveProviderEndpoint(String d, String u) =>
      EngineResolvedEndpoint.fromJson(
        jsonDecode(frb.resolveProviderEndpointJson(dialect: d, baseUrl: u))
            as _J,
      );
  @override
  Future<List<EngineGroundingSource>> listThreadGrounding(String tid) async => [
    for (final r
        in ((await _raw('list_thread_grounding', [tid]))! as List)
            .whereType<_J>())
      for (final s in (r['sources'] as List? ?? const []).whereType<_J>())
        EngineGroundingSource(
          nodeId: r['node_id'] as String? ?? '',
          url: s['url'] as String? ?? '',
          title: s['title'] as String? ?? '',
          citedText: s['cited_text'] as String?,
        ),
  ];

  @override
  Future<void> approveWorkspaceHooks(String workspaceRoot, String digest) =>
      _void('approve_workspace_hooks', [workspaceRoot, digest]);
  @override
  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => _void('save_provider_overrides', [providerId, headersJson, bodyJson]);
  @override
  Future<List<BistreEvent>> pendingToolApprovals() =>
      _list('pending_tool_approvals', BistreEvent.fromJson);
  @override
  Future<bool> respondToolApproval({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  }) => _bool('respond_tool_approval', [
    threadId,
    runId,
    callId,
    <String, Object?>{
      'decision': normalizeApprovalDecision(decision),
      'feedback': ?feedback,
      'save_allowlist': saveAllowlist,
    },
  ]);
  @override
  Future<bool> respondHostAction({
    required String requestId,
    required bool ok,
    required String outputText,
    String? imageBase64,
  }) => _bool('respond_host_action', [requestId, ok, outputText, imageBase64]);
  @override
  Future<String> rewindCheckpoint({
    required String workspaceRoot,
    required String checkpointId,
  }) => _str('rewind_checkpoint', [workspaceRoot, checkpointId]);
  @override
  Future<List<EngineCheckpoint>> listCheckpoints(
    String threadId, {
    int limit = 50,
  }) => _list('list_checkpoints', EngineCheckpoint.fromJson, [threadId, limit]);
  @override
  Future<Uint8List?> getCheckpointBlob(String checkpointId) =>
      frb.getCheckpointBlob(checkpointId: checkpointId);
  @override
  Future<EngineNode> compactThread({
    required String threadId,
    int keepRecentTurns = 4,
    String? customSummary,
    String? instructions,
  }) => _node('compact_thread', [
    threadId,
    keepRecentTurns,
    customSummary,
    instructions,
  ]);
  @override
  Future<EngineNode> rewriteCompactionSummary({
    required String threadId,
    required String nodeId,
    required String content,
  }) => _node('rewrite_compaction_summary', [threadId, nodeId, content]);
  @override
  Future<void> undoCompaction({
    required String threadId,
    required String compactionNodeId,
  }) => _void('undo_compaction', [threadId, compactionNodeId]);
  @override
  Future<String?> setContextStartPin({
    required String threadId,
    String? nodeId,
  }) => _optStr('set_context_start_pin', [threadId, nodeId]);
  @override
  Future<String?> getContextStartPin(String id) =>
      _optStr('get_context_start_pin', [id]);
  @override
  Future<EngineMcpDiscoveryReport> discoverMcpServer(EngineMcpServerConfig s) =>
      _obj('discover_mcp_server', EngineMcpDiscoveryReport.fromJson, [
        s.toJson(),
      ]);
  @override
  Future<EngineMcpRegistryPage> searchMcpRegistry(String q, {String? cursor}) =>
      _obj('search_mcp_registry', EngineMcpRegistryPage.fromJson, [q, cursor]);
  @override
  Future<String?> getKvMeta(String k) => _optStr('get_kv_meta', [k]);
  @override
  Future<void> setKvMeta(String k, String v) => _void('set_kv_meta', [k, v]);
  @override
  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope}) =>
      _list('list_memory_entries', EngineMemoryEntry.fromJson, [scope]);
  @override
  Future<EngineMemoryEntry> upsertMemoryEntry({
    String? id,
    required String scope,
    required String scopeId,
    required String key,
    required String content,
    bool pinned = false,
  }) => _obj('upsert_memory_entry', EngineMemoryEntry.fromJson, [
    id,
    scope,
    scopeId,
    key,
    content,
    pinned,
  ]);
  @override
  Future<void> deleteMemoryEntry(String id) =>
      _void('delete_memory_entry', [id]);
  @override
  Future<List<EngineSkillIndex>> discoverWorkspaceSkills(String root) =>
      _list('discover_workspace_skills', EngineSkillIndex.fromJson, [root]);
  @override
  Future<String> loadSkillBody(String r, String p) =>
      _str('load_skill_body', [r, p]);
  @override
  Future<List<EngineCronJob>> listCronJobs() =>
      _list('list_cron_jobs', EngineCronJob.fromJson);
  @override
  Future<EngineCronJob> upsertCronJob(EngineCronJob j) =>
      _obj('upsert_cron_job', EngineCronJob.fromJson, [j.toJson()]);
  @override
  Future<void> deleteCronJob(String id) => _void('delete_cron_job', [id]);
  @override
  Future<EngineThread> generateThreadTitle(String id) =>
      _thread('generate_thread_title', [id]);
  @override
  Future<EngineNode> translateNode({
    required String threadId,
    required String nodeId,
    String? targetLanguage,
  }) => _node('translate_node', [threadId, nodeId, targetLanguage]);
  @override
  Future<EngineInspectedRequest> inspectNextRequest({
    required String threadId,
    required String draft,
  }) => _obj('inspect_next_request', EngineInspectedRequest.fromJson, [
    threadId,
    draft,
  ]);
  @override
  Future<String> exportProviderShareCode({
    required String providerId,
    bool includeApiKey = false,
  }) => _str('export_provider_share_code', [providerId, includeApiKey]);
  @override
  Future<EngineProvider> importProviderShareCode(String code) =>
      _provider('import_provider_share_code', [code]);
  @override
  Future<List<EngineNode>> listNodesWindow({
    required String threadId,
    String? beforeNodeId,
    required int limit,
  }) => _nodes('list_nodes_window', [threadId, beforeNodeId, limit]);
  @override
  Future<List<EngineNode>> listNodesWindowAround({
    required String threadId,
    required String anchorNodeId,
    int before = 30,
    int after = 30,
  }) => _nodes('list_nodes_window_around', [
    threadId,
    anchorNodeId,
    before,
    after,
  ]);
  @override
  Future<EngineThreadSummary> listThreadSummary(String threadId) =>
      _obj('list_thread_summary', EngineThreadSummary.fromJson, [threadId]);
  @override
  Future<List<EngineNode>> listPinnedNodes(String id) =>
      _nodes('list_pinned_nodes', [id]);
  @override
  Future<List<EngineTreeOutlineNode>> listTreeOutline(String id) =>
      _list('list_tree_outline', EngineTreeOutlineNode.fromJson, [id]);
  @override
  Future<List<EngineUnreadDoneEntry>> listUnreadDoneSummary() =>
      _list('list_unread_done_summary', EngineUnreadDoneEntry.fromJson);
  @override
  Future<int> getThreadSpendMicros(String id) =>
      _int('thread_spend_micros', [id]);
  @override
  Future<int> threadHistoryRev(String id) => _int('thread_history_rev', [id]);
  @override
  Future<String> transcribeDictationAudio(List<int> wavBytes) =>
      frb.transcribeDictationAudio(wavBytes: wavBytes);
  @override
  Future<List<EngineBackgroundTask>> listBackgroundTasks({
    String? threadId,
    int limit = 50,
  }) => _list('list_background_tasks', EngineBackgroundTask.fromJson, [
    threadId,
    limit,
  ]);
  @override
  Future<bool> killBackgroundTask(String id) =>
      _bool('kill_background_task', [id]);
  @override
  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String id) => _optObj(
    'get_background_task_output',
    EngineBackgroundTask.fromJson,
    [id],
  );
  @override
  Stream<BistreEvent> subscribeEvents() =>
      frb.subscribeEvents().map(BistreEvent.fromFrame);
  @override
  Future<void> reconnectEventStream() => frb.reconnectEventStream();
  @override
  Future<void> shutdown() => frb.shutdownRuntime();
}
