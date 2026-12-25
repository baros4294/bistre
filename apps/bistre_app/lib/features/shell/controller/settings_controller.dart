import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show Listenable;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

/// Direct settings, appearance, fonts, shortcuts, tabs, navigation, workbench,
/// split-view, and modal controller.
class SettingsController {
  SettingsController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  UiPrefsStore get _prefs => _folio.prefs;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  MediaVoiceStore get _med => _folio.media;

  // --- Rust Settings Projection & Typed Mutations ---

  EngineSettingsProjection get settingsProjection => _prefs.settingsProjection;

  Future<void> refreshSettingsProjection() =>
      _folio.nonFatalVoid('settings_projection', () async {
        final proj = await _gw.getSettingsProjection();
        if (_ses.disposed) return;
        _prefs.settingsProjection = proj;
        _folio.notify(StoreMask.prefs);
      });

  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
  }) => _runSettingsMutation(
    () => _gw.applySettingMutation(mutation),
    quiet: quiet,
  );

  Future<bool> applySlashSetting(String input) =>
      _runSettingsMutation(() => _gw.applySlashSetting(input));

  Future<bool> _runSettingsMutation(
    Future<EngineSettingMutationResult> Function() call, {
    bool quiet = false,
  }) async {
    try {
      final prevSettings = _prefs.settings, prevUi = _prefs.uiPrefs;
      final result = await call();
      if (_ses.disposed) return false;
      _prefs.settings = result.settings;
      _prefs.sidebarOpen = _folio.sidebarOpenNotifier.value =
          result.settings.sidebarOpen;
      _prefs.settingsProjection = result.projection;
      final decoded = jsonDecode(result.uiPrefsJson);
      if (decoded is Map<Object?, Object?>) {
        _prefs.uiPrefs = UiDisplayPrefs.fromJson(
          decoded.cast<String, Object?>(),
        );
      }
      if (result.settings.locale != prevSettings.locale) {
        await _folio.onLocaleSynced?.call(result.settings.locale);
      }
      if (_prefs.uiPrefs.runOnStartup != prevUi.runOnStartup) {
        unawaited(BistreDesktopHost.setAutoStart(_prefs.uiPrefs.runOnStartup));
      }
      if (_prefs.uiPrefs.systemTrayEnabled != prevUi.systemTrayEnabled) {
        unawaited(
          BistreDesktopHost.setTrayEnabled(_prefs.uiPrefs.systemTrayEnabled),
        );
      }
      if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
      if (!quiet) _folio.showToast(L10nKey.toastSettingsSaved);
      _folio.notify(StoreMask.prefsAppearance);
      return true;
    } catch (e) {
      failControllerWithToast(_folio, e);
      return false;
    }
  }

  // --- Settings Persistence ---

  Future<bool> applySettingsPatch(
    EngineSettings Function(EngineSettings current) patch, {
    bool quiet = false,
    bool notifyUi = true,
    bool? showSavedToast,
    Duration? debounce,
  }) async {
    if (_ses.bootState != BootState.ready) return false;
    final prevSettings = _prefs.settings;
    final prevLocale = prevSettings.locale;
    final base = _prefs.pendingQuietSettings ?? prevSettings;
    final next = patch(base);
    final seq = ++_prefs.settingsSeq;
    _applyLocalSettings(next);
    if (next.locale != prevLocale) {
      await _folio.onLocaleSynced?.call(next.locale);
    }
    if (notifyUi) _folio.notify(StoreMask.prefsAppearance);
    _prefs.settingsSaveTimer?.cancel();
    final toast = showSavedToast ?? !quiet;
    if (quiet) {
      _prefs.pendingQuietSettings = next;
      _prefs.settingsSaveTimer = Timer(
        debounce ?? UiPrefsStore.settingsSaveDebounce,
        () {
          final latest = _prefs.pendingQuietSettings;
          _prefs.pendingQuietSettings = null;
          if (latest != null) {
            unawaited(
              _enqueueSettingsPersist(
                _prefs.settingsSeq,
                latest,
                showSavedToast: toast,
                notifyUi: notifyUi,
              ),
            );
          }
        },
      );
      return true;
    }
    _prefs.pendingQuietSettings = null;
    return _enqueueSettingsPersist(
      seq,
      next,
      showSavedToast: toast,
      notifyUi: notifyUi,
      prevSettings: prevSettings,
    );
  }

  Future<bool> updateSettings(EngineSettings next, {bool quiet = false}) =>
      applySettingsPatch((_) => next, quiet: quiet);

  void _applyLocalSettings(EngineSettings s) {
    _prefs.settings = s;
    _prefs.sidebarOpen = _folio.sidebarOpenNotifier.value = s.sidebarOpen;
  }

  Future<bool> _enqueueSettingsPersist(
    int seq,
    EngineSettings next, {
    required bool showSavedToast,
    required bool notifyUi,
    EngineSettings? prevSettings,
  }) {
    final prev = _prefs.settingsSaveChain;
    Future<bool> run() async {
      if (_ses.disposed || seq != _prefs.settingsSeq) return false;
      try {
        final saved = await _gw.saveSettings(next);
        if (seq != _prefs.settingsSeq) return false;
        _prefs.settings = saved;
        if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
        if (showSavedToast) _folio.showToast(L10nKey.toastSettingsSaved);
        if (notifyUi) _folio.notify(StoreMask.prefsAppearance);
        return true;
      } catch (e) {
        if (prevSettings != null &&
            !_ses.disposed &&
            seq == _prefs.settingsSeq) {
          _applyLocalSettings(prevSettings);
        }
        failControllerWithToast(_folio, e);
        return false;
      }
    }

    late final Future<bool> op;
    op = (prev == null ? run() : prev.then((_) => run())).whenComplete(() {
      if (identical(_prefs.settingsSaveChain, op)) {
        _prefs.settingsSaveChain = null;
      }
    });
    _prefs.settingsSaveChain = op;
    return op;
  }

  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) => guardControllerBoolToast(_folio, () async {
    await File(filePath).writeAsString(await _gw.exportSettingsJson());
  }, notifySuccess ? L10nKey.toastExported : null);

  Future<bool> importSettingsFromFile(String filePath) =>
      guardControllerToastOr<bool>(
        _folio,
        false,
        () async => importSettingsJson(
          await readFileStringCapped(File(filePath), kMaxImportJsonBytes),
        ),
      );

  Future<void> _reloadAfterSettingsMutation() async {
    _cat.assistantTools.clear();
    final (assts, rawUi) = await (
      _gw.listAssistants(),
      _gw.getKvMeta(kUiPrefsKvKey),
    ).wait;
    _cat.assistants = assts;
    _cat.projects = const [];
    _prefs.uiPrefs = const UiDisplayPrefs();
    if (rawUi != null && rawUi.trim().isNotEmpty) {
      _prefs.applyUiPrefsJson(
        rawUi,
        (e) => _folio.noteNonFatal('ui_prefs_reload', e),
      );
    }
    await loadExtendedKvPrefs();
    await _folio.catalogController.loadModelPickerPrefs(force: true);
    await _folio.threadController.loadAgentWorkspaceConfig();
    await _folio.catalogController.loadAllAssistantTools();
    await _folio.catalogController.refreshLibrary();
    if (_ses.disposed) return;
    _folio.appearance.value = _folio.currentAppearance();
    await _folio.onLocaleSynced?.call(_prefs.settings.locale);
    _folio.invalidateContextUsage();
  }

  Future<bool> importSettingsJson(
    String raw, {
    bool allowLoosening = false,
  }) async {
    try {
      _folio.replaceSettings(
        await _gw.importSettingsJson(raw, allowLoosening: allowLoosening),
      );
      await _reloadAfterSettingsMutation();
      _folio.showToast(L10nKey.toastImported);
      _folio.notify(StoreMask.provider | StoreMask.prefsAppearance);
      return true;
    } catch (e) {
      final key = FolioControllerBase.extractDiagKey(e);
      if (key == 'diag.import.loosens_safety' && !allowLoosening) {
        _folio.showToast(
          L10nKey.diagImportLoosensSafety,
          actionKey: L10nKey.settingsImportAnyway,
          duration: const Duration(seconds: 12),
          onAction: () {
            _folio.dismissToast();
            unawaited(importSettingsJson(raw, allowLoosening: true));
          },
        );
        return false;
      }
      failControllerWithToast(_folio, e);
      return false;
    }
  }

  Future<bool> resetUserSettings() =>
      guardControllerBoolToast(_folio, () async {
        _folio.replaceSettings(await _gw.resetUserSettings());
        await _reloadAfterSettingsMutation();
        _folio.notify(StoreMask.provider | StoreMask.prefsAppearance);
      }, L10nKey.toastSettingsReset);

  // --- Extended KV Prefs, Display & Appearance ---

  int get historyMessageLimit => _prefs.historyMessageLimit;
  String get messageNavVisibility => _prefs.uiPrefs.messageNavVisibility;

  Future<void> setHistoryMessageLimit(int limit) async {
    if (!kHistoryLimits.contains(limit)) return;
    await persistOptimistic<int>(
      _folio,
      limit,
      () => _prefs.historyMessageLimit,
      (v) => _prefs.historyMessageLimit = v,
      () => persistControllerKv(_folio, kHistoryLimitKvKey, '$limit'),
      notifyMask: StoreMask.prefs,
    );
  }

  Future<void> loadExtendedKvPrefs() =>
      _folio.nonFatalVoid('load_extended_prefs', () async {
        final (rawDm, rawLimit, rawMedia, rawFolders, _) = await (
          _gw.getKvMeta('settings.default_models'),
          _gw.getKvMeta(kHistoryLimitKvKey),
          _gw.getKvMeta(MediaOptions.kvKey),
          _gw.getKvMeta('agent.workspace_folders'),
          _folio.loadProjects(),
        ).wait;
        if (decodeKvJsonMap(rawDm) case final m?) {
          _cat.defaultModels = DefaultModelsConfig.fromJson(m);
        }
        final limit = int.tryParse(rawLimit ?? '') ?? 0;
        _prefs.historyMessageLimit = kHistoryLimits.contains(limit) ? limit : 0;
        if (_prefs.uiPrefs.systemTrayEnabled) {
          unawaited(BistreDesktopHost.setTrayEnabled(true));
        }
        if (_prefs.uiPrefs.runOnStartup) {
          unawaited(BistreDesktopHost.setAutoStart(true));
        }
        unawaited(
          BistreDesktopHost.setQuickEntryHotkey(
            _prefs.uiPrefs.quickEntryShortcut,
          ),
        );
        if (decodeKvJsonMap(rawMedia) case final m?) {
          _prefs.mediaOptions = MediaOptions.fromJson(m);
        }
        _prefs.disabledThinkingLevels = _prefs.settings.disabledThinkingLevels
            .toSet();
        if (decodeKvStringList(rawFolders) case final fs?) {
          _ts.workspaceFolders = fs;
        } else if (_ts.workspaceRootPath.isNotEmpty) {
          _ts.workspaceFolders = <String>[_ts.workspaceRootPath];
        }
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (!_ses.disposed)
            unawaited(_folio.threadController.refreshGitBranch());
        });
      });

  Future<void> setMediaOptions(MediaOptions next) => persistOptimistic(
    _folio,
    next,
    () => _prefs.mediaOptions,
    (v) => _prefs.mediaOptions = v,
    () => persistControllerKv(
      _folio,
      MediaOptions.kvKey,
      jsonEncode(next.toJson()),
    ),
    notifyMask: StoreMask.prefs,
  );

  Future<void> toggleDisabledThinkingLevel(String levelKey) async {
    final next = Set<String>.of(_prefs.disabledThinkingLevels);
    if (!next.add(levelKey)) next.remove(levelKey);
    _prefs.disabledThinkingLevels = next;
    _folio.notify(StoreMask.prefs);
    await updateSettings(
      _prefs.settings.copyWith(disabledThinkingLevels: next.toList()..sort()),
    );
  }

  Future<void> saveUiPrefs(UiDisplayPrefs next, {bool quiet = false}) =>
      persistOptimistic(
        _folio,
        next,
        () => _prefs.uiPrefs,
        (v) => _prefs.uiPrefs = v,
        () => persistControllerKv(
          _folio,
          kUiPrefsKvKey,
          jsonEncode(next.toJson()),
        ),
        savedToastKey: quiet ? null : L10nKey.toastSettingsSaved,
        notifyMask: StoreMask.prefsAppearance,
      );

  Future<void> setReasoningEffort(String effort) => updateSettings(
    _prefs.settings.copyWith(reasoningEffort: effort),
    quiet: true,
  );

  Future<void> setTermuxBridgeEnabled(bool enabled) =>
      updateSettings(_prefs.settings.copyWith(termuxBridgeEnabled: enabled));

  Future<void> setProfileAvatarPath(String path) {
    final clean = path.trim();
    return persistOptimistic<String>(
      _folio,
      clean,
      () => _prefs.profileAvatarPath,
      (v) => _prefs.profileAvatarPath = v,
      () => updateSettings(_prefs.settings.copyWith(userAvatarPath: clean)),
      notifyMask: StoreMask.prefs,
    );
  }

  bool get isPersistentMode =>
      _ses.chatState.threadPersistentOverride ?? _prefs.settings.persistentMode;

  Future<void> setThreadPersistentMode(bool enabled) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return;
    _ses.chatState.threadPersistentOverride = enabled;
    _folio.notify(StoreMask.sessionComposer);
    await _folio.guardVoid(
      () => _gw.setKvMeta('thread_persistent:$threadId', enabled ? '1' : '0'),
    );
  }

  Future<void> setDefaultPersistentMode(bool enabled) =>
      updateSettings(_prefs.settings.copyWith(persistentMode: enabled));

  void setSystemBrightness(bool isDark) {
    if (_prefs.systemIsDark == isDark) return;
    _prefs.systemIsDark = isDark;
    if (_prefs.settings.theme == 'system') {
      _folio.notify(StoreMask.prefsAppearance);
    }
  }

  // --- Fonts, Window Bounds & Shortcuts ---

  Future<void> ensureSystemFontsLoaded() async {
    if (_prefs.systemFontsLoaded || _prefs.loadingSystemFonts) return;
    _prefs.loadingSystemFonts = true;
    _prefs
      ..systemFonts = await BistreFontManager.discoverSystemFonts()
      ..systemFontsLoaded = true
      ..loadingSystemFonts = false;
    if (!_ses.disposed) _folio.notify(StoreMask.panel);
  }

  Future<void> _commitFont(
    bool mono,
    String loaded,
    String family,
    String path,
    L10nKey toast,
  ) async {
    if (mono) {
      _prefs.loadedMonoFontFamily = loaded;
    } else {
      _prefs.loadedProseFontFamily = loaded;
    }
    await applySettingsPatch(
      (s) => mono
          ? s.copyWith(monoFontFamily: family, monoFontPath: path)
          : s.copyWith(proseFontFamily: family, proseFontPath: path),
      quiet: true,
    );
    _folio.showToast(toast);
  }

  Future<bool> _applyFont(bool mono, String family, String path) async {
    final loaded = await BistreFontManager.loadFontFromFile(
      path,
      preferredFamily: family,
    );
    if (loaded == null) return false;
    await _commitFont(mono, loaded, family, path, L10nKey.toastFontLoaded);
    return true;
  }

  Future<bool> applyLocalProseFont({
    required String familyLabel,
    required String filePath,
  }) => _applyFont(false, familyLabel, filePath);

  Future<bool> applyLocalMonoFont({
    required String familyLabel,
    required String filePath,
  }) => _applyFont(true, familyLabel, filePath);

  Future<void> _resetFont(bool mono) => _commitFont(
    mono,
    mono ? BistreTypography.fontMono : BistreTypography.fontProse,
    '',
    '',
    L10nKey.toastSettingsSaved,
  );

  Future<void> resetProseFont() => _resetFont(false);
  Future<void> resetMonoFont() => _resetFont(true);

  Future<void> persistCurrentWindowBounds() async {
    if (_ses.bootState != BootState.ready) return;
    final bounds = await BistreDesktopHost.readWindowBounds();
    if (bounds != null) await persistWindowBounds(bounds, immediate: true);
  }

  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) async {
    if (_ses.bootState != BootState.ready) return;
    final encoded = bounds.toJsonString();
    if (encoded == _prefs.settings.windowBoundsJson &&
        _prefs.pendingQuietSettings == null) {
      return;
    }
    await applySettingsPatch(
      (s) => s.copyWith(windowBoundsJson: encoded),
      quiet: !immediate,
      notifyUi: false,
      showSavedToast: false,
    );
  }

  Map<String, String> get shortcutBindings {
    final result = <String, String>{
      for (final spec in ShortcutActionSpec.defaults)
        spec.id: spec.defaultCombo,
    };
    if (tryDecodeJsonMap(_prefs.settings.customShortcutsJson) case final m?) {
      for (final kv in m.entries) {
        if (kv.value is String && (kv.value! as String).trim().isNotEmpty) {
          result[kv.key] = (kv.value! as String).trim();
        }
      }
    }
    return result;
  }

  String shortcutFor(String actionId) => shortcutBindings[actionId] ?? '';

  Future<void> setShortcutBinding(String actionId, String combo) =>
      updateSettings(
        _prefs.settings.copyWith(
          customShortcutsJson: jsonEncode(<String, String>{
            ...shortcutBindings,
            actionId: combo,
          }),
        ),
      );

  Future<void> resetShortcuts() =>
      updateSettings(_prefs.settings.copyWith(customShortcutsJson: ''));

  String effectiveWindowTitle({
    required String appTitle,
    String? defaultThreadTitle,
  }) {
    if (_prefs.settings.maskWindowTitleAndNotifications ||
        _prefs.settingsOpen) {
      return appTitle;
    }
    final raw = _ts.activeThread?.title.trim() ?? '';
    final def = defaultThreadTitle ?? _ts.defaultThreadTitle;
    return raw.isEmpty || raw == def ? appTitle : '$raw - $appTitle';
  }

  void syncPrivacyWindowTitle({required String appTitle}) {
    final masked = _prefs.settings.maskWindowTitleAndNotifications;
    final key =
        '$masked|${_prefs.settingsOpen}|${_ts.activeThread?.title ?? ''}';
    if (_prefs.lastWindowTitleKey == key) return;
    final wasMasked = _prefs.lastWindowTitleKey?.startsWith('true|') ?? false;
    _prefs.lastWindowTitleKey = key;
    if (!masked && !wasMasked) return;
    unawaited(
      BistreDesktopHost.setWindowTitle(
        effectiveWindowTitle(appTitle: appTitle),
      ),
    );
  }

  // --- Tabs, Sidebar, Modals, Workbench, Split View & Navigation ---

  Listenable get sidebarList =>
      _folio.stores.sidebarList(_prefs.sidebarTab == SidebarTab.assistant);

  List<EngineThread> get openTabs => <EngineThread>[
    for (final id in _ts.openTabIds)
      if (_ts.findThread(id) case final t?) t,
  ];

  Future<void> closeTab(String threadId) async {
    final index = _ts.openTabIds.indexOf(threadId);
    if (index < 0) return;
    _ts.openTabIds.removeAt(index);
    if (_ts.activeThread?.id == threadId && _ts.openTabIds.isNotEmpty) {
      return _folio.selectThread(
        _ts.openTabIds[index.clamp(0, _ts.openTabIds.length - 1)],
      );
    }
    _folio.notify(StoreMask.thread);
  }

  List<EngineThread> get emptyOpenTabs => <EngineThread>[
    for (final tab in openTabs)
      if (tab.id != _ts.activeThread?.id &&
          tab.activeHeadNodeId == null &&
          !_folio.isThreadStreaming(tab.id))
        tab,
  ];

  void closeEmptyTabs() {
    final emptyIds = <String>{for (final t in emptyOpenTabs) t.id};
    if (emptyIds.isEmpty) return;
    _ts.openTabIds.removeWhere(emptyIds.contains);
    _folio.notify(StoreMask.thread);
  }

  Future<void> cycleTab(int delta) async {
    final tabs = openTabs;
    if (tabs.length < 2) return;
    final here = tabs.indexWhere((t) => t.id == _ts.activeThread?.id);
    final next = ((here < 0 ? 0 : here) + delta) % tabs.length;
    await _folio.selectThread(tabs[next < 0 ? next + tabs.length : next].id);
  }

  void _setBoolFlag(bool current, void Function() update) {
    if (!current) return;
    update();
    _folio.notify(StoreMask.prefs);
  }

  void openTabSwitcher() => _setBoolFlag(!_prefs.tabSwitcherOpen, () {
    _prefs.tabSwitcherOpen = true;
    _prefs.commandPaletteOpen = false;
  });

  void closeTabSwitcher() => _setBoolFlag(
    _prefs.tabSwitcherOpen,
    () => _prefs.tabSwitcherOpen = false,
  );

  void toggleSidebar() {
    final nextOpen = !_prefs.sidebarOpen;
    _prefs.sidebarOpen = _folio.sidebarOpenNotifier.value = nextOpen;
    if (_ses.bootState != BootState.ready) return;
    unawaited(
      applySettingsPatch(
        (s) => s.copyWith(sidebarOpen: nextOpen),
        quiet: true,
        notifyUi: false,
        showSavedToast: false,
        debounce: UiPrefsStore.sidebarSaveDebounce,
      ),
    );
  }

  void setSidebarTab(SidebarTab tab) =>
      _setBoolFlag(_prefs.sidebarTab != tab, () => _prefs.sidebarTab = tab);

  void setSidebarFilter(String query) =>
      _folio.sidebarFilterQuery.value = query;

  void toggleSearchPanel() {
    _prefs.searchPanelOpen = !_prefs.searchPanelOpen;
    if (!_prefs.searchPanelOpen) _folio.search.clear();
    _folio.notify(StoreMask.prefs);
  }

  void _setGlobalSearch(bool open) => _setBoolFlag(
    _prefs.globalSearchOpen != open,
    () => _prefs.globalSearchOpen = open,
  );
  void openGlobalSearch() => _setGlobalSearch(true);
  void closeGlobalSearch() => _setGlobalSearch(false);
  void toggleGlobalSearch() => _setGlobalSearch(!_prefs.globalSearchOpen);

  String? get pendingSettingsSectionKey => _prefs.pendingSettingsSectionKey;

  void clearPendingSettingsSectionKey() =>
      _prefs.pendingSettingsSectionKey = null;

  void openSettings([SettingsTab? tab]) {
    _prefs.openSettingsState(tab: tab, clearTarget: true);
    setSettingsTab(_prefs.settingsTab);
  }

  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
  }) {
    _prefs.openSettingsState(
      tab: tab,
      sectionKey: sectionKey,
      anchorKey: anchorKey,
      disclosureId: disclosureId,
      settingKey: settingKey,
      providerId: providerId,
    );
    setSettingsTab(tab);
  }

  void openAssistantEditor([String? assistantId]) {
    _cat.editingAssistantId = assistantId;
    _prefs.openInlineEditor(project: false);
    _folio.notify(StoreMask.catalog | StoreMask.prefs);
  }

  void closeSettings() {
    if (!_prefs.settingsOpen) return;
    _prefs.settingsOpen = false;
    final hadDiag = _ses.settingsDiagnostic != null;
    _ses.clearSettingsDiagnostic();
    _folio.notify(StoreMask.panel | (hadDiag ? StoreMask.session : 0));
  }

  void setSettingsTab(SettingsTab tab) {
    _prefs.settingsTab = tab;
    if (tab == SettingsTab.appearance) unawaited(ensureSystemFontsLoaded());
    _folio.notify(StoreMask.panel);
  }

  void togglePinnedPanel() {
    _prefs.pinnedPanelOpen = !_prefs.pinnedPanelOpen;
    _folio.notify(StoreMask.prefs);
  }

  void closePinnedPanel() =>
      _prefs.pinnedPanelOpen ? togglePinnedPanel() : null;

  void clearHighlightedSetting() {
    if (_prefs.highlightedSettingKey == null) return;
    _prefs.highlightedSettingKey = null;
    _folio.notify(StoreMask.prefs);
  }

  String? get activeProjectWorkspaceId => _prefs.activeProjectWorkspaceId;

  EngineProject? get activeProjectWorkspace =>
      _prefs.activeProjectWorkspaceId == null
      ? null
      : _cat.projects
            .where((p) => p.id == _prefs.activeProjectWorkspaceId)
            .firstOrNull;

  void openProjectWorkspace(String projectId) {
    final target = _cat.projects.where((p) => p.id == projectId).firstOrNull;
    if (target == null) return;
    _prefs
      ..activeProjectWorkspaceId = projectId
      ..commandPaletteOpen = false
      ..settingsOpen = false
      ..projectEditorOpen = false
      ..assistantEditorOpen = false;
    _folio.notify(StoreMask.prefs);
    unawaited(
      refreshAgentWorkspace(_folio, workspaceRootPath: target.folderPath),
    );
  }

  void closeProjectWorkspace() {
    if (_prefs.activeProjectWorkspaceId == null) return;
    _prefs.activeProjectWorkspaceId = null;
    _folio.notify(StoreMask.prefs);
  }

  Future<EngineWorkspaceHooksStatus?> projectHooks(String folder) async =>
      folder.trim().isEmpty
      ? null
      : _folio.guardNullable(() => _gw.workspaceHooksStatus(folder.trim()));

  Future<void> approveProjectHooks(String folder, String digest) =>
      _folio.guardVoid(() async {
        await _gw.approveWorkspaceHooks(folder.trim(), digest);
        _folio.showToast(L10nKey.toastSettingsSaved);
      });

  void openProjectEditor(String projectId) {
    _cat.editingProjectId = projectId;
    _prefs.openInlineEditor(project: true);
    _folio.notify(StoreMask.catalog | StoreMask.prefs);
  }

  void openProjectSettings([String? projectId]) {
    if (projectId != null) _cat.editingProjectId = projectId;
    openSettings(SettingsTab.projects);
  }

  void openAssistantSettings([String? assistantId]) {
    if (assistantId != null) _cat.editingAssistantId = assistantId;
    openSettings(SettingsTab.assistants);
  }

  void toggleCommandPalette() {
    _prefs.commandPaletteOpen = !_prefs.commandPaletteOpen;
    _folio.notify(StoreMask.prefs);
  }

  void closeCommandPalette() => _setBoolFlag(
    _prefs.commandPaletteOpen,
    () => _prefs.commandPaletteOpen = false,
  );

  void closeRewindMenu() => _setBoolFlag(_prefs.rewindMenuOpen, () {
    _prefs.rewindMenuOpen = false;
    _prefs.rewindCheckpointId = null;
  });

  bool get sessionTreeOpen => _prefs.sessionTreeOpen;
  bool get sessionTreePromptsOnly => _prefs.sessionTreePromptsOnly;
  bool get rewindMenuOpen => _prefs.rewindMenuOpen;
  String? get rewindCheckpointId => _prefs.rewindCheckpointId;
  String get studioFilesFilter => _prefs.studioFilesFilter;
  int get studioFilesRevealVersion => _prefs.studioFilesRevealVersion;

  void setStudioFilesFilter(String filter) {
    if (_prefs.studioFilesFilter == filter) return;
    _prefs.studioFilesFilter = filter;
    _folio.notify(StoreMask.prefs);
  }

  void openStudioDiff() {
    _prefs.studioFilesFilter = 'edited';
    _prefs.studioFilesRevealVersion++;
    unawaited(_folio.refreshCheckpoints());
    _prefs.workbenchOpen = true;
    _prefs.workbenchTab = WorkbenchTab.files;
    unawaited(_folio.refreshThreadSummary());
    _folio.notify(StoreMask.prefs);
  }

  void openSessionTree({bool onlyUserPrompts = false}) {
    unawaited(_folio.refreshTreeOutline());
    _prefs.sessionTreeOpen = true;
    _prefs.sessionTreePromptsOnly = onlyUserPrompts;
    _prefs.commandPaletteOpen = false;
    _folio.notify(StoreMask.prefs);
  }

  void closeSessionTree() {
    if (!_prefs.sessionTreeOpen) return;
    _prefs.sessionTreeOpen = false;
    _folio.notify(StoreMask.prefs);
  }

  void openRewindMenu({String? checkpointId}) {
    unawaited(_folio.refreshCheckpoints());
    _prefs.rewindMenuOpen = true;
    _prefs.rewindCheckpointId = checkpointId;
    _prefs.commandPaletteOpen = false;
    _folio.notify(StoreMask.prefs);
  }

  // --- Workbench ---

  bool get workbenchOpen => _prefs.workbenchOpen;
  WorkbenchTab get workbenchTab => _prefs.workbenchTab;
  bool get studioPaneOpen => _prefs.studioPaneOpen;
  bool get inspectorOpen => _prefs.inspectorOpen;

  void _refreshForWorkbenchTab(WorkbenchTab tab) {
    if (tab == WorkbenchTab.work) unawaited(_folio.refreshRunsAndPower());
    if (tab == WorkbenchTab.files) {
      unawaited(_folio.refreshChatFiles());
      unawaited(_folio.refreshCheckpoints());
    }
    unawaited(_folio.refreshThreadSummary());
  }

  void toggleWorkbench({WorkbenchTab? tab}) {
    if (_prefs.toggleWorkbenchState(tab: tab)) {
      _refreshForWorkbenchTab(_prefs.workbenchTab);
    }
    _folio.notify(StoreMask.panel);
  }

  void openWorkbenchTab(WorkbenchTab tab) {
    if (_prefs.openWorkbenchState(tab)) _refreshForWorkbenchTab(tab);
    _folio.notify(StoreMask.panel);
  }

  void setWorkbenchTab(WorkbenchTab tab) {
    if (_prefs.workbenchTab == tab) return;
    _prefs.workbenchTab = tab;
    if (_prefs.workbenchOpen) _refreshForWorkbenchTab(tab);
    _folio.notify(StoreMask.panel);
  }

  void closeWorkbench() {
    if (!_prefs.workbenchOpen) return;
    _prefs.workbenchOpen = false;
    _folio.notify(StoreMask.panel);
  }

  void toggleInspector() => toggleWorkbench(tab: WorkbenchTab.chat);
  void openStudioPane() => openWorkbenchTab(WorkbenchTab.work);
  void toggleStudioPane() => toggleWorkbench(tab: WorkbenchTab.work);

  // --- Split View ---

  bool get splitViewOpen => _prefs.splitViewOpen;
  String? get splitSecondaryThreadId => _prefs.splitSecondaryThreadId;
  SplitDiffTarget? get splitDiffTarget => _prefs.splitDiffTarget;

  void toggleSplitView({String? secondaryThreadId}) {
    if (_prefs.splitViewOpen && secondaryThreadId == null) {
      _prefs.splitViewOpen = false;
      _prefs.splitSecondaryThreadId = null;
      _prefs.splitDiffTarget = null;
    } else {
      _prefs.splitViewOpen = true;
      _prefs.splitDiffTarget = null;
      _prefs.splitSecondaryThreadId =
          secondaryThreadId ??
          _ts.threads
              .where((t) => t.id != _ts.activeThread?.id)
              .firstOrNull
              ?.id ??
          _ts.activeThread?.id;
    }
    _folio.notify(StoreMask.prefs);
  }

  void setSplitSecondaryThread(String threadId) {
    if (!_ts.threads.any((t) => t.id == threadId)) return;
    if (_prefs.splitViewOpen &&
        _prefs.splitDiffTarget == null &&
        _prefs.splitSecondaryThreadId == threadId) {
      return;
    }
    _prefs.splitViewOpen = true;
    _prefs.splitDiffTarget = null;
    _prefs.splitSecondaryThreadId = threadId;
    _folio.notify(StoreMask.prefs);
  }

  void openSplitDiff(SplitDiffTarget target) {
    _prefs.splitViewOpen = true;
    _prefs.splitDiffTarget = target;
    _folio.notify(StoreMask.prefs);
  }

  // --- Modal Dismissal, Links, Clipboard & Toasts ---

  bool dismissActiveModal({bool includeWorkspace = false}) {
    for (final (open, dismiss) in <(bool, VoidCallback)>[
      (_med.previewingAttachment != null, _folio.closeAttachmentPreview),
      (_med.inspectingTurnNode != null, _folio.closeTurnDetails),
      (_prefs.projectEditorOpen, _folio.dismissProjectEditor),
      (_prefs.assistantEditorOpen, _folio.dismissAssistantEditor),
      (_prefs.pinnedPanelOpen, closePinnedPanel),
      (_prefs.tabSwitcherOpen, closeTabSwitcher),
      (_prefs.rewindMenuOpen, closeRewindMenu),
      (_prefs.sessionTreeOpen, closeSessionTree),
      (_prefs.globalSearchOpen, closeGlobalSearch),
      (_prefs.commandPaletteOpen, closeCommandPalette),
      if (includeWorkspace) ...[
        (_prefs.settingsOpen, closeSettings),
        (
          _prefs.activeProjectWorkspaceId != null,
          () {
            _prefs.activeProjectWorkspaceId = null;
            _folio.notify(StoreMask.prefs);
          },
        ),
        (_ts.quotedExcerpt != null, _folio.threadController.clearQuote),
        (_prefs.searchPanelOpen, toggleSearchPanel),
        (
          _prefs.workbenchOpen,
          () {
            _prefs.workbenchOpen = false;
            _folio.notify(StoreMask.panel);
          },
        ),
      ],
    ]) {
      if (open) {
        dismiss();
        return true;
      }
    }
    return false;
  }

  void handleEscape() => dismissActiveModal(includeWorkspace: true);

  Future<void> openWebLink(String url) async {
    if (!await BistreDesktopHost.openWebLink(url)) {
      _folio.showToast(L10nKey.chatSourceOpenFailed, tone: ToastTone.error);
    }
  }

  Future<void> copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    _folio.showToast(L10nKey.toastCopied);
  }

  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    ToastTone tone = ToastTone.info,
    L10nKey? actionKey,
    VoidCallback? onAction,
    Duration? duration,
  }) {
    if (_ses.disposed) return;
    _folio.toast.show(
      ToastMessage(
        key,
        args: args,
        tone: tone,
        actionKey: actionKey,
        onAction: onAction,
      ),
      duration ?? ToastDuration.brief.value,
    );
  }
}

