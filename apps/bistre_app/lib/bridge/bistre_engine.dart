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
import 'frb_generated.dart';

export 'bistre_engine_gateway.dart';
export 'engine_events.dart';
export 'engine_harness_records.dart';
export 'engine_records.dart';
export 'engine_usage.dart';

typedef FrbEngineGateway = FrbBistreEngineGateway;

/// Production FFI gateway backed by `flutter_rust_bridge 2.13` Native Assets and
/// `bistre_core::dispatch_engine_rpc`.
class FrbBistreEngineGateway implements BistreEngineGateway {
  FrbBistreEngineGateway({ExternalLibrary? externalLibrary})
    : _externalLibrary = externalLibrary;

  final ExternalLibrary? _externalLibrary;
  bool _libInitialized = false;

  Future<void> _ensureLib() async {
    if (_libInitialized) return;
    await BistreRustLib.init(externalLibrary: _externalLibrary);
    _libInitialized = true;
  }

  Future<Object?> _raw(String method, [List<Object?> params = const []]) async {
    final raw = await frb.rpcCall(
      method: method,
      paramsJson: params.isEmpty ? 'null' : jsonEncode(params),
    );
    return jsonDecode(raw);
  }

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
    List<Object?> p,
    T Function(Map<String, Object?>) parse,
  ) async => parse((await _raw(m, p))! as Map<String, Object?>);

  Future<T?> _optObj<T>(
    String m,
    List<Object?> p,
    T Function(Map<String, Object?>) parse,
  ) async {
    final v = await _raw(m, p);
    return v is Map<String, Object?> ? parse(v) : null;
  }

  Future<List<T>> _list<T>(
    String m,
    List<Object?> p,
    T Function(Map<String, Object?>) parse,
  ) async => [
    for (final e in (await _raw(m, p))! as List<Object?>)
      parse(e! as Map<String, Object?>),
  ];

  static String _mode(String raw) => raw == 'plan' ? 'plan' : 'act';

  static void _putClearable(
    Map<String, Object?> m,
    String key,
    bool clear,
    Object? value,
  ) {
    if (clear || value != null) m[key] = clear ? null : value;
  }

  static String _approvalDecision(String raw) =>
      switch (raw.trim().toLowerCase()) {
        'approve_once' || 'once' || 'allow' => 'approve_once',
        'approve_for_thread' ||
        'thread' ||
        'chat' ||
        'allow_chat' => 'approve_for_thread',
        'stop' => 'stop',
        _ => 'deny',
      };

  @override
  Future<EngineHealth> init(String dataDir) async {
    await _ensureLib();
    final vaultKey = await obtainAndroidVaultKey();
    try {
      final raw = await frb.initRuntime(dataDir: dataDir, vaultKey: vaultKey);
      return EngineHealth.fromJson(jsonDecode(raw) as Map<String, Object?>);
    } finally {
      wipeVaultKeyBytes(vaultKey);
    }
  }

  @override
  Future<EngineBootSnapshot?> loadBootSnapshot({int nodeWindowLimit = 80}) =>
      _optObj('boot_snapshot', [nodeWindowLimit], EngineBootSnapshot.fromJson);
  @override
  Future<EngineHealth> getHealth() =>
      _obj('health', const [], EngineHealth.fromJson);
  @override
  Future<EngineStorageStats> getStorageStats() =>
      _obj('storage_stats', const [], EngineStorageStats.fromJson);
  @override
  Future<List<EngineProvider>> listProviders() =>
      _list('list_providers', const [], EngineProvider.fromJson);
  @override
  Future<EngineProvider> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    required String customIconPath,
    String? apiKey,
  }) => _obj('create_provider', [
    name,
    dialect,
    baseUrl,
    defaultModel,
    iconSlug,
    customIconPath,
    apiKey,
  ], EngineProvider.fromJson);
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
  }) => _obj('update_provider', [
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
  ], EngineProvider.fromJson);
  @override
  Future<EngineProvider> setProviderApiKey({
    required String providerId,
    required String apiKey,
  }) => _obj('set_provider_api_key', [
    providerId,
    apiKey,
  ], EngineProvider.fromJson);
  @override
  Future<EngineProvider> clearProviderApiKey(String providerId) =>
      _obj('clear_provider_api_key', [providerId], EngineProvider.fromJson);
  @override
  Future<List<String>> getProviderApiKeys(String providerId) =>
      _strList('get_provider_api_keys', [providerId]);
  @override
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) => _optObj('lookup_model_catalog_info', [
    providerId,
    modelId,
  ], EngineModelCatalogInfo.fromJson);
  @override
  Future<void> deleteProvider(String providerId) =>
      _void('delete_provider', [providerId]);
  @override
  Future<List<EngineProviderModel>> fetchProviderModels(String providerId) =>
      _list('fetch_provider_models', [
        providerId,
      ], EngineProviderModel.fromJson);
  @override
  Future<List<EngineAssistant>> listAssistants() =>
      _list('list_assistants', const [], EngineAssistant.fromJson);
  @override
  Future<EngineAssistant> createAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    required String defaultMode,
    required String badgeCode,
  }) => _obj('create_assistant', [
    name,
    roleSubtitle,
    systemPrompt,
    _mode(defaultMode),
    badgeCode,
  ], EngineAssistant.fromJson);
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
  }) {
    final patch = <String, Object?>{
      'name': name,
      'role_subtitle': roleSubtitle,
      'system_prompt': systemPrompt,
      'default_mode': defaultMode == null ? null : _mode(defaultMode),
      'badge_code': badgeCode,
      'icon_slug': iconSlug,
      'default_provider_id': defaultProviderId,
      'default_model_id': defaultModelId,
    };
    _putClearable(
      patch,
      'temperature_milli',
      clearTemperature,
      temperatureMilli,
    );
    _putClearable(
      patch,
      'max_output_tokens',
      clearMaxOutputTokens,
      maxOutputTokens,
    );
    _putClearable(patch, 'top_p_milli', clearTopP, topPMilli);
    return _obj('update_assistant', [
      assistantId,
      patch,
    ], EngineAssistant.fromJson);
  }

  @override
  Future<void> deleteAssistant(String assistantId) =>
      _void('delete_assistant', [assistantId]);
  @override
  Future<EngineThread> createThread(
    String title,
    String mode, {
    String? topic,
    String? assistantId,
    String? projectId,
  }) => _obj('create_thread', [
    projectId,
    title,
    _mode(mode),
    topic,
    assistantId,
  ], EngineThread.fromJson);
  @override
  Future<List<EngineProject>> listProjects() =>
      _list('list_projects', const [], EngineProject.fromJson);
  @override
  Future<EngineProject> saveProject(EngineProject project) =>
      _obj('save_project', [project.toJson()], EngineProject.fromJson);
  @override
  Future<void> deleteProject(String projectId) =>
      _void('delete_project', [projectId]);
  @override
  Future<void> moveThreadToProject(String threadId, String? projectId) =>
      _void('move_thread_to_project', [threadId, projectId]);
  @override
  Future<int> moveThreadsToProjectBatch(
    List<String> threadIds,
    String? projectId,
  ) => _int('move_threads_to_project_batch', [threadIds, projectId]);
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
  }) {
    final patch = <String, Object?>{
      'title': title,
      'is_pinned': isPinned,
      'topic': topic,
      'mode': mode == null ? null : _mode(mode),
      'assistant_id': assistantId,
    };
    _putClearable(
      patch,
      'provider_id_override',
      clearProviderOverride,
      providerIdOverride,
    );
    _putClearable(
      patch,
      'model_id_override',
      clearModelOverride,
      modelIdOverride,
    );
    _putClearable(
      patch,
      'system_prompt_override',
      clearSystemPromptOverride,
      systemPromptOverride,
    );
    _putClearable(
      patch,
      'temperature_milli',
      clearTemperature,
      temperatureMilli,
    );
    _putClearable(
      patch,
      'max_output_tokens',
      clearMaxOutputTokens,
      maxOutputTokens,
    );
    _putClearable(patch, 'top_p_milli', clearTopP, topPMilli);
    return _obj('update_thread', [threadId, patch], EngineThread.fromJson);
  }

  @override
  Future<void> deleteThread(String threadId) =>
      _void('delete_thread', [threadId]);
  @override
  Future<int> setThreadsPinnedBatch(List<String> threadIds, bool isPinned) =>
      _int('set_threads_pinned_batch', [threadIds, isPinned]);
  @override
  Future<int> deleteThreadsBatch(List<String> threadIds) =>
      _int('delete_threads_batch', [threadIds]);
  @override
  Future<List<EngineThread>> listThreads() =>
      _list('list_threads', [null], EngineThread.fromJson);
  @override
  Future<EngineNode> appendNode({
    required String threadId,
    String? parentId,
    required String role,
    required String content,
  }) => _obj('append_node', [
    threadId,
    parentId,
    role,
    content,
    null,
  ], EngineNode.fromJson);
  @override
  Future<EngineNode> sendAndStreamReply({
    required String threadId,
    String? parentId,
    required String userContent,
  }) => _obj('send_and_stream_reply', [
    threadId,
    parentId,
    userContent,
  ], EngineNode.fromJson);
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
  }) => _obj('send_and_stream_reply_with_attachments', [
    threadId,
    parentId,
    userContent,
    [for (final a in attachments) a.toJson()],
  ], EngineNode.fromJson);
  @override
  Future<EngineNode> steerActiveRunNow({
    required String threadId,
    required String content,
  }) => _obj('steer_active_run_now', [threadId, content], EngineNode.fromJson);
  @override
  Future<int> importThreadsJson(String rawJson) =>
      _int('import_threads_json', [rawJson]);
  @override
  Future<String> exportSettingsJson() => _str('export_settings_json');
  @override
  Future<EngineSettings> importSettingsJson(
    String rawJson, {
    bool allowLoosening = false,
  }) => _obj('import_settings_json', [
    rawJson,
    allowLoosening,
  ], EngineSettings.fromJson);
  @override
  Future<EngineSettings> resetUserSettings() =>
      _obj('reset_user_settings', const [], EngineSettings.fromJson);
  @override
  Future<List<EngineStorageFileEntry>> listStorageFiles() =>
      _list('list_storage_files', const [], EngineStorageFileEntry.fromJson);
  @override
  Future<bool> deleteStorageFile(String relPath) =>
      _bool('delete_storage_file', [relPath]);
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
  Future<void> stopLiveVoiceSession(String sessionId) =>
      _void('stop_live_voice_session', [sessionId]);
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
  }) => _obj('edit_user_node_and_stream', [
    threadId,
    nodeId,
    newContent,
  ], EngineNode.fromJson);
  @override
  Future<void> deleteNode({required String threadId, required String nodeId}) =>
      _void('delete_node', [threadId, nodeId]);
  @override
  Future<EngineThread> forkThread({
    required String threadId,
    required String nodeId,
  }) => _obj('fork_thread', [threadId, nodeId], EngineThread.fromJson);
  @override
  Future<void> deleteFromNode({
    required String threadId,
    required String nodeId,
  }) => _void('delete_from_node', [threadId, nodeId]);
  @override
  Future<void> clearThreadMessages(String threadId) =>
      _void('clear_thread_messages', [threadId]);
  @override
  Future<List<String>> setNodeExcluded({
    required String threadId,
    required String nodeId,
    required bool excluded,
  }) => _strList('set_node_excluded', [threadId, nodeId, excluded]);
  @override
  Future<List<String>> listExcludedNodes(String threadId) =>
      _strList('list_excluded_nodes', [threadId]);
  @override
  Future<EngineNode> editReply({
    required String threadId,
    required String nodeId,
    required String content,
  }) => _obj('edit_reply', [threadId, nodeId, content], EngineNode.fromJson);
  @override
  Future<String> askSideQuestion({
    required String threadId,
    required String question,
  }) => _str('ask_side_question', [threadId, question]);
  @override
  Future<EngineThread> summarizeIntoNewChat(String threadId) =>
      _obj('summarize_into_new_chat', [threadId], EngineThread.fromJson);
  @override
  Future<EngineThreadGoal?> getThreadGoal(String threadId) =>
      _optObj('get_thread_goal', [threadId], EngineThreadGoal.fromJson);
  @override
  Future<EngineThreadGoal?> setThreadGoal({
    required String threadId,
    required String objective,
  }) => _optObj('set_thread_goal', [
    threadId,
    objective,
  ], EngineThreadGoal.fromJson);
  @override
  Future<EngineRawExchange?> rawExchange(String requestId) =>
      _optObj('raw_exchange', [requestId], EngineRawExchange.fromJson);
  @override
  Future<String> getDiagnosticLog() => _str('diagnostic_log');
  @override
  Future<void> clearDiagnosticLog() => _void('clear_diagnostic_log');
  @override
  Future<List<EngineChatFile>> listChatFiles(String threadId) =>
      _list('list_chat_files', [threadId], EngineChatFile.fromJson);
  @override
  Future<List<EngineSkillIndex>> listAppSkills() =>
      _list('list_app_skills', const [], EngineSkillIndex.fromJson);
  @override
  Future<EngineSkillIndex> installSkill(String source) =>
      _obj('install_skill', [source], EngineSkillIndex.fromJson);
  @override
  Future<EngineSkillIndex> saveReplyAsSkill({
    required String threadId,
    required String nodeId,
  }) => _obj('save_reply_as_skill', [
    threadId,
    nodeId,
  ], EngineSkillIndex.fromJson);
  @override
  Future<void> removeAppSkill(String skillPath) =>
      _void('remove_app_skill', [skillPath]);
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
  Future<int> exportChatsZip(String destPath) =>
      _int('export_chats_zip', [destPath]);
  @override
  Future<int> importChatsZip(String srcPath) =>
      _int('import_chats_zip', [srcPath]);
  @override
  Future<void> setMcpToken({required String serverId, required String token}) =>
      _void('set_mcp_token', [serverId, token]);
  @override
  Future<bool> hasMcpToken(String serverId) =>
      _bool('has_mcp_token', [serverId]);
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
  Future<void> backupDatabase(String destPath) =>
      _void('backup_database', [destPath]);
  @override
  Future<bool> cancelActiveRun(String threadId) =>
      _bool('cancel_active_run', [threadId]);
  @override
  Future<bool> retryRunNow(String threadId) =>
      _bool('retry_run_now', [threadId]);
  @override
  Future<List<EngineNode>> listNodes(String threadId) =>
      _list('list_nodes', [threadId], EngineNode.fromJson);
  @override
  Future<void> saveDraft(String threadId, String text) =>
      _void('save_draft', [threadId, text]);
  @override
  Future<String?> loadDraft(String threadId) async {
    final m = await _raw('load_draft', [threadId]);
    return m is Map<String, Object?> ? m['text'] as String? : null;
  }

  @override
  Future<EngineSettings> loadSettings() =>
      _obj('load_settings', const [], EngineSettings.fromJson);
  @override
  Future<EngineSettings> saveSettings(EngineSettings settings) =>
      _obj('save_settings', [settings.toJson()], EngineSettings.fromJson);
  @override
  Future<int> getWalletDailySpendMicros() => _int('wallet_daily_spend_micros');
  @override
  Future<List<EnginePurposeUsage>> getWalletUsageByPurpose(DateTime since) =>
      _list('wallet_usage_by_purpose', [
        since.toUtc().millisecondsSinceEpoch,
      ], EnginePurposeUsage.fromJson);
  @override
  Future<EngineUpdateCheck> checkForUpdates({String? feedUrlOverride}) =>
      _obj('check_for_updates', [feedUrlOverride], EngineUpdateCheck.fromJson);
  @override
  Future<String> stageUpdate(String expectedVersion) =>
      _str('stage_update', [expectedVersion]);
  @override
  Future<String> reinstallUpdate(String expectedVersion) =>
      _str('reinstall_update', [expectedVersion]);
  @override
  Future<String?> pendingUpdateVersion() => _optStr('pending_update_version');
  @override
  Future<String> installStagedUpdate() async {
    final m = (await _raw('install_staged_update'))! as Map<String, Object?>;
    return m['android_apk_path'] as String? ?? '';
  }

  @override
  Future<List<EngineSearchHit>> searchNodes(
    String query, {
    String? threadId,
    int limit = 20,
  }) =>
      _list('search_nodes', [query, threadId, limit], EngineSearchHit.fromJson);
  @override
  Future<List<EngineAgentRun>> listAgentRuns({
    String? threadId,
    bool onlyActive = false,
    int limit = 50,
  }) => _list('list_agent_runs', [
    threadId,
    onlyActive,
    limit,
  ], EngineAgentRun.fromJson);
  @override
  Future<EngineSteeringMessage> enqueueSteering({
    required String threadId,
    required String content,
  }) => _obj('enqueue_steering', [
    threadId,
    content,
  ], EngineSteeringMessage.fromJson);
  @override
  Future<List<EngineSteeringMessage>> listPendingSteering(String threadId) =>
      _list('list_pending_steering', [
        threadId,
      ], EngineSteeringMessage.fromJson);
  @override
  Future<void> deleteSteering(String steeringId) =>
      _void('delete_steering', [steeringId]);
  @override
  Future<EnginePowerGuardStatus> powerGuardStatus() =>
      _obj('power_guard_status', const [], EnginePowerGuardStatus.fromJson);
  @override
  Future<int> notifyPowerEvent(String eventKind, {bool? onAc}) {
    final event = eventKind == 'power_source_changed'
        ? <String, Object?>{'event': eventKind, 'on_ac': onAc ?? true}
        : <String, Object?>{'event': eventKind};
    return _int('notify_power_event', [event]);
  }

  @override
  Future<EnginePowerGuardStatus> setAndroidPowerState({
    required bool fgsActive,
    required bool batteryUnrestricted,
  }) => _obj('set_android_power_state', [
    fgsActive,
    batteryUnrestricted,
  ], EnginePowerGuardStatus.fromJson);
  @override
  Future<EngineAgentRun> resolveIndeterminateRun({
    required String runId,
    required bool confirmCompleted,
  }) => _obj('resolve_indeterminate_run', [
    runId,
    confirmCompleted,
  ], EngineAgentRun.fromJson);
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
  }) => _obj('context_breakdown', [
    threadId,
    leafNodeId,
    draft,
  ], EngineContextBreakdown.fromJson);
  @override
  Future<void> allowUnpricedOnce(String threadId) =>
      _void('allow_unpriced_once', [threadId]);
  @override
  Future<void> allowUnpricedMediaOnce() => _void('allow_unpriced_media_once');
  @override
  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(
    String workspaceRoot,
  ) => _optObj('workspace_hooks_status', [
    workspaceRoot,
  ], EngineWorkspaceHooksStatus.fromJson);
  @override
  List<EngineDialectDescriptor> dialectDescriptors() {
    final raw =
        jsonDecode(frb.providerDialectDescriptorsJson()) as List<Object?>;
    return [
      for (final e in raw)
        EngineDialectDescriptor.fromJson(e! as Map<String, Object?>),
    ];
  }

  @override
  String defaultTitlePrompt() => frb.defaultTitlePrompt();
  @override
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => EngineResolvedEndpoint.fromJson(
    jsonDecode(
      frb.resolveProviderEndpointJson(dialect: dialect, baseUrl: baseUrl),
    ) as Map<String, Object?>,
  );
  @override
  Future<List<EngineGroundingSource>> listThreadGrounding(
    String threadId,
  ) async {
    final replies =
        (await _raw('list_thread_grounding', [threadId]))! as List<Object?>;
    return <EngineGroundingSource>[
      for (final r in replies.whereType<Map<String, Object?>>())
        for (final s
            in (r['sources'] as List<Object?>? ?? const [])
                .whereType<Map<String, Object?>>())
          EngineGroundingSource(
            nodeId: r['node_id'] as String? ?? '',
            url: s['url'] as String? ?? '',
            title: s['title'] as String? ?? '',
            citedText: s['cited_text'] as String?,
          ),
    ];
  }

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
      _list('pending_tool_approvals', const [], BistreEvent.fromJson);
  @override
  Future<bool> respondToolApproval({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
  }) => _bool('respond_tool_approval', [
    threadId,
    runId,
    callId,
    _approvalDecision(decision),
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
  }) => _list('list_checkpoints', [threadId, limit], EngineCheckpoint.fromJson);
  @override
  Future<Uint8List?> getCheckpointBlob(String checkpointId) =>
      frb.getCheckpointBlob(checkpointId: checkpointId);
  @override
  Future<EngineNode> compactThread({
    required String threadId,
    int keepRecentTurns = 4,
    String? customSummary,
    String? instructions,
  }) => _obj('compact_thread', [
    threadId,
    keepRecentTurns,
    customSummary,
    instructions,
  ], EngineNode.fromJson);
  @override
  Future<EngineNode> rewriteCompactionSummary({
    required String threadId,
    required String nodeId,
    required String content,
  }) => _obj('rewrite_compaction_summary', [
    threadId,
    nodeId,
    content,
  ], EngineNode.fromJson);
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
  Future<String?> getContextStartPin(String threadId) =>
      _optStr('get_context_start_pin', [threadId]);
  @override
  Future<EngineMcpDiscoveryReport> discoverMcpServer(
    EngineMcpServerConfig server,
  ) => _obj('discover_mcp_server', [
    server.toJson(),
  ], EngineMcpDiscoveryReport.fromJson);
  @override
  Future<EngineMcpRegistryPage> searchMcpRegistry(
    String query, {
    String? cursor,
  }) => _obj('search_mcp_registry', [
    query,
    cursor,
  ], EngineMcpRegistryPage.fromJson);
  @override
  Future<String?> getKvMeta(String key) => _optStr('get_kv_meta', [key]);
  @override
  Future<void> setKvMeta(String key, String value) =>
      _void('set_kv_meta', [key, value]);
  @override
  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope}) =>
      _list('list_memory_entries', [scope], EngineMemoryEntry.fromJson);
  @override
  Future<EngineMemoryEntry> upsertMemoryEntry({
    String? id,
    required String scope,
    required String scopeId,
    required String key,
    required String content,
    bool pinned = false,
  }) => _obj('upsert_memory_entry', [
    id,
    scope,
    scopeId,
    key,
    content,
    pinned,
  ], EngineMemoryEntry.fromJson);
  @override
  Future<void> deleteMemoryEntry(String entryId) =>
      _void('delete_memory_entry', [entryId]);
  @override
  Future<List<EngineSkillIndex>> discoverWorkspaceSkills(
    String workspaceRoot,
  ) => _list('discover_workspace_skills', [
    workspaceRoot,
  ], EngineSkillIndex.fromJson);
  @override
  Future<String> loadSkillBody(String workspaceRoot, String skillPath) =>
      _str('load_skill_body', [workspaceRoot, skillPath]);
  @override
  Future<List<EngineCronJob>> listCronJobs() =>
      _list('list_cron_jobs', const [], EngineCronJob.fromJson);
  @override
  Future<EngineCronJob> upsertCronJob(EngineCronJob job) =>
      _obj('upsert_cron_job', [job.toJson()], EngineCronJob.fromJson);
  @override
  Future<void> deleteCronJob(String jobId) => _void('delete_cron_job', [jobId]);
  @override
  Future<EngineThread> generateThreadTitle(String threadId) =>
      _obj('generate_thread_title', [threadId], EngineThread.fromJson);
  @override
  Future<EngineNode> translateNode({
    required String threadId,
    required String nodeId,
    String? targetLanguage,
  }) => _obj('translate_node', [
    threadId,
    nodeId,
    targetLanguage,
  ], EngineNode.fromJson);
  @override
  Future<EngineInspectedRequest> inspectNextRequest({
    required String threadId,
    required String draft,
  }) => _obj('inspect_next_request', [
    threadId,
    draft,
  ], EngineInspectedRequest.fromJson);
  @override
  Future<String> exportProviderShareCode({
    required String providerId,
    bool includeApiKey = false,
  }) => _str('export_provider_share_code', [providerId, includeApiKey]);
  @override
  Future<EngineProvider> importProviderShareCode(String code) =>
      _obj('import_provider_share_code', [code], EngineProvider.fromJson);
  @override
  Future<List<EngineNode>> listNodesWindow({
    required String threadId,
    String? beforeNodeId,
    required int limit,
  }) => _list('list_nodes_window', [
    threadId,
    beforeNodeId,
    limit,
  ], EngineNode.fromJson);
  @override
  Future<List<EngineNode>> listNodesWindowAround({
    required String threadId,
    required String anchorNodeId,
    int before = 30,
    int after = 30,
  }) => _list('list_nodes_window_around', [
    threadId,
    anchorNodeId,
    before,
    after,
  ], EngineNode.fromJson);
  @override
  Future<EngineThreadSummary> listThreadSummary(String threadId) =>
      _obj('list_thread_summary', [threadId], EngineThreadSummary.fromJson);
  @override
  Future<List<EngineNode>> listPinnedNodes(String threadId) =>
      _list('list_pinned_nodes', [threadId], EngineNode.fromJson);
  @override
  Future<List<EngineTreeOutlineNode>> listTreeOutline(String threadId) =>
      _list('list_tree_outline', [threadId], EngineTreeOutlineNode.fromJson);
  @override
  Future<List<EngineUnreadDoneEntry>> listUnreadDoneSummary() => _list(
    'list_unread_done_summary',
    const [],
    EngineUnreadDoneEntry.fromJson,
  );
  @override
  Future<int> getThreadSpendMicros(String threadId) =>
      _int('thread_spend_micros', [threadId]);
  @override
  Future<int> threadHistoryRev(String threadId) =>
      _int('thread_history_rev', [threadId]);
  @override
  Future<String> transcribeDictationAudio(List<int> wavBytes) =>
      frb.transcribeDictationAudio(wavBytes: wavBytes);
  @override
  Future<List<EngineBackgroundTask>> listBackgroundTasks({
    String? threadId,
    int limit = 50,
  }) => _list('list_background_tasks', [
    threadId,
    limit,
  ], EngineBackgroundTask.fromJson);
  @override
  Future<bool> killBackgroundTask(String taskId) =>
      _bool('kill_background_task', [taskId]);
  @override
  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String taskId) =>
      _optObj('get_background_task_output', [
        taskId,
      ], EngineBackgroundTask.fromJson);
  @override
  Stream<BistreEvent> subscribeEvents() =>
      frb.subscribeEvents().map(BistreEvent.fromFrame);
  @override
  Future<void> shutdown() => frb.shutdownRuntime();
}
