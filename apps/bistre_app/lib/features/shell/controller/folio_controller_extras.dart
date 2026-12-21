import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/scheduler.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'thread_store.dart';
import 'ui_display_prefs.dart';

mixin FolioExtrasMixin on FolioControllerBase {
  /// The workspace's `.bistre/hooks.json` and whether it is approved; `null` when none.
  EngineWorkspaceHooksStatus? get workspaceHooks => threadStore.workspaceHooks;

  /// Core's built-in title prompt, shown while the title prompt setting is empty.
  String get builtInTitlePrompt => gateway.defaultTitlePrompt();

  /// The URLs a provider is called at, for the settings preview.
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => gateway.resolveProviderEndpoint(dialect, baseUrl);

  /// Core's descriptor for an API format id; `null` for an unknown id.
  EngineDialectDescriptor? dialectDescriptor(String dialect) {
    return gateway
        .dialectDescriptors()
        .where((d) => d.id == dialect)
        .firstOrNull;
  }

  /// Web sources of the open chat's replies, oldest first.
  List<EngineGroundingSource> get threadGrounding =>
      threadStore.threadGrounding;

  /// The sources one reply used.
  List<EngineGroundingSource> groundingFor(String nodeId) =>
      threadStore.groundingByNode[nodeId] ?? const <EngineGroundingSource>[];

  /// Reloads the open chat's sources; a reply for a chat that is no longer open is dropped.
  @override
  Future<int> refreshThreadGrounding({
    bool notifyOnComplete = true,
    int? generation,
  }) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return 0;
    try {
      final sources = await gateway.listThreadGrounding(threadId);
      if (!isCurrentThread(threadId, generation)) return 0;
      threadStore.threadGrounding = sources;
      final byNode = <String, List<EngineGroundingSource>>{};
      for (final s in sources) {
        (byNode[s.nodeId] ??= <EngineGroundingSource>[]).add(s);
      }
      threadStore.groundingByNode = byNode;
      if (notifyOnComplete) notify(StoreMask.thread);
      return StoreMask.thread;
    } catch (e) {
      noteNonFatal('thread_grounding', e);
      return 0;
    }
  }

  /// Reloads the hooks of the current workspace folder.
  Future<void> refreshWorkspaceHooks() async {
    final root = threadStore.workspaceRootPath;
    if (root.isEmpty) {
      if (threadStore.workspaceHooks == null) return;
      threadStore.workspaceHooks = null;
      notify(StoreMask.thread);
      return;
    }
    var mask = StoreMask.thread;
    try {
      threadStore.workspaceHooks = await gateway.workspaceHooksStatus(root);
    } catch (e) {
      threadStore.workspaceHooks = null;
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      mask |= StoreMask.sessionComposer;
    }
    notify(mask);
  }

  /// Approves the hooks file exactly as shown; a file changed meanwhile is refused by core.
  Future<void> approveWorkspaceHooks() async {
    final status = threadStore.workspaceHooks;
    final root = threadStore.workspaceRootPath;
    if (status == null || root.isEmpty) return;
    try {
      await gateway.approveWorkspaceHooks(root, status.digest);
      showToast(L10nKey.toastSettingsSaved);
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
    }
    await refreshWorkspaceHooks();
  }

  DefaultModelsConfig get defaultModels => catalog.defaultModels;

  /// The provider and speech model that read replies aloud, or null for the system voice.
  ({EngineProvider provider, String modelId})? get readAloudModel {
    final dm = catalog.defaultModels;
    final model = dm.speechModelId.trim();
    if (model.isEmpty) return null;
    final provider = providers
        .where((p) => p.id == dm.speechProviderId)
        .firstOrNull;
    return provider == null ? null : (provider: provider, modelId: model);
  }

  /// The latest messages a request sends, 0 for every message.
  int get historyMessageLimit => prefs.historyMessageLimit;

  Future<void> setHistoryMessageLimit(int limit) async {
    if (!kHistoryLimits.contains(limit)) return;
    prefs.historyMessageLimit = limit;
    notify(StoreMask.prefs);
    await gateway
        .setKvMeta(kHistoryLimitKvKey, '$limit')
        .catchError((Object e) => noteNonFatal('history_limit_save', e));
  }

  String get messageNavVisibility => prefs.uiPrefs.messageNavVisibility;
  List<String> get workspaceFolders => threadStore.workspaceFolders;
  String get activeGitBranch => threadStore.activeGitBranch;
  bool get splitViewOpen => prefs.splitViewOpen;
  String? get splitSecondaryThreadId => prefs.splitSecondaryThreadId;

  Map<String, Object?>? _decodeKvMap(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final decoded = jsonDecode(raw);
    return decoded is Map<String, Object?> ? decoded : null;
  }

  Future<void> loadExtendedKvPrefs() async {
    try {
      // `settings.ui_prefs` is already loaded at boot, before the first chat opens.
      final (rawDm, rawLimit, rawMedia, rawFolders, _) = await (
        gateway.getKvMeta('settings.default_models'),
        gateway.getKvMeta(kHistoryLimitKvKey),
        gateway.getKvMeta(MediaOptions.kvKey),
        gateway.getKvMeta('agent.workspace_folders'),
        loadProjects(),
      ).wait;
      final dmMap = _decodeKvMap(rawDm);
      if (dmMap != null) {
        catalog.defaultModels = DefaultModelsConfig.fromJson(dmMap);
      }
      final limit = int.tryParse(rawLimit ?? '') ?? 0;
      prefs.historyMessageLimit = kHistoryLimits.contains(limit) ? limit : 0;
      // The tray and run-at-startup are re-applied each launch: the host forgets the tray,
      // and an update may have moved the app.
      if (prefs.uiPrefs.systemTrayEnabled) {
        unawaited(BistreDesktopHost.setTrayEnabled(true));
      }
      if (prefs.uiPrefs.runOnStartup) {
        unawaited(BistreDesktopHost.setAutoStart(true));
      }
      unawaited(
        BistreDesktopHost.setQuickEntryHotkey(prefs.uiPrefs.quickEntryShortcut),
      );
      final mediaMap = _decodeKvMap(rawMedia);
      if (mediaMap != null) {
        prefs.mediaOptions = MediaOptions.fromJson(mediaMap);
      }
      prefs.disabledThinkingLevels = prefs.settings.disabledThinkingLevels
          .toSet();
      if (rawFolders != null && rawFolders.trim().isNotEmpty) {
        final decoded = jsonDecode(rawFolders);
        if (decoded is List<Object?>) {
          threadStore.workspaceFolders = decoded
              .whereType<String>()
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
        }
      } else if (threadStore.workspaceRootPath.isNotEmpty) {
        threadStore.workspaceFolders = <String>[threadStore.workspaceRootPath];
      }
      // Defer `.git/HEAD` filesystem probe until after Frame 1 paints.
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!session.disposed) unawaited(refreshGitBranch());
      });
    } catch (e) {
      noteNonFatal('load_extended_prefs', e);
    }
  }

  /// Saves the composer's format choice across image, video, and audio modalities.
  Future<void> setMediaOptions(MediaOptions next) async {
    prefs.mediaOptions = next;
    notify(StoreMask.prefs);
    await _saveKvJson(MediaOptions.kvKey, next.toJson(), 'media_options_save');
  }

  Future<void> _saveKvJson(String key, Object value, String where) async {
    try {
      await gateway.setKvMeta(key, jsonEncode(value));
    } catch (e) {
      noteNonFatal(where, e);
    }
  }

  /// Toggles whether a slider thinking level (`off` .. `max`) is shown in the picker.
  Future<void> toggleDisabledThinkingLevel(String levelKey) async {
    final next = Set<String>.of(prefs.disabledThinkingLevels);
    if (!next.add(levelKey)) next.remove(levelKey);
    prefs.disabledThinkingLevels = next;
    notify(StoreMask.prefs);
    await updateSettings(
      prefs.settings.copyWith(disabledThinkingLevels: next.toList()..sort()),
    );
  }

  Future<void> saveDefaultModels(DefaultModelsConfig next) async {
    catalog.defaultModels = next;
    notify(StoreMask.provider);
    await _saveKvJson(
      'settings.default_models',
      next.toJson(),
      'save_default_models',
    );
    showToast(L10nKey.toastSettingsSaved);
  }

  Future<void> saveUiPrefs(UiDisplayPrefs next, {bool quiet = false}) async {
    prefs.uiPrefs = next;
    notify(StoreMask.prefsAppearance);
    await _saveKvJson(kUiPrefsKvKey, next.toJson(), 'save_ui_prefs');
    if (!quiet) showToast(L10nKey.toastSettingsSaved);
  }

  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) async {
    try {
      final decoded = _decodeKvMap(
        await gateway.getKvMeta('provider.adv:$providerId'),
      );
      if (decoded != null) return ProviderAdvancedConfig.fromJson(decoded);
    } catch (e) {
      noteNonFatal('load_provider_adv', e);
    }
    return const ProviderAdvancedConfig();
  }

  Future<void> saveProviderAdvanced(
    String providerId,
    ProviderAdvancedConfig cfg,
  ) async {
    await _saveKvJson(
      'provider.adv:$providerId',
      cfg.toJson(),
      'save_provider_adv',
    );
    catalog.contextLimitModel = '';
    notify(StoreMask.provider);
  }

  /// Tests a provider connection live and shows a centered floating pill toast with timing & count.
  Future<void> testProviderConnection(String providerId) async {
    final sw = Stopwatch()..start();
    await fetchModelsForProvider(providerId);
    sw.stop();
    final models = modelsForProvider(providerId);
    if (session.lastDiagnosticKey == null) {
      showToast(
        L10nKey.toastProviderConnectionOk,
        args: <String, Object?>{
          'durationMs': sw.elapsedMilliseconds,
          'count': models.length,
        },
        tone: ToastTone.ok,
      );
    } else {
      // Name the URL that was tried; the typed reason shows with the provider.
      final p = providers.where((x) => x.id == providerId).firstOrNull;
      final url = p == null
          ? ''
          : gateway.resolveProviderEndpoint(p.dialect, p.baseUrl).modelsUrl;
      showToast(
        L10nKey.toastProviderConnectionFailed,
        args: <String, Object?>{'url': url},
        tone: ToastTone.error,
        duration: const Duration(seconds: 6),
      );
    }
  }

  Future<void> _syncWorkspaceFolders() async {
    await gateway.setKvMeta(
      'agent.workspace_folders',
      jsonEncode(threadStore.workspaceFolders),
    );
    final first = threadStore.workspaceFolders.isEmpty
        ? ''
        : threadStore.workspaceFolders.first;
    await setWorkspaceRootPath(first);
    unawaited(refreshGitBranch());
  }

  void _clearActiveGitBranch() {
    if (threadStore.activeGitBranch.isEmpty) return;
    threadStore.activeGitBranch = '';
    notify(StoreMask.thread);
  }

  Future<void> addWorkspaceFolder(String path) async {
    final clean = path.trim();
    if (clean.isEmpty) return;
    if (!threadStore.workspaceFolders.contains(clean)) {
      threadStore.workspaceFolders = <String>[
        ...threadStore.workspaceFolders,
        clean,
      ];
    }
    await _syncWorkspaceFolders();
  }

  Future<void> removeWorkspaceFolder(String path) async {
    threadStore.workspaceFolders = threadStore.workspaceFolders
        .where((f) => f != path)
        .toList();
    await _syncWorkspaceFolders();
  }

  Future<void> clearWorkspaceFolders() async {
    threadStore.workspaceFolders = const <String>[];
    threadStore.activeGitBranch = '';
    await _syncWorkspaceFolders();
  }

  Future<void> refreshGitBranch() async {
    final root = workspaceRootPath.trim();
    threadStore.branchRoot = root;
    if (root.isEmpty || !BistreDesktopHost.isSafeLocalFolder(root)) {
      _clearActiveGitBranch();
      return;
    }
    try {
      final head = File('$root/.git/HEAD');
      final raw = (await readFileStringCapped(head, kMaxGitHeadBytes)).trim();
      if (session.disposed || threadStore.branchRoot != root) return;
      const prefix = 'ref: refs/heads/';
      threadStore.activeGitBranch = raw.startsWith(prefix)
          ? raw.substring(prefix.length).trim()
          : (raw.length > 8 ? raw.substring(0, 8) : raw);
      notify(StoreMask.thread);
    } on FileSystemException {
      if (session.disposed || threadStore.branchRoot != root) return;
      _clearActiveGitBranch();
    }
  }

  /// Imports MCP servers from a standard `.mcp.json` / `mcp.json` file (`enabled: false` default).
  Future<int> importMcpJsonFile(String filePath) async {
    try {
      final file = File(filePath);
      final raw = await readFileStringCapped(file, kMaxMcpConfigBytes);
      final decoded = jsonDecode(raw);
      final imported = <EngineMcpServerConfig>[];
      void parseEntry(String name, Map<String, Object?> obj) {
        final url = (obj['url'] as String? ?? '').trim();
        final cmd = Platform.isAndroid
            ? ''
            : (obj['command'] as String? ?? '').trim();
        final rawArgs = obj['args'];
        final argList = rawArgs is List<Object?>
            ? rawArgs.whereType<String>().toList(growable: false)
            : const <String>[];
        if (url.isEmpty && cmd.isEmpty) return;
        imported.add(
          EngineMcpServerConfig(
            id: 'mcp_imp_${DateTime.now().microsecondsSinceEpoch}_${imported.length}',
            name: name.trim().isEmpty ? 'Imported MCP' : name.trim(),
            transport: url.isNotEmpty ? 'http' : 'stdio',
            url: url,
            command: cmd,
            args: argList,
            enabled: false,
          ),
        );
      }

      if (decoded is Map<String, Object?>) {
        final servers = decoded['mcpServers'] ?? decoded['servers'];
        if (servers is Map<String, Object?>) {
          for (final e in servers.entries) {
            if (e.value is Map<String, Object?>) {
              parseEntry(e.key, e.value! as Map<String, Object?>);
            }
          }
        }
      } else if (decoded is List<Object?>) {
        for (final item in decoded.whereType<Map<String, Object?>>()) {
          parseEntry(item['name'] as String? ?? '', item);
        }
      }
      for (final srv in imported) {
        await addMcpServer(srv);
      }
      if (imported.isNotEmpty) {
        showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
      }
      return imported.length;
    } catch (e) {
      noteNonFatal('mcp_import', e);
      return 0;
    }
  }

  Future<List<EngineNode>> loadThreadPreviewNodes(String threadId) async {
    try {
      final page = await loadNodes(threadId);
      return ThreadStore.activeBranchOf(page.nodes, hasEarlier: page.earlier);
    } catch (e) {
      noteNonFatal('split_preview_nodes', e);
      return const <EngineNode>[];
    }
  }

  void toggleSplitView({String? secondaryThreadId}) {
    if (prefs.splitViewOpen && secondaryThreadId == null) {
      prefs.splitViewOpen = false;
      prefs.splitSecondaryThreadId = null;
    } else {
      prefs.splitViewOpen = true;
      prefs.splitSecondaryThreadId =
          secondaryThreadId ??
          threadStore.threads
              .where((t) => t.id != threadStore.activeThread?.id)
              .firstOrNull
              ?.id ??
          threadStore.activeThread?.id;
    }
    notify(StoreMask.prefs);
  }

  @override
  Future<void> handleHostActionRequested(HostActionRequestedEvent event) async {
    if (event.requestId.isEmpty) return;
    Map<String, Object?> parsed;
    try {
      final decoded = jsonDecode(event.actionJson);
      parsed = decoded is Map<String, Object?>
          ? decoded
          : const <String, Object?>{};
    } on FormatException {
      await gateway.respondHostAction(
        requestId: event.requestId,
        ok: false,
        outputText: 'Malformed host action payload.',
      );
      return;
    }
    if (parsed['action'] == 'termux_shell') {
      final res = await BistrePowerGuardHost.runTermuxShell(
        command: parsed['command'] as String? ?? '',
        workDir: parsed['work_dir'] as String?,
        timeoutMs: (parsed['timeout_ms'] as num?)?.toInt() ?? 30000,
      );
      await gateway.respondHostAction(
        requestId: event.requestId,
        ok: res.ok,
        outputText: res.outputText,
      );
      return;
    }
    final res = await BistreDesktopHost.runComputerUseAction(parsed);
    await gateway.respondHostAction(
      requestId: event.requestId,
      ok: res['ok'] as bool? ?? false,
      outputText: res['outputText'] as String? ?? '',
      imageBase64: res['imageBase64'] as String?,
    );
  }

  /// Restores a chat deleted less than 8 s ago.
  @override
  Future<void> undoDeleteThread(String threadId) async {
    final timer = threadStore.pendingThreadDeletes.remove(threadId);
    threadStore.pendingDeleteTokens.remove(threadId);
    if (timer == null || session.disposed) return;
    timer.cancel();
    dismissToast();
    var mask = StoreMask.thread;
    try {
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (!session.disposed) showToast(L10nKey.toastRestored);
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      mask |= StoreMask.sessionComposer;
    }
    notify(mask);
  }

  /// Commits every chat still inside its Undo window (app pause, close, or dispose).
  @override
  Future<void> flushPendingDeletes() async {
    final ids = threadStore.pendingThreadDeletes.keys.toList();
    if (ids.isEmpty) return;
    for (final id in ids) {
      threadStore.pendingThreadDeletes.remove(id)?.cancel();
      threadStore.pendingDeleteTokens.remove(id);
    }
    try {
      if (ids.length == 1) {
        await gateway.deleteThread(ids.first);
      } else {
        await gateway.deleteThreadsBatch(ids);
      }
    } catch (e) {
      noteNonFatal('flush_pending_delete', e);
    }
  }

  Future<void> renameThread(String threadId, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    threadStore.manuallyRenamedThreads.add(threadId);
    await guardVoid(() async {
      final updated = await gateway.updateThread(
        threadId: threadId,
        title: trimmed,
      );
      threadStore
        ..threads = withoutPendingDeletes(await gateway.listThreads())
        ..replaceActiveIfMatch(updated);
      notify(StoreMask.thread);
    });
  }

  Future<void> rewindCheckpoint(String checkpointId) async {
    final active = threadStore.activeThread;
    final root = workspaceRootPath;
    if (active == null || root.isEmpty) return;
    await guardVoid(() async {
      await gateway.rewindCheckpoint(
        workspaceRoot: root,
        checkpointId: checkpointId,
      );
      threadStore.checkpoints = await gateway.listCheckpoints(active.id);
      showToast(L10nKey.toolRewoundToast);
      notify(StoreMask.thread);
    });
  }

  /// Lazily loads raw pre-image bytes for one checkpoint on demand without carrying blobs in lists.
  Future<Uint8List?> loadCheckpointBlob(String checkpointId) async {
    try {
      return await gateway.getCheckpointBlob(checkpointId);
    } catch (e) {
      noteNonFatal('checkpoint_blob', e);
      return null;
    }
  }

  Future<void> toggleContextStartPin(String nodeId) async {
    final active = threadStore.activeThread;
    if (active == null) return;
    final nextPin = threadStore.pinnedContextNodeId == nodeId ? null : nodeId;
    await guardVoid(() async {
      threadStore.pinnedContextNodeId = await gateway.setContextStartPin(
        threadId: active.id,
        nodeId: nextPin,
      );
      showToast(nextPin != null ? L10nKey.toastPinned : L10nKey.toastUnpinned);
      notify(StoreMask.threadCtx);
    });
  }
}