/// Forwarding facade on [FolioController] delegating to [SettingsController].
extension SettingsControllerFacade on FolioController {
  EngineSettingsProjection get settingsProjection =>
      settingsController.settingsProjection;
  Future<void> refreshSettingsProjection() =>
      settingsController.refreshSettingsProjection();
  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
  }) => settingsController.applySettingMutation(mutation, quiet: quiet);
  Future<bool> applySlashSetting(String input) =>
      settingsController.applySlashSetting(input);
  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) => settingsController.exportSettingsToFile(
    filePath,
    notifySuccess: notifySuccess,
  );
  Future<bool> importSettingsFromFile(String filePath) =>
      settingsController.importSettingsFromFile(filePath);
  Future<bool> importSettingsJson(String raw, {bool allowLoosening = false}) =>
      settingsController.importSettingsJson(
        raw,
        allowLoosening: allowLoosening,
      );
  Future<bool> resetUserSettings() => settingsController.resetUserSettings();
  int get historyMessageLimit => settingsController.historyMessageLimit;
  String get messageNavVisibility => settingsController.messageNavVisibility;
  Future<void> setHistoryMessageLimit(int limit) =>
      settingsController.setHistoryMessageLimit(limit);
  Future<void> setMediaOptions(MediaOptions next) =>
      settingsController.setMediaOptions(next);
  Future<void> toggleDisabledThinkingLevel(String levelKey) =>
      settingsController.toggleDisabledThinkingLevel(levelKey);
  Future<void> saveUiPrefs(UiDisplayPrefs next, {bool quiet = false}) =>
      settingsController.saveUiPrefs(next, quiet: quiet);
  Future<void> setReasoningEffort(String effort) =>
      settingsController.setReasoningEffort(effort);
  Future<void> setTermuxBridgeEnabled(bool enabled) =>
      settingsController.setTermuxBridgeEnabled(enabled);
  Future<void> setProfileAvatarPath(String path) =>
      settingsController.setProfileAvatarPath(path);
  bool get isPersistentMode => settingsController.isPersistentMode;
  Future<void> setThreadPersistentMode(bool enabled) =>
      settingsController.setThreadPersistentMode(enabled);
  Future<void> setDefaultPersistentMode(bool enabled) =>
      settingsController.setDefaultPersistentMode(enabled);
  void setSystemBrightness(bool isDark) =>
      settingsController.setSystemBrightness(isDark);
  Future<void> ensureSystemFontsLoaded() =>
      settingsController.ensureSystemFontsLoaded();
  Future<bool> applyLocalProseFont({
    required String familyLabel,
    required String filePath,
  }) => settingsController.applyLocalProseFont(
    familyLabel: familyLabel,
    filePath: filePath,
  );
  Future<bool> applyLocalMonoFont({
    required String familyLabel,
    required String filePath,
  }) => settingsController.applyLocalMonoFont(
    familyLabel: familyLabel,
    filePath: filePath,
  );
  Future<void> resetProseFont() => settingsController.resetProseFont();
  Future<void> resetMonoFont() => settingsController.resetMonoFont();
  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) => settingsController.persistWindowBounds(bounds, immediate: immediate);
  Map<String, String> get shortcutBindings =>
      settingsController.shortcutBindings;
  String shortcutFor(String actionId) =>
      settingsController.shortcutFor(actionId);
  Future<void> setShortcutBinding(String actionId, String combo) =>
      settingsController.setShortcutBinding(actionId, combo);
  Future<void> resetShortcuts() => settingsController.resetShortcuts();
  String effectiveWindowTitle({
    required String appTitle,
    String? defaultThreadTitle,
  }) => settingsController.effectiveWindowTitle(
    appTitle: appTitle,
    defaultThreadTitle: defaultThreadTitle,
  );
  void syncPrivacyWindowTitle({required String appTitle}) =>
      settingsController.syncPrivacyWindowTitle(appTitle: appTitle);
  Listenable get sidebarList => settingsController.sidebarList;
  List<EngineThread> get openTabs => settingsController.openTabs;
  Future<void> closeTab(String threadId) =>
      settingsController.closeTab(threadId);
  List<EngineThread> get emptyOpenTabs => settingsController.emptyOpenTabs;
  void closeEmptyTabs() => settingsController.closeEmptyTabs();
  Future<void> cycleTab(int delta) => settingsController.cycleTab(delta);
  void openTabSwitcher() => settingsController.openTabSwitcher();
  void closeTabSwitcher() => settingsController.closeTabSwitcher();
  void toggleSidebar() => settingsController.toggleSidebar();
  void setSidebarTab(SidebarTab tab) => settingsController.setSidebarTab(tab);
  void setSidebarFilter(String query) =>
      settingsController.setSidebarFilter(query);
  void toggleSearchPanel() => settingsController.toggleSearchPanel();
  void openGlobalSearch() => settingsController.openGlobalSearch();
  void closeGlobalSearch() => settingsController.closeGlobalSearch();
  void toggleGlobalSearch() => settingsController.toggleGlobalSearch();
  String? get pendingSettingsSectionKey =>
      settingsController.pendingSettingsSectionKey;
  void clearPendingSettingsSectionKey() =>
      settingsController.clearPendingSettingsSectionKey();
  void openAssistantEditor([String? assistantId]) =>
      settingsController.openAssistantEditor(assistantId);
  void setSettingsTab(SettingsTab tab) =>
      settingsController.setSettingsTab(tab);
  void togglePinnedPanel() => settingsController.togglePinnedPanel();
  void clearHighlightedSetting() =>
      settingsController.clearHighlightedSetting();
  String? get activeProjectWorkspaceId =>
      settingsController.activeProjectWorkspaceId;
  EngineProject? get activeProjectWorkspace =>
      settingsController.activeProjectWorkspace;
  void openProjectWorkspace(String projectId) =>
      settingsController.openProjectWorkspace(projectId);
  void closeProjectWorkspace() => settingsController.closeProjectWorkspace();
  Future<EngineWorkspaceHooksStatus?> projectHooks(String folder) =>
      settingsController.projectHooks(folder);
  Future<void> approveProjectHooks(String folder, String digest) =>
      settingsController.approveProjectHooks(folder, digest);
  void openProjectEditor(String projectId) =>
      settingsController.openProjectEditor(projectId);
  void openProjectSettings([String? projectId]) =>
      settingsController.openProjectSettings(projectId);
  void openAssistantSettings([String? assistantId]) =>
      settingsController.openAssistantSettings(assistantId);
  void toggleCommandPalette() => settingsController.toggleCommandPalette();
  void closeCommandPalette() => settingsController.closeCommandPalette();
  void closeRewindMenu() => settingsController.closeRewindMenu();
  bool get sessionTreeOpen => settingsController.sessionTreeOpen;
  bool get sessionTreePromptsOnly => settingsController.sessionTreePromptsOnly;
  bool get rewindMenuOpen => settingsController.rewindMenuOpen;
  String? get rewindCheckpointId => settingsController.rewindCheckpointId;
  String get studioFilesFilter => settingsController.studioFilesFilter;
  int get studioFilesRevealVersion =>
      settingsController.studioFilesRevealVersion;
  void setStudioFilesFilter(String filter) =>
      settingsController.setStudioFilesFilter(filter);
  void openStudioDiff() => settingsController.openStudioDiff();
  void openSessionTree({bool onlyUserPrompts = false}) =>
      settingsController.openSessionTree(onlyUserPrompts: onlyUserPrompts);
  void openRewindMenu({String? checkpointId}) =>
      settingsController.openRewindMenu(checkpointId: checkpointId);
  bool get workbenchOpen => settingsController.workbenchOpen;
  WorkbenchTab get workbenchTab => settingsController.workbenchTab;
  bool get studioPaneOpen => settingsController.studioPaneOpen;
  bool get inspectorOpen => settingsController.inspectorOpen;
  void toggleWorkbench({WorkbenchTab? tab}) =>
      settingsController.toggleWorkbench(tab: tab);
  void openWorkbenchTab(WorkbenchTab tab) =>
      settingsController.openWorkbenchTab(tab);
  void setWorkbenchTab(WorkbenchTab tab) =>
      settingsController.setWorkbenchTab(tab);
  void closeWorkbench() => settingsController.closeWorkbench();
  void toggleInspector() => settingsController.toggleInspector();
  void openStudioPane() => settingsController.openStudioPane();
  void toggleStudioPane() => settingsController.toggleStudioPane();
  bool get splitViewOpen => settingsController.splitViewOpen;
  String? get splitSecondaryThreadId =>
      settingsController.splitSecondaryThreadId;
  SplitDiffTarget? get splitDiffTarget => settingsController.splitDiffTarget;
  void toggleSplitView({String? secondaryThreadId}) =>
      settingsController.toggleSplitView(secondaryThreadId: secondaryThreadId);
  void setSplitSecondaryThread(String threadId) =>
      settingsController.setSplitSecondaryThread(threadId);
  void openSplitDiff(SplitDiffTarget target) =>
      settingsController.openSplitDiff(target);
  bool dismissActiveModal({bool includeWorkspace = false}) =>
      settingsController.dismissActiveModal(includeWorkspace: includeWorkspace);
  void handleEscape() => settingsController.handleEscape();
}
