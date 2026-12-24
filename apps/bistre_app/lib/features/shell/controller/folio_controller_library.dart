import 'dart:async';
import 'dart:convert';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/async_panel_state.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/composer/prompt_library_ops.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

mixin FolioLibraryMixin on FolioControllerBase {
  /// The open chat's files, newest first (loaded by [refreshChatFiles]).
  List<EngineChatFile> get chatFiles =>
      catalog.library.chatFilesSlot.threadId == threadStore.activeThread?.id
      ? catalog.library.chatFiles
      : const <EngineChatFile>[];

  bool get chatFilesLoading => catalog.library.chatFilesSlot.loading;
  Object? get chatFilesError => catalog.library.chatFilesSlot.error;
  bool get checkpointsLoading => catalog.library.checkpointsSlot.loading;
  Object? get checkpointsError => catalog.library.checkpointsSlot.error;

  Future<int> _loadSlot<T>(
    AsyncLoadSlot slot,
    String op,
    int mask,
    Future<T> Function(String threadId) fetch,
    void Function(T data) apply, {
    bool notifyChanges = true,
    int? generation,
  }) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return 0;
    final seq = slot.begin();
    bool stale() => !isCurrentThread(threadId, generation) || seq != slot.seq;
    if (notifyChanges &&
        SchedulerBinding.instance.schedulerPhase !=
            SchedulerPhase.persistentCallbacks) {
      notify(mask);
    }
    try {
      final data = await fetch(threadId);
      if (stale()) return 0;
      apply(data);
      slot.succeed(threadId);
    } catch (e) {
      noteNonFatal(op, e);
      if (stale()) return 0;
      slot.fail(e);
    }
    if (notifyChanges) notify(mask);
    return mask;
  }

  List<EngineSkillIndex> get appSkills => catalog.library.appSkills;
  bool get installingSkill => catalog.library.installingSkill;

  List<PromptPreset> get promptPresets {
    final systemPrompts = catalog.library.promptTemplates
        .where((p) => p.isSystemScope && !p.isHidden)
        .toList(growable: false);
    if (catalog.library.promptsLoaded || systemPrompts.isNotEmpty) {
      return <PromptPreset>[
        for (final p in systemPrompts)
          PromptPreset(id: p.id, name: p.title, text: p.body),
      ];
    }
    final raw = prefs.settings.promptPresetsJson;
    if (catalog.library.presetsSourceJson != raw) {
      catalog.library
        ..presetsSourceJson = raw
        ..presets = _parsePresets(raw);
    }
    return catalog.library.presets;
  }

  bool get dataWipePending => catalog.library.wipePending;
  String? get activeProjectWorkspaceId => prefs.activeProjectWorkspaceId;
  EngineProject? get activeProjectWorkspace =>
      prefs.activeProjectWorkspaceId == null
      ? null
      : catalog.projects
            .where((p) => p.id == prefs.activeProjectWorkspaceId)
            .firstOrNull;

  void openProjectWorkspace(String projectId) {
    final target = catalog.projects.where((p) => p.id == projectId).firstOrNull;
    if (target == null) return;
    prefs
      ..activeProjectWorkspaceId = projectId
      ..commandPaletteOpen = false
      ..settingsOpen = false
      ..projectEditorOpen = false
      ..assistantEditorOpen = false;
    notify(StoreMask.prefs);
    unawaited(
      refreshAgentWorkspace(this, workspaceRootPath: target.folderPath),
    );
  }

  void closeProjectWorkspace() {
    if (prefs.activeProjectWorkspaceId == null) return;
    prefs.activeProjectWorkspaceId = null;
    notify(StoreMask.prefs);
  }

  Future<EngineWorkspaceHooksStatus?> projectHooks(String folder) async =>
      folder.trim().isEmpty
      ? null
      : guardNullable(() => gateway.workspaceHooksStatus(folder.trim()));

  Future<void> approveProjectHooks(String folder, String digest) =>
      guardVoid(() async {
        await gateway.approveWorkspaceHooks(folder.trim(), digest);
        showToast(L10nKey.toastSettingsSaved);
      });

  void openProjectEditor(String projectId) {
    catalog.editingProjectId = projectId;
    prefs.openInlineEditor(project: true);
    notify(StoreMask.catalog | StoreMask.prefs);
  }

  void openProjectSettings([String? projectId]) {
    if (projectId != null) catalog.editingProjectId = projectId;
    openSettings(SettingsTab.projects);
  }

  void openAssistantSettings([String? assistantId]) {
    if (assistantId != null) catalog.editingAssistantId = assistantId;
    openSettings(SettingsTab.assistants);
  }

  @override
  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => _loadSlot<List<EngineChatFile>>(
    catalog.library.chatFilesSlot,
    'chat_files',
    StoreMask.catalog,
    gateway.listChatFiles,
    (files) => catalog.library.chatFiles = files,
    notifyChanges: notifyOnComplete,
    generation: generation,
  );

  Future<void> refreshCheckpoints() => _loadSlot<List<EngineCheckpoint>>(
    catalog.library.checkpointsSlot,
    'checkpoints_refresh',
    StoreMask.thread,
    gateway.listCheckpoints,
    (cps) => threadStore.checkpoints = cps,
  );

  Future<void> ensureLibraryLoaded() async {
    if (catalog.library.loaded) return;
    catalog.library.loaded = true;
    await refreshLibrary();
  }

  @override
  Future<void> refreshLibrary() => nonFatalVoid('library_refresh', () async {
    final raw = prefs.settings.promptPresetsJson;
    final prompts = await gateway.listPromptTemplates(includeHidden: true);
    catalog.library
      ..loaded = true
      ..promptsLoaded = true
      ..appSkills = await gateway.listAppSkills()
      ..wipePending = await gateway.dataWipePending()
      ..promptTemplates = List<EnginePromptTemplate>.unmodifiable(prompts)
      ..presetsSourceJson = raw
      ..presets = _parsePresets(raw);
    notify(StoreMask.catalog);
  });

  List<PromptPreset> _parsePresets(String? raw) {
    final decoded = tryDecodeJson(
      raw,
      (e) => noteNonFatal('prompt_presets_parse', e),
    );
    if (decoded is! List) return const <PromptPreset>[];
    return <PromptPreset>[
      for (final item in decoded.take(kMaxPromptPresets))
        if (item case {'name': final String name, 'text': final String text})
          PromptPreset(name: name, text: text),
    ];
  }

  /// Installs a skill from a GitHub link or a folder, `SKILL.md`, or zip path.
  Future<bool> installSkill(String source) async {
    final clean = source.trim();
    if (clean.isEmpty || catalog.library.installingSkill) return false;
    catalog.library.installingSkill = true;
    notify(StoreMask.catalog);
    try {
      return await _mutateAppSkills(
        () => gateway.installSkill(clean),
        L10nKey.toastSkillInstalled,
        tone: ToastTone.ok,
      );
    } finally {
      catalog.library.installingSkill = false;
      notify(StoreMask.catalog);
    }
  }

  Future<bool> _mutateAppSkills(
    Future<void> Function() action,
    L10nKey toast, {
    ToastTone tone = ToastTone.info,
  }) => guardBool(() async {
    await action();
    catalog.library.appSkills = await gateway.listAppSkills();
    showToast(toast, tone: tone);
    notify(StoreMask.catalog);
  });

  /// Saves the reply [node] as a new skill named by its chat.
  Future<void> saveReplyAsSkill(EngineNode node) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    await _mutateAppSkills(
      () => gateway.saveReplyAsSkill(threadId: threadId, nodeId: node.id),
      L10nKey.toastSkillSaved,
      tone: ToastTone.ok,
    );
  }

  Future<void> removeAppSkill(EngineSkillIndex skill) => _mutateAppSkills(
    () => gateway.removeAppSkill(skill.path),
    L10nKey.toastDeleted,
  );

  /// `/draft`: the user's next message drafted by the chat's model, or null when it failed
  /// (the reason shows as the chat's notice).
  Future<String?> draftNextMessage(String note) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return null;
    return guardNullable<String>(() async {
      final text = await gateway.draftNextMessage(
        threadId: threadId,
        note: note.trim(),
      );
      notify(StoreMask.thread);
      return text;
    });
  }

  /// `/guide`: regenerates the chat's last reply following [direction].
  Future<void> guideLastReply(String direction) async {
    final last = visibleBranchNodes.lastOrNull;
    if (last == null || last.role != 'assistant' || isStreaming) return;
    await regenerateFromAssistantNode(last, guidance: direction.trim());
  }

  /// Writes every chat with its files to a zip at [destPath].
  Future<bool> exportChatsZip(String destPath, {bool notifySuccess = true}) =>
      guardControllerBoolToast(
        this,
        () => gateway.exportChatsZip(destPath),
        notifySuccess ? L10nKey.toastExported : null,
      );

  /// Imports the chats (and, from a zip, their files) at [srcPath].
  Future<void> importChatsZip(String srcPath) => guardControllerBoolToast(
    this,
    () async {
      await gateway.importChatsZip(srcPath);
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      catalog.storageStats = await gateway.getStorageStats();
      notify(StoreMask.thread | StoreMask.catalog);
    },
    L10nKey.toastImported,
  );

  Future<void> _setDataWipe(Future<void> Function() action) =>
      guardVoid(() async {
        await action();
        catalog.library.wipePending = await gateway.dataWipePending();
        notify(StoreMask.catalog);
      });

  /// Marks everything on this device for erasing at the next start.
  Future<void> requestDataWipe() => _setDataWipe(gateway.requestDataWipe);

  Future<void> cancelDataWipe() => _setDataWipe(gateway.cancelDataWipe);

  /// Whether the MCP server [serverId] has a token saved (false when the vault cannot say).
  Future<bool> hasMcpToken(String serverId) =>
      runNonFatal('mcp_token_load', () => gateway.hasMcpToken(serverId), false);

  /// Saves [token] as the MCP server's token; blank removes it. Returns whether it was saved.
  Future<bool> setMcpToken(String serverId, String token) =>
      guardControllerBoolToast(
        this,
        () => gateway.setMcpToken(serverId: serverId, token: token.trim()),
        L10nKey.toastSettingsSaved,
        ToastTone.ok,
      );

  /// The opening message of [assistantId]'s new chats ('' for none).
  Future<String> assistantGreeting(String assistantId) => runNonFatal(
    'assistant_greeting_load',
    () async => await gateway.getKvMeta('$kGreetingKvPrefix$assistantId') ?? '',
    '',
  );

  /// Saves [text] as [assistantId]'s opening message; blank (which core skips) removes it.
  Future<void> setAssistantGreeting(String assistantId, String text) =>
      guardVoid(
        () => gateway.setKvMeta('$kGreetingKvPrefix$assistantId', text.trim()),
      );

  /// Saves [text] as a system-scoped prompt named by its first line; an existing preset of
  /// that name is updated in place in the SQLite prompt library.
  Future<void> savePromptPreset(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final firstLine = clean.split('\n').first.trim();
    final name = firstLine.characters.take(kPromptPresetNameChars).toString();
    final existing = catalog.library.promptTemplates
        .where((p) => p.isSystemScope && p.title == name && !p.isBuiltin)
        .firstOrNull;
    await savePromptTemplate(
      EnginePromptTemplate(
        id: existing?.id ?? '',
        title: name,
        body: clean,
        tags: existing?.tags ?? const <String>[],
        scope: 'system',
      ),
    );
  }

  Future<void> deletePromptPreset(PromptPreset preset) async {
    final targetId = preset.id.isNotEmpty
        ? preset.id
        : catalog.library.promptTemplates
              .where((p) => p.isSystemScope && p.title == preset.name)
              .firstOrNull
              ?.id;
    if (targetId != null) {
      await deletePromptTemplate(targetId, showDeletedToast: false);
    }
  }

  // --- MCP Server Catalog & Bulk Chat Clear ---

  Future<bool> _persistMcpList(
    List<EngineMcpServerConfig> list, {
    L10nKey? toast,
  }) => persistControllerKv(
    this,
    'agent.mcp_servers',
    jsonEncode([for (final s in list) s.toJson()]),
    savedToastKey: toast,
  );

  @override
  Future<void> persistMcpServers({L10nKey? toast}) async {
    if (await _persistMcpList(catalog.mcpServers, toast: toast)) {
      notify(StoreMask.catalog);
    }
  }

  Future<void> addMcpServer(EngineMcpServerConfig server) async {
    final list = catalog.mcpServers;
    if (await _persistMcpList([
      ...list,
      server,
    ], toast: L10nKey.toastSettingsSaved)) {
      catalog.mcpServers = [...list, server.withoutPlaintextEnv()];
      notify(StoreMask.catalog);
    }
  }

  Future<void> removeMcpServer(String serverId) async =>
      catalog.pendingDeletes.removeMcpServer(this, serverId);

  /// One page of MCP Registry results; `null` when the registry could not be reached.
  Future<EngineMcpRegistryPage?> searchMcpRegistry(
    String query, {
    String? cursor,
  }) => runNonFatal(
    'mcp_registry',
    () => gateway.searchMcpRegistry(query, cursor: cursor),
    null,
  );

  /// Discovers tools on [server], returning a structured outcome to Settings > Agent
  /// without mutating chat-scoped `session.lastDiagnosticKey`.
  Future<McpDiscoveryOutcome> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async {
    try {
      final report = await gateway.discoverMcpServer(server);
      catalog.mcpCachedTools = {
        ...catalog.mcpCachedTools,
        server.id: List.unmodifiable(report.toolNames.toSet().toList()..sort()),
      };
      if (prefs.settingsOpen) clearSettingsDiagnostic();
      notify(StoreMask.catalog);
      return (report: report, failure: null);
    } catch (e) {
      noteNonFatal('mcp_discover', e);
      final detail = FolioControllerBase.extractDiagDetail(e);
      return (
        report: null,
        failure: (
          diagnosticKey: FolioControllerBase.extractDiagKey(e),
          detail: detail,
          reason: FolioControllerBase.extractDiagReason(detail),
        ),
      );
    }
  }

  /// Permanently deletes all chats and opens a fresh empty chat with 1 clean tab.
  Future<void> clearAllThreads() async {
    final ids = <String>{
      for (final t in threadStore.threads) t.id,
      ...threadStore.pendingThreadDeletes.keys,
    };
    final activeIds = activeThreadIdsIn(ids);
    threadStore.pendingThreadDeletes.drain();
    threadStore.pendingNodeDeletes.drain();
    ids.forEach(cleanupThreadState);
    prefs
      ..splitViewOpen = false
      ..splitSecondaryThreadId = null
      ..splitDiffTarget = null;
    threadStore
      ..openTabIds.clear()
      ..threads = const <EngineThread>[]
      ..activeThread = null
      ..nodes = const <EngineNode>[]
      ..branchGeneration += 1;
    session.activeThreadId = null;
    liveTurn.clear();
    await cancelActiveRunsBounded(this, activeIds, 'clear_all_cancel');
    if (ids.isNotEmpty) {
      await nonFatalVoid(
        'clear_all_delete',
        () => gateway.deleteThreadsBatch(ids.toList()),
      );
    }
    if (session.disposed) return;
    await createNewFolio();
    if (session.disposed) return;
    await nonFatalVoid('clear_all_stats', () => refreshStorageHealth(this));
    if (session.disposed) return;
    showToast(L10nKey.toastChatsCleared);
    notify(StoreMask.threadSwitch | StoreMask.catalog | StoreMask.prefs);
  }

  void setReplyPrefill(String text) {
    if (threadStore.replyPrefill == text) return;
    threadStore.replyPrefill = text;
    final tid = threadStore.activeThread?.id;
    if (tid != null) {
      unawaited(
        gateway
            .setKvMeta('thread_reply_prefill:$tid', text)
            .catchError((Object e) => noteNonFatal('save_reply_prefill', e)),
      );
    }
    notify(StoreMask.thread);
  }

  Future<void> copyPictureOf(ComposerAttachment attachment) async {
    final ok = await runNonFatal(
      'copy_picture',
      () => BistreDesktopHost.copyPicture(attachment.path),
      false,
    );
    showToast(
      ok ? L10nKey.toastCopied : L10nKey.viewerCopyFailed,
      tone: ok ? ToastTone.ok : ToastTone.error,
    );
  }

  Future<void> stopPlayback() => BistreDesktopHost.stopAudioPlayback();

  Future<void> openDataFolder() async {
    final dir = catalog.storageStats?.dataDir ?? '';
    if (dir.isNotEmpty) await BistreDesktopHost.openFolder(dir);
  }

  Future<bool> backupDatabaseTo(String destPath, {bool notifySuccess = true}) =>
      guardControllerBoolToast(
        this,
        () => gateway.backupDatabase(destPath),
        notifySuccess ? L10nKey.toastBackupSaved : null,
      );
}
