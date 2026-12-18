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
  List<PromptPreset> get promptPresets => catalog.library.presets;
  bool get dataWipePending => catalog.library.wipePending;

  Future<void> refreshChatFiles() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    try {
      final files = await gateway.listChatFiles(threadId);
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      catalog.library
        ..filesThreadId = threadId
        ..chatFiles = files;
      notify();
    } catch (e) {
      noteNonFatal('chat_files', e);
    }
  }

  Future<void> refreshCheckpoints() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    try {
      final cps = await gateway.listCheckpoints(threadId);
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      threadStore.checkpoints = cps;
      notify();
    } catch (e) {
      noteNonFatal('checkpoints_refresh', e);
    }
  }

  Future<void> refreshLibrary() async {
    try {
      catalog.library
        ..appSkills = await gateway.listAppSkills()
        ..wipePending = await gateway.dataWipePending()
        ..presets = _parsePresets(prefs.settings.promptPresetsJson);
      notify();
    } catch (e) {
      noteNonFatal('library_refresh', e);
    }
  }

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
    try {
      await gateway.saveReplyAsSkill(threadId: threadId, nodeId: node.id);
      catalog.library.appSkills = await gateway.listAppSkills();
      showToast(L10nKey.toastSkillSaved, tone: ToastTone.ok);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> removeAppSkill(EngineSkillIndex skill) async {
    try {
      await gateway.removeAppSkill(skill.path);
      catalog.library.appSkills = await gateway.listAppSkills();
      showToast(L10nKey.toastDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }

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
      notify();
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
  Future<bool> exportChatsZip(
    String destPath, {
    bool notifySuccess = true,
  }) async {
    try {
      await gateway.exportChatsZip(destPath);
      if (notifySuccess) showToast(L10nKey.toastExported);
      return true;
    } catch (e) {
      fail(e);
      showToast(
        L10nKey.byKey[FolioControllerBase.extractDiagKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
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
      fail(e);
      showToast(
        L10nKey.byKey[FolioControllerBase.extractDiagKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
    }
  }

  /// Marks everything on this device for erasing at the next start.
  Future<void> requestDataWipe() async {
    try {
      await gateway.requestDataWipe();
      catalog.library.wipePending = await gateway.dataWipePending();
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> cancelDataWipe() async {
    try {
      await gateway.cancelDataWipe();
      catalog.library.wipePending = await gateway.dataWipePending();
      notify();
    } catch (e) {
      fail(e);
    }
  }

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
  Future<void> setAssistantGreeting(String assistantId, String text) async {
    try {
      await gateway.setKvMeta('$kGreetingKvPrefix$assistantId', text.trim());
    } catch (e) {
      fail(e);
    }
  }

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
}
