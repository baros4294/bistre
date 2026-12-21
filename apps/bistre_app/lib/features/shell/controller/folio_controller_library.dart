import 'dart:async';
import 'dart:convert';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/async_panel_state.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';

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
    final raw = prefs.settings.promptPresetsJson;
    if (catalog.library.presetsSourceJson != raw) {
      catalog.library
        ..presetsSourceJson = raw
        ..presets = _parsePresets(raw);
    }
    return catalog.library.presets;
  }

  bool get dataWipePending => catalog.library.wipePending;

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

  @override
  Future<void> ensureLibraryLoaded() async {
    if (catalog.library.loaded) return;
    catalog.library.loaded = true;
    await refreshLibrary();
  }

  @override
  Future<void> refreshLibrary() =>
      runNonFatal<void>('library_refresh', () async {
        final raw = prefs.settings.promptPresetsJson;
        catalog.library
          ..loaded = true
          ..appSkills = await gateway.listAppSkills()
          ..wipePending = await gateway.dataWipePending()
          ..presetsSourceJson = raw
          ..presets = _parsePresets(raw);
        notify(StoreMask.catalog);
      }, null);

  List<PromptPreset> _parsePresets(String? raw) {
    if (raw == null || raw.isEmpty) return const <PromptPreset>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <PromptPreset>[];
      return <PromptPreset>[
        for (final item in decoded.take(kMaxPromptPresets))
          if (item case {'name': final String name, 'text': final String text})
            PromptPreset(name: name, text: text),
      ];
    } on FormatException catch (e) {
      noteNonFatal('prompt_presets_parse', e);
      return const <PromptPreset>[];
    }
  }

  /// Installs a skill from a GitHub link or a folder, `SKILL.md`, or zip path.
  Future<bool> installSkill(String source) async {
    final clean = source.trim();
    if (clean.isEmpty || catalog.library.installingSkill) return false;
    catalog.library.installingSkill = true;
    notify(StoreMask.catalog);
    var failed = false;
    try {
      await gateway.installSkill(clean);
      catalog.library.appSkills = await gateway.listAppSkills();
      showToast(L10nKey.toastSkillInstalled, tone: ToastTone.ok);
      return true;
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      failed = true;
      return false;
    } finally {
      catalog.library.installingSkill = false;
      notify(
        StoreMask.catalog |
            (failed ? StoreMask.session : 0) |
            (failed ? StoreMask.composerSession : 0),
      );
    }
  }

  Future<void> _mutateAppSkills(
    Future<void> Function() action,
    L10nKey toast, {
    ToastTone tone = ToastTone.info,
  }) => guardVoid(() async {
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
    try {
      final text = await gateway.draftNextMessage(
        threadId: threadId,
        note: note.trim(),
      );
      notify(StoreMask.thread);
      return text;
    } catch (e) {
      fail(e);
      return null;
    }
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
  Future<bool> hasMcpToken(String serverId) async {
    try {
      return await gateway.hasMcpToken(serverId);
    } catch (e) {
      noteNonFatal('mcp_token_load', e);
      return false;
    }
  }

  /// Saves [token] as the MCP server's token; blank removes it. Returns whether it was saved.
  Future<bool> setMcpToken(String serverId, String token) async {
    try {
      await gateway.setMcpToken(serverId: serverId, token: token.trim());
      showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  /// The opening message of [assistantId]'s new chats ('' for none).
  Future<String> assistantGreeting(String assistantId) async {
    try {
      return await gateway.getKvMeta('$kGreetingKvPrefix$assistantId') ?? '';
    } catch (e) {
      noteNonFatal('assistant_greeting_load', e);
      return '';
    }
  }

  /// Saves [text] as [assistantId]'s opening message; blank (which core skips) removes it.
  Future<void> setAssistantGreeting(String assistantId, String text) =>
      guardVoid(
        () => gateway.setKvMeta('$kGreetingKvPrefix$assistantId', text.trim()),
      );

  /// Saves [text] as a preset named by its first line; a preset of that name is replaced.
  Future<void> savePromptPreset(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final firstLine = clean.split('\n').first.trim();
    final name = firstLine.characters.take(kPromptPresetNameChars).toString();
    final next = <PromptPreset>[
      PromptPreset(name: name, text: clean),
      for (final p in catalog.library.presets)
        if (p.name != name) p,
    ].take(kMaxPromptPresets).toList();
    await _savePresets(next);
    showToast(L10nKey.toastPresetSaved);
  }

  Future<void> deletePromptPreset(PromptPreset preset) =>
      _savePresets(<PromptPreset>[
        for (final p in catalog.library.presets)
          if (p.name != preset.name) p,
      ]);

  Future<void> _savePresets(List<PromptPreset> next) async {
    catalog.library.presets = List<PromptPreset>.unmodifiable(next);
    notify(StoreMask.catalog);
    await updateSettings(
      prefs.settings.copyWith(
        promptPresetsJson: jsonEncode(<Object?>[
          for (final p in next) p.toJson(),
        ]),
      ),
    );
  }

  // --- MCP Server Catalog & Bulk Chat Clear ---

  @override
  Future<void> persistMcpServers({L10nKey? toast}) async {
    final payload = jsonEncode(
      catalog.mcpServers.map((s) => s.toJson()).toList(growable: false),
    );
    if (await persistControllerKv(
      this,
      'agent.mcp_servers',
      payload,
      savedToastKey: toast,
    )) {
      notify(StoreMask.catalog);
    }
  }

  Future<void> addMcpServer(EngineMcpServerConfig server) async {
    final wire = <EngineMcpServerConfig>[...catalog.mcpServers, server];
    final payload = jsonEncode(
      wire.map((s) => s.toJson()).toList(growable: false),
    );
    if (await persistControllerKv(
      this,
      'agent.mcp_servers',
      payload,
      savedToastKey: L10nKey.toastSettingsSaved,
    )) {
      catalog.mcpServers = <EngineMcpServerConfig>[
        ...catalog.mcpServers,
        server.withoutPlaintextEnv(),
      ];
      notify(StoreMask.catalog);
    }
  }

  Future<void> setMcpServerEnabled(String serverId, bool enabled) {
    catalog.mcpServers = catalog.mcpServers
        .map((s) => s.id == serverId ? s.copyWith(enabled: enabled) : s)
        .toList(growable: false);
    return persistMcpServers();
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

  Future<EngineMcpDiscoveryReport?> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async {
    try {
      final report = await gateway.discoverMcpServer(server);
      session.lastDiagnosticKey = null;
      notify(StoreMask.sessionComposer);
      return report;
    } catch (e) {
      fail(e);
      return null;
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
    for (final id in ids) {
      cleanupThreadState(id);
    }
    prefs.splitViewOpen = false;
    prefs.splitSecondaryThreadId = null;
    threadStore.openTabIds.clear();
    threadStore.threads = const <EngineThread>[];
    threadStore.activeThread = null;
    session.activeThreadId = null;
    threadStore.nodes = const <EngineNode>[];
    threadStore.branchGeneration++;
    liveTurn.clear();
    await cancelActiveRunsBounded(this, activeIds, 'clear_all_cancel');
    if (ids.isNotEmpty) {
      await runNonFatal<void>(
        'clear_all_delete',
        () => gateway.deleteThreadsBatch(ids.toList()),
        null,
      );
    }
    if (session.disposed) return;
    await createNewFolio();
    if (session.disposed) return;
    await runNonFatal<void>(
      'clear_all_stats',
      () => refreshHealthAndStorageStats(this),
      null,
    );
    if (session.disposed) return;
    showToast(L10nKey.toastChatsCleared);
    notify(StoreMask.threadSwitch | StoreMask.catalog | StoreMask.prefs);
  }
}
