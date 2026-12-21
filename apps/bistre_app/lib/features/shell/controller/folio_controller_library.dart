import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/prompt_library_ops.dart';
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
    return guardControllerOrNull(this, () async {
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
  Future<bool> hasMcpToken(String serverId) => runControllerNonFatal(
    this,
    'mcp_token_load',
    () => gateway.hasMcpToken(serverId),
    false,
  );

  /// Saves [token] as the MCP server's token; blank removes it. Returns whether it was saved.
  Future<bool> setMcpToken(String serverId, String token) async =>
      await guardControllerOrNull(this, () async {
        await gateway.setMcpToken(serverId: serverId, token: token.trim());
        showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
        return true;
      }) ??
      false;

  /// The opening message of [assistantId]'s new chats ('' for none).
  Future<String> assistantGreeting(String assistantId) => runControllerNonFatal(
    this,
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
  ) => guardControllerOrNull(this, () async {
    final report = await gateway.discoverMcpServer(server);
    session.lastDiagnosticKey = null;
    notify(StoreMask.sessionComposer);
    return report;
  });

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
