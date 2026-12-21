import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';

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

  Future<void> refreshChatFiles() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    await guardNonFatal('chat_files', () async {
      final files = await gateway.listChatFiles(threadId);
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      catalog.library
        ..filesThreadId = threadId
        ..chatFiles = files;
      notify();
    });
  }

  Future<void> refreshCheckpoints() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    await guardNonFatal('checkpoints_refresh', () async {
      final cps = await gateway.listCheckpoints(threadId);
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      threadStore.checkpoints = cps;
      notify();
    });
  }

  @override
  Future<void> ensureLibraryLoaded() async {
    if (catalog.library.loaded) return;
    catalog.library.loaded = true;
    await refreshLibrary();
  }

  @override
  Future<void> refreshLibrary() => guardNonFatal('library_refresh', () async {
    final raw = prefs.settings.promptPresetsJson;
    catalog.library
      ..loaded = true
      ..appSkills = await gateway.listAppSkills()
      ..wipePending = await gateway.dataWipePending()
      ..presetsSourceJson = raw
      ..presets = _parsePresets(raw);
    notify();
  });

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
    notify();
    try {
      await gateway.installSkill(clean);
      catalog.library.appSkills = await gateway.listAppSkills();
      showToast(L10nKey.toastSkillInstalled, tone: ToastTone.ok);
      return true;
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      return false;
    } finally {
      catalog.library.installingSkill = false;
      notify();
    }
  }

  /// Saves the reply [node] as a new skill named by its chat.
  Future<void> saveReplyAsSkill(EngineNode node) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    await guardVoid(() async {
      await gateway.saveReplyAsSkill(threadId: threadId, nodeId: node.id);
      catalog.library.appSkills = await gateway.listAppSkills();
      showToast(L10nKey.toastSkillSaved, tone: ToastTone.ok);
      notify();
    });
  }

  Future<void> removeAppSkill(EngineSkillIndex skill) => guardVoid(() async {
    await gateway.removeAppSkill(skill.path);
    catalog.library.appSkills = await gateway.listAppSkills();
    showToast(L10nKey.toastDeleted);
    notify();
  });

  /// `/draft`: the user's next message drafted by the chat's model, or null when it failed
  /// (the reason shows as the chat's notice).
  Future<String?> draftNextMessage(String note) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return null;
    return guardOrNull(() async {
      final text = await gateway.draftNextMessage(
        threadId: threadId,
        note: note.trim(),
      );
      notify();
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
  Future<bool> exportChatsZip(
    String destPath, {
    bool notifySuccess = true,
  }) async {
    try {
      await gateway.exportChatsZip(destPath);
      if (notifySuccess) showToast(L10nKey.toastExported);
      return true;
    } catch (e) {
      failStorageToast(e);
      return false;
    }
  }

  /// Imports the chats (and, from a zip, their files) at [srcPath].
  Future<void> importChatsZip(String srcPath) async {
    try {
      await gateway.importChatsZip(srcPath);
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      catalog.storageStats = await gateway.getStorageStats();
      showToast(L10nKey.toastImported);
      notify();
    } catch (e) {
      failStorageToast(e);
    }
  }

  /// Marks everything on this device for erasing at the next start.
  Future<void> requestDataWipe() => guardVoid(() async {
    await gateway.requestDataWipe();
    catalog.library.wipePending = await gateway.dataWipePending();
    notify();
  });

  Future<void> cancelDataWipe() => guardVoid(() async {
    await gateway.cancelDataWipe();
    catalog.library.wipePending = await gateway.dataWipePending();
    notify();
  });

  /// Whether the MCP server [serverId] has a token saved (false when the vault cannot say).
  Future<bool> hasMcpToken(String serverId) => guardNonFatalOr(
    'mcp_token_load',
    false,
    () => gateway.hasMcpToken(serverId),
  );

  /// Saves [token] as the MCP server's token; blank removes it. Returns whether it was saved.
  Future<bool> setMcpToken(String serverId, String token) =>
      guardBool(() async {
        await gateway.setMcpToken(serverId: serverId, token: token.trim());
        showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
      });

  /// The opening message of [assistantId]'s new chats ('' for none).
  Future<String> assistantGreeting(String assistantId) => guardNonFatalOr(
    'assistant_greeting_load',
    '',
    () async => await gateway.getKvMeta('$kGreetingKvPrefix$assistantId') ?? '',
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
    notify();
    await updateSettings(
      prefs.settings.copyWith(
        promptPresetsJson: jsonEncode(<Object?>[
          for (final p in next) p.toJson(),
        ]),
      ),
    );
  }

  // --- MCP Server Catalog & Bulk Chat Clear ---

  Future<void> _saveMcpServers(
    List<EngineMcpServerConfig> next, {
    L10nKey? toast,
  }) {
    catalog.mcpServers = next;
    return guardVoid(() async {
      await gateway.setKvMeta(
        'agent.mcp_servers',
        jsonEncode(next.map((s) => s.toJson()).toList(growable: false)),
      );
      if (toast != null) showToast(toast);
      notify();
    });
  }

  Future<void> addMcpServer(EngineMcpServerConfig server) => _saveMcpServers(
    <EngineMcpServerConfig>[...catalog.mcpServers, server],
    toast: L10nKey.toastSettingsSaved,
  );

  Future<void> setMcpServerEnabled(String serverId, bool enabled) =>
      _saveMcpServers(
        catalog.mcpServers
            .map((s) => s.id == serverId ? s.copyWith(enabled: enabled) : s)
            .toList(growable: false),
      );

  Future<void> removeMcpServer(String serverId) => _saveMcpServers(
    catalog.mcpServers.where((s) => s.id != serverId).toList(growable: false),
    toast: L10nKey.toastDeleted,
  );

  /// One page of MCP Registry results; `null` when the registry could not be reached.
  Future<EngineMcpRegistryPage?> searchMcpRegistry(
    String query, {
    String? cursor,
  }) => guardNonFatalOr(
    'mcp_registry',
    null,
    () => gateway.searchMcpRegistry(query, cursor: cursor),
  );

  Future<EngineMcpDiscoveryReport?> discoverMcpServer(
    EngineMcpServerConfig server,
  ) => guardOrNull(() async {
    final report = await gateway.discoverMcpServer(server);
    session.lastDiagnosticKey = null;
    notify();
    return report;
  });

  /// Permanently deletes all chats and opens a fresh empty chat with 1 clean tab.
  Future<void> clearAllThreads() async {
    final ids = <String>{
      for (final t in threadStore.threads) t.id,
      ...threadStore.pendingThreadDeletes.keys,
    };
    for (final id in threadStore.pendingThreadDeletes.keys.toList()) {
      threadStore.pendingThreadDeletes.remove(id)?.cancel();
      threadStore.pendingDeleteTokens.remove(id);
    }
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
    for (final id in ids) {
      await guardNonFatal(
        'clear_all_cancel',
        () => gateway.cancelActiveRun(id),
      );
      await guardNonFatal('clear_all_delete', () => gateway.deleteThread(id));
    }
    if (session.disposed) return;
    await createNewFolio();
    if (session.disposed) return;
    await guardNonFatal('clear_all_stats', () async {
      session.health = await gateway.getHealth();
      catalog.storageStats = await gateway.getStorageStats();
    });
    if (session.disposed) return;
    showToast(L10nKey.toastChatsCleared);
    notify();
  }
}

/// Shared async error-guard helpers for [FolioControllerBase] mixins.
extension FolioControllerGuardX on FolioControllerBase {
  Future<bool> guardBool(Future<void> Function() action) async {
    try {
      await action();
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  Future<T?> guardOrNull<T>(Future<T?> Function() action) async {
    try {
      return await action();
    } catch (e) {
      fail(e);
      return null;
    }
  }

  Future<void> guardNonFatal(String tag, Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      noteNonFatal(tag, e);
    }
  }

  Future<T> guardNonFatalOr<T>(
    String tag,
    T fallback,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } catch (e) {
      noteNonFatal(tag, e);
      return fallback;
    }
  }

  void failStorageToast(Object e) {
    fail(e);
    showToast(
      L10nKey.byKey[FolioControllerBase.extractDiagKey(e)] ??
          L10nKey.diagStorageIoError,
      tone: ToastTone.error,
    );
  }
}
