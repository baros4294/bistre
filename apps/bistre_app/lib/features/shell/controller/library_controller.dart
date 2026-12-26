import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/async_panel_state.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/prompt_library_ops.dart';
import 'folio_controller.dart';

/// Manages chat files, checkpoints loading, app skill installation, prompt
/// presets, and scheduled data wipe state.
class LibraryController {
  LibraryController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  List<EngineChatFile> get chatFiles =>
      _cat.library.chatFilesSlot.threadId == _ts.activeThread?.id
      ? _cat.library.chatFiles
      : const <EngineChatFile>[];

  bool get chatFilesLoading => _cat.library.chatFilesSlot.loading;
  Object? get chatFilesError => _cat.library.chatFilesSlot.error;
  bool get checkpointsLoading => _cat.library.checkpointsSlot.loading;
  Object? get checkpointsError => _cat.library.checkpointsSlot.error;

  Future<int> _loadSlot<T>(
    AsyncLoadSlot slot,
    String op,
    int mask,
    Future<T> Function(String threadId) fetch,
    void Function(T data) apply, {
    bool notifyChanges = true,
    int? generation,
  }) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return 0;
    final seq = slot.begin();
    bool stale() =>
        !_folio.isCurrentThread(threadId, generation) || seq != slot.seq;
    if (notifyChanges &&
        SchedulerBinding.instance.schedulerPhase !=
            SchedulerPhase.persistentCallbacks) {
      _folio.notify(mask);
    }
    try {
      final data = await fetch(threadId);
      if (stale()) return 0;
      apply(data);
      slot.succeed(threadId);
    } catch (e) {
      _folio.noteNonFatal(op, e);
      if (stale()) return 0;
      slot.fail(e);
    }
    if (notifyChanges) _folio.notify(mask);
    return mask;
  }

  List<EngineSkillIndex> get appSkills => _cat.library.appSkills;
  bool get installingSkill => _cat.library.installingSkill;
  bool get dataWipePending => _cat.library.wipePending;

  List<PromptPreset> get promptPresets {
    final systemPrompts = _cat.library.promptTemplates
        .where((p) => p.isSystemScope && !p.isHidden)
        .toList(growable: false);
    if (_cat.library.promptsLoaded || systemPrompts.isNotEmpty) {
      return <PromptPreset>[
        for (final p in systemPrompts)
          PromptPreset(id: p.id, name: p.title, text: p.body),
      ];
    }
    final raw = _prefs.settings.promptPresetsJson;
    if (_cat.library.presetsSourceJson != raw) {
      _cat.library
        ..presetsSourceJson = raw
        ..presets = _parsePresets(raw);
    }
    return _cat.library.presets;
  }

  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => _loadSlot<List<EngineChatFile>>(
    _cat.library.chatFilesSlot,
    'chat_files',
    StoreMask.catalog,
    _gw.listChatFiles,
    (files) => _cat.library.chatFiles = files,
    notifyChanges: notifyOnComplete,
    generation: generation,
  );

  Future<void> refreshCheckpoints() => _loadSlot<List<EngineCheckpoint>>(
    _cat.library.checkpointsSlot,
    'checkpoints_refresh',
    StoreMask.thread,
    _gw.listCheckpoints,
    (cps) => _ts.checkpoints = cps,
  );

  Future<void> ensureLibraryLoaded() async {
    if (_cat.library.loaded) return;
    _cat.library.loaded = true;
    await refreshLibrary();
  }

  Future<void> refreshLibrary() =>
      _folio.nonFatalVoid('library_refresh', () async {
        final raw = _prefs.settings.promptPresetsJson;
        final prompts = await _gw.listPromptTemplates(includeHidden: true);
        _cat.library
          ..loaded = true
          ..promptsLoaded = true
          ..appSkills = await _gw.listAppSkills()
          ..wipePending = await _gw.dataWipePending()
          ..promptTemplates = List<EnginePromptTemplate>.unmodifiable(prompts)
          ..presetsSourceJson = raw
          ..presets = _parsePresets(raw);
        _folio.notify(StoreMask.catalogComposer);
      });

  List<PromptPreset> _parsePresets(String? raw) {
    final decoded = tryDecodeJson(
      raw,
      (e) => _folio.noteNonFatal('prompt_presets_parse', e),
    );
    if (decoded is! List) return const <PromptPreset>[];
    return <PromptPreset>[
      for (final item in decoded.take(kMaxPromptPresets))
        if (item case {'name': final String name, 'text': final String text})
          PromptPreset(name: name, text: text),
    ];
  }

  Future<bool> installSkill(String source) async {
    final clean = source.trim();
    if (clean.isEmpty || _cat.library.installingSkill) return false;
    _cat.library.installingSkill = true;
    _folio.notify(StoreMask.catalog);
    try {
      return await _mutateAppSkills(
        () => _gw.installSkill(clean),
        L10nKey.toastSkillInstalled,
        tone: ToastTone.ok,
      );
    } finally {
      _cat.library.installingSkill = false;
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<bool> _mutateAppSkills(
    Future<void> Function() action,
    L10nKey toast, {
    ToastTone tone = ToastTone.info,
  }) => _folio.guardBool(() async {
    await action();
    _cat.library.appSkills = await _gw.listAppSkills();
    _cat.discoveredSkills = await _gw.discoverSkills(
      threadId: _ts.activeThread?.id,
    );
    _folio.showToast(toast, tone: tone);
    _folio.notify(StoreMask.catalogComposer);
  });

  Future<void> saveReplyAsSkill(EngineNode node) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return;
    await _mutateAppSkills(
      () => _gw.saveReplyAsSkill(threadId: threadId, nodeId: node.id),
      L10nKey.toastSkillSaved,
      tone: ToastTone.ok,
    );
  }

  Future<void> removeAppSkill(EngineSkillIndex skill) => _mutateAppSkills(
    () => _gw.removeAppSkill(skill.path),
    L10nKey.toastDeleted,
  );

  Future<void> _setDataWipe(Future<void> Function() action) =>
      _folio.guardVoid(() async {
        await action();
        _cat.library.wipePending = await _gw.dataWipePending();
        _folio.notify(StoreMask.catalog);
      });

  Future<void> requestDataWipe() => _setDataWipe(_gw.requestDataWipe);
  Future<void> cancelDataWipe() => _setDataWipe(_gw.cancelDataWipe);

  Future<void> savePromptPreset(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final firstLine = clean.split('\n').first.trim();
    final name = firstLine.characters.take(kPromptPresetNameChars).toString();
    final existing = _cat.library.promptTemplates
        .where((p) => p.isSystemScope && p.title == name && !p.isBuiltin)
        .firstOrNull;
    await _folio.savePromptTemplate(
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
        : _cat.library.promptTemplates
              .where((p) => p.isSystemScope && p.title == preset.name)
              .firstOrNull
              ?.id;
    if (targetId != null) {
      await _folio.deletePromptTemplate(targetId, showDeletedToast: false);
    }
  }
}
