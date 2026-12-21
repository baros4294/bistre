import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';

mixin FolioLibraryMixin on FolioControllerBase {
  /// The open chat's files, newest first (loaded by [refreshChatFiles]).
  List<EngineChatFile> get chatFiles =>
      catalog.library.filesThreadId == threadStore.activeThread?.id
      ? catalog.library.chatFiles
      : const <EngineChatFile>[];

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
  }) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return 0;
    return runNonFatal('chat_files', () async {
      final files = await gateway.listChatFiles(threadId);
      if (!isCurrentThread(threadId, generation)) return 0;
      catalog.library
        ..filesThreadId = threadId
        ..chatFiles = files;
      if (notifyOnComplete) notify(StoreMask.catalog);
      return StoreMask.catalog;
    }, 0);
  }

  Future<void> refreshCheckpoints() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    await runNonFatal<void>('checkpoints_refresh', () async {
      final cps = await gateway.listCheckpoints(threadId);
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      threadStore.checkpoints = cps;
      notify(StoreMask.thread);
    }, null);
  }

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
      notify(StoreMask.catalog | (failed ? StoreMask.sessionComposer : 0));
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
    return guardOr<String?>(null, () async {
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
      guardBool(() async {
        await gateway.setMcpToken(serverId: serverId, token: token.trim());
        showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
      });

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

  Future<bool> _persistMcpList(
    List<EngineMcpServerConfig> list, {
    L10nKey? toast,
  }) => persistControllerKv(
    this,
    'agent.mcp_servers',
    jsonEncode(list.map((s) => s.toJson()).toList(growable: false)),
    savedToastKey: toast,
  );

  @override
  Future<void> persistMcpServers({L10nKey? toast}) async {
    if (await _persistMcpList(catalog.mcpServers, toast: toast)) {
      notify(StoreMask.catalog);
    }
  }

  Future<void> addMcpServer(EngineMcpServerConfig server) async {
    final wire = <EngineMcpServerConfig>[...catalog.mcpServers, server];
    if (await _persistMcpList(wire, toast: L10nKey.toastSettingsSaved)) {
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

  /// Discovers tools on [server], returning a structured outcome to Settings > Agent
  /// without mutating chat-scoped `session.lastDiagnosticKey`.
  Future<McpDiscoveryOutcome> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async {
    try {
      return (report: await gateway.discoverMcpServer(server), failure: null);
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
