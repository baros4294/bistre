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

  Future<void> refreshSettingsProjection({bool notify = true}) =>
      _folio.nonFatalVoid('settings_projection', () async {
        final proj = await _gw.getSettingsProjection();
        if (_ses.disposed) return;
        _prefs.settingsProjection = proj.copyWith(
          settings: _prefs.settings,
          uiPrefs: _prefs.uiPrefs,
        );
        if (notify) _folio.notify(StoreMask.prefs);
      });

  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
    bool notifyUi = true,
  }) {
    if (_ses.bootState != BootState.ready) return Future<bool>.value(false);
    return _runSettingsMutation(
      () => _gw.applySettingMutation(mutation),
      quiet: quiet,
      notifyUi: notifyUi,
    );
  }

  Future<bool> _runSettingsMutation(
    Future<EngineSettingMutationResult> Function() call, {
    bool quiet = false,
    bool notifyUi = true,
  }) {
    final replaceEpoch = _prefs.settingsReplaceEpoch;
    final prev = _prefs.settingsSaveChain;
    Future<bool> run() async {
      if (_ses.disposed || replaceEpoch != _prefs.settingsReplaceEpoch) {
        return false;
      }
      try {
        final prevSettings = _prefs.settings, prevUi = _prefs.uiPrefs;
        final result = await call();
        if (_ses.disposed || replaceEpoch != _prefs.settingsReplaceEpoch) {
          return false;
        }
        _prefs.settingsProjection = result.projection.copyWith(
          settings: result.settings,
          uiPrefs: result.uiPrefs ?? _prefs.uiPrefs,
        );
        _prefs.sidebarOpen = _folio.sidebarOpenNotifier.value =
            result.settings.sidebarOpen;
        _prefs.disabledThinkingLevels = result.settings.disabledThinkingLevels
            .toSet();
        _prefs.profileAvatarPath = result.settings.userAvatarPath;
        if (result.settings.locale != prevSettings.locale) {
          await _folio.onLocaleSynced?.call(result.settings.locale);
        }
        if (_prefs.uiPrefs.runOnStartup != prevUi.runOnStartup) {
          unawaited(
            BistreDesktopHost.setAutoStart(_prefs.uiPrefs.runOnStartup),
          );
        }
        if (_prefs.uiPrefs.systemTrayEnabled != prevUi.systemTrayEnabled) {
          unawaited(
            BistreDesktopHost.setTrayEnabled(_prefs.uiPrefs.systemTrayEnabled),
          );
        }
        if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
        if (!quiet) _folio.showToast(L10nKey.toastSettingsSaved);
        if (notifyUi) _folio.notify(StoreMask.prefsAppearance);
        return true;
      } catch (e) {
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

  /// Updates the in-memory custom accent preview during color picker drags
  /// without issuing SQLite writes until `onChangeEnd`.
  void previewCustomAccentHex(String hex) {
    if (_ses.disposed) return;
    _prefs.settings = _prefs.settings.copyWith(
      accentPreset: 'custom',
      customAccentHex: hex,
    );
    _folio.notify(StoreMask.prefsAppearance);
  }

  /// Updates in-memory custom surface token overrides during color picker drags
  /// without issuing SQLite writes until `onChangeEnd`.
  void previewCustomThemeOverrides(BistreCustomThemeOverrides next) {
    if (_ses.disposed) return;
    _prefs.uiPrefs = _prefs.uiPrefs.copyWith(customTheme: next);
    _folio.notify(StoreMask.prefsAppearance);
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
      applyUiPrefsKvBootstrap(
        _prefs,
        rawUi,
        (e) => _folio.noteNonFatal('ui_prefs_reload', e),
      );
    }
    await loadExtendedKvPrefs();
    await _folio.modelCatalogController.loadModelPickerPrefs(force: true);
    await _folio.threadWorkspaceController.loadAgentWorkspaceConfig();
    await _folio.assistantCatalogController.loadAllAssistantTools();
    await _folio.libraryController.refreshLibrary();
    await refreshSettingsProjection(notify: false);
    if (_ses.disposed) return;
    _folio.appearance.value = _folio.currentAppearance();
    await _folio.onLocaleSynced?.call(_prefs.settings.locale);
    _folio.invalidateContextUsage();
  }

  /// Rehydrates all settings, projections, extended KV preferences, storage
  /// file lists, providers, assistants, and thread/feed state after a database
  /// restore succeeds.
  Future<void> rehydrateAfterDatabaseRestore() async {
    final health = await _gw.getHealth();
    final snap = await SessionStore.loadBootPayload(
      gateway: _gw,
      initialHealth: health,
      nodeWindowLimit: ThreadStore.kInitialNodesPageSize,
      onSnapshotFallback: (e) =>
          _folio.noteNonFatal('restore_snapshot_fallback', e),
    );
    if (_ses.disposed) return;
    _ses.health = snap.health;
    _folio.replaceSettings(snap.settings);
    _cat
      ..providers = snap.providers
      ..assistants = snap.assistants;
    await _reloadAfterSettingsMutation();
    if (_ses.disposed) return;
    await _folio.otaStorageController.refreshStorageFiles();
    if (_ses.disposed) return;
    final oldIds = <String>{for (final t in _ts.threads) t.id};
    final newIds = <String>{for (final t in snap.threads) t.id};
    for (final id in oldIds) {
      if (!newIds.contains(id)) _folio.cleanupThreadState(id);
    }
    _ts.openTabIds.clear();
    _ts.threads = snap.threads;
    if (snap.threads.isEmpty) {
      _ts
        ..activeThread = null
        ..renderProjection = EngineRenderProjection.empty
        ..activeTodos = const <EngineTodoItemRecord>[];
      _ts.transitions.cancelAll();
      _ses.activeThreadId = null;
      _folio.liveTurn.clear();
    } else {
      await _folio.threadActivationController.activateThread(
        snap.threads.first,
        snapshot: snap.activeThreadId == snap.threads.first.id ? snap : null,
      );
    }
    if (_ses.disposed) return;
    _folio.notify(
      StoreMask.threadSwitch |
          StoreMask.provider |
          StoreMask.prefsAppearance |
          StoreMask.catalog,
    );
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
        final (rawDm, rawLimit, rawMedia, rawFolders) = await (
          _gw.getKvMeta('settings.default_models'),
          _gw.getKvMeta(kHistoryLimitKvKey),
          _gw.getKvMeta(MediaOptions.kvKey),
          _gw.getKvMeta('agent.workspace_folders'),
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
        if (decodeKvJsonMap(rawMedia) case final m?) {
          _prefs.mediaOptions = MediaOptions.fromJson(m);
        }
        _prefs.disabledThinkingLevels = _prefs.settings.disabledThinkingLevels
            .toSet();
        if (decodeKvStringList(rawFolders) case final fs?) {
          final root = _ts.workspaceRootPath.trim();
          _ts.workspaceFolders = root.isNotEmpty && !fs.contains(root)
              ? <String>[...fs, root]
              : fs;
          if (root.isEmpty && fs.isNotEmpty) {
            _ts.workspaceRootPath = fs.first;
          }
        } else if (_ts.workspaceRootPath.isNotEmpty) {
          _ts.workspaceFolders = <String>[_ts.workspaceRootPath];
        }
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (!_ses.disposed) {
            unawaited(_folio.threadWorkspaceController.refreshGitBranch());
          }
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
    await applySettingMutation(
      EngineSettingMutation.textValue(
        'disabled_thinking_levels',
        jsonEncode(next.toList()..sort()),
      ),
    );
  }

  Future<void> setReasoningEffort(String effort) => applySettingMutation(
    EngineSettingMutation.textValue('reasoning_effort', effort),
    quiet: true,
  );

  Future<void> setTermuxBridgeEnabled(bool enabled) => applySettingMutation(
    EngineSettingMutation.boolValue('termux_bridge_enabled', enabled),
  );

  Future<void> setProfileAvatarPath(String path) => applySettingMutation(
    EngineSettingMutation.textValue('user_avatar_path', path.trim()),
  );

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

  Future<void> setDefaultPersistentMode(bool enabled) => applySettingMutation(
    EngineSettingMutation.boolValue('persistent_mode', enabled),
  );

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
    final famOk = await applySettingMutation(
      EngineSettingMutation.textValue(
        mono ? 'mono_font_family' : 'prose_font_family',
        family,
      ),
      quiet: true,
      notifyUi: false,
    );
    final pathOk = await applySettingMutation(
      EngineSettingMutation.textValue(
        mono ? 'mono_font_path' : 'prose_font_path',
        path,
      ),
      quiet: true,
    );
    if (famOk && pathOk) _folio.showToast(toast);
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

  String? _pendingWindowBoundsJson;
  bool _windowBoundsFlushScheduled = false;

  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) async {
    if (_ses.bootState != BootState.ready) return;
    final encoded = bounds.toJsonString();
    if (encoded == _prefs.settings.windowBoundsJson &&
        _pendingWindowBoundsJson == null) {
      return;
    }
    _pendingWindowBoundsJson = encoded;
    if (immediate) {
      _windowBoundsFlushScheduled = false;
      final latest = _pendingWindowBoundsJson;
      _pendingWindowBoundsJson = null;
      if (latest != null && latest != _prefs.settings.windowBoundsJson) {
        await applySettingMutation(
          EngineSettingMutation.textValue('window_bounds_json', latest),
          quiet: true,
          notifyUi: false,
        );
      }
      return;
    }
    if (_windowBoundsFlushScheduled) return;
    _windowBoundsFlushScheduled = true;
    await Future<void>.microtask(() async {
      _windowBoundsFlushScheduled = false;
      final latest = _pendingWindowBoundsJson;
      _pendingWindowBoundsJson = null;
      if (_ses.disposed ||
          latest == null ||
          latest == _prefs.settings.windowBoundsJson) {
        return;
      }
      await applySettingMutation(
        EngineSettingMutation.textValue('window_bounds_json', latest),
        quiet: true,
        notifyUi: false,
      );
    });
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
      applySettingMutation(
        EngineSettingMutation.textValue(
          'custom_shortcuts_json',
          jsonEncode(<String, String>{...shortcutBindings, actionId: combo}),
        ),
      );

  Future<void> resetShortcuts() => applySettingMutation(
    const EngineSettingMutation.textValue('custom_shortcuts_json', ''),
  );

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

  // --- Sidebar, Modals, Workbench & Navigation ---

  Listenable get sidebarList =>
      _folio.stores.sidebarList(_prefs.sidebarTab == SidebarTab.assistant);

  void _setBoolFlag(bool current, void Function() update) {
    if (!current) return;
    update();
    _folio.notify(StoreMask.prefs);
  }

  void toggleSidebar() {
    final nextOpen = !_prefs.sidebarOpen;
    _prefs.sidebarOpen = _folio.sidebarOpenNotifier.value = nextOpen;
    if (_ses.bootState != BootState.ready) return;
    closeSettings();
    unawaited(
      applySettingMutation(
        EngineSettingMutation.boolValue('sidebar_open', nextOpen),
        quiet: true,
        notifyUi: false,
      ).then((ok) {
        if (!ok && !_ses.disposed) {
          _prefs.sidebarOpen = _folio.sidebarOpenNotifier.value =
              _prefs.settings.sidebarOpen;
        }
      }),
    );
  }

  void setSidebarTab(SidebarTab tab) {
    _setBoolFlag(_prefs.sidebarTab != tab, () => _prefs.sidebarTab = tab);
    if (tab == SidebarTab.pinned && _folio.hasMoreThreads) {
      unawaited(_folio.threadController.ensureAllThreadsLoaded());
    }
  }

  void setSidebarFilter(String query) {
    _folio.sidebarFilterQuery.value = query;
    if (query.trim().isNotEmpty && _folio.hasMoreThreads) {
      unawaited(_folio.threadController.ensureAllThreadsLoaded());
    }
  }

  void toggleSearchPanel() {
    _prefs.searchPanelOpen = !_prefs.searchPanelOpen;
    if (!_prefs.searchPanelOpen) _folio.search.clear();
    _folio.notify(StoreMask.prefs | dismissSettingsForChatMask());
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
    unawaited(
      _folio.lifecycleController.ensureSecondaryPostBootMetadataLoaded(),
    );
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
    unawaited(
      _folio.lifecycleController.ensureSecondaryPostBootMetadataLoaded(),
    );
    setSettingsTab(tab);
  }

  int _clearOpenSettingsMask() {
    if (!_prefs.settingsOpen) return 0;
    _prefs.settingsOpen = false;
    final hadDiag = _ses.settingsDiagnostic != null;
    _ses.clearSettingsDiagnostic();
    return StoreMask.panel | (hadDiag ? StoreMask.session : 0);
  }

  /// Clears open Settings state during chat-surface navigation once booted,
  /// returning the notification mask to merge or `0` when already closed/pre-boot.
  int dismissSettingsForChatMask() =>
      _ses.bootState == BootState.ready ? _clearOpenSettingsMask() : 0;

  void closeSettings() {
    final mask = _clearOpenSettingsMask();
    if (mask != 0) _folio.notify(mask);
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
    _prefs.inspectedSubagentRun = null;
    unawaited(_folio.refreshThreadSummary());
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
  EngineAgentRun? get inspectedSubagentRun => _prefs.inspectedSubagentRun;

  void openSubagentDrawer(EngineAgentRun run) {
    _prefs.inspectedSubagentRun = run;
    _prefs.workbenchOpen = false;
    _folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void closeSubagentDrawer() {
    if (_prefs.inspectedSubagentRun == null) return;
    _prefs.inspectedSubagentRun = null;
    _folio.notify(StoreMask.panel);
  }

  void _refreshForWorkbenchTab(WorkbenchTab tab) {
    if (tab == WorkbenchTab.work)
      unawaited(_folio.agentRunController.refreshRunsAndPower());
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
    _folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void openWorkbenchTab(WorkbenchTab tab) {
    if (_prefs.openWorkbenchState(tab)) _refreshForWorkbenchTab(tab);
    _folio.notify(StoreMask.panel | dismissSettingsForChatMask());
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

  void openStudioPane() => openWorkbenchTab(WorkbenchTab.work);
  void toggleStudioPane() => toggleWorkbench(tab: WorkbenchTab.work);

  // --- Modal Dismissal, Links, Clipboard & Toasts ---

  bool dismissActiveModal({bool includeWorkspace = false}) {
    for (final (open, dismiss) in <(bool, VoidCallback)>[
      (_med.previewingAttachment != null, _folio.closeAttachmentPreview),
      (_med.inspectingTurnNode != null, _folio.closeTurnDetails),
      (_prefs.pinnedPanelOpen, closePinnedPanel),
      (_prefs.rewindMenuOpen, closeRewindMenu),
      (_prefs.globalSearchOpen, closeGlobalSearch),
      (_prefs.commandPaletteOpen, closeCommandPalette),
      if (includeWorkspace) ...[
        (_prefs.settingsOpen, closeSettings),
        (_ts.quotedExcerpt != null, _folio.composerDraftController.clearQuote),
        (_prefs.searchPanelOpen, toggleSearchPanel),
        (_prefs.inspectedSubagentRun != null, closeSubagentDrawer),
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
  void previewCustomAccentHex(String hex) =>
      settingsController.previewCustomAccentHex(hex);
  void previewCustomThemeOverrides(BistreCustomThemeOverrides next) =>
      settingsController.previewCustomThemeOverrides(next);
  Future<void> rehydrateAfterDatabaseRestore() =>
      settingsController.rehydrateAfterDatabaseRestore();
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
  void setSettingsTab(SettingsTab tab) =>
      settingsController.setSettingsTab(tab);
  void togglePinnedPanel() => settingsController.togglePinnedPanel();
  void clearHighlightedSetting() =>
      settingsController.clearHighlightedSetting();
  void toggleCommandPalette() => settingsController.toggleCommandPalette();
  void closeCommandPalette() => settingsController.closeCommandPalette();
  void closeRewindMenu() => settingsController.closeRewindMenu();
  bool get rewindMenuOpen => settingsController.rewindMenuOpen;
  String? get rewindCheckpointId => settingsController.rewindCheckpointId;
  String get studioFilesFilter => settingsController.studioFilesFilter;
  int get studioFilesRevealVersion =>
      settingsController.studioFilesRevealVersion;
  void setStudioFilesFilter(String filter) =>
      settingsController.setStudioFilesFilter(filter);
  void openStudioDiff() => settingsController.openStudioDiff();
  void openRewindMenu({String? checkpointId}) =>
      settingsController.openRewindMenu(checkpointId: checkpointId);
  bool get workbenchOpen => settingsController.workbenchOpen;
  WorkbenchTab get workbenchTab => settingsController.workbenchTab;
  bool get studioPaneOpen => settingsController.studioPaneOpen;
  EngineAgentRun? get inspectedSubagentRun =>
      settingsController.inspectedSubagentRun;
  void openSubagentDrawer(EngineAgentRun run) =>
      settingsController.openSubagentDrawer(run);
  void closeSubagentDrawer() => settingsController.closeSubagentDrawer();
  void toggleWorkbench({WorkbenchTab? tab}) =>
      settingsController.toggleWorkbench(tab: tab);
  void openWorkbenchTab(WorkbenchTab tab) =>
      settingsController.openWorkbenchTab(tab);
  void setWorkbenchTab(WorkbenchTab tab) =>
      settingsController.setWorkbenchTab(tab);
  void closeWorkbench() => settingsController.closeWorkbench();
  void openStudioPane() => settingsController.openStudioPane();
  void toggleStudioPane() => settingsController.toggleStudioPane();
  bool dismissActiveModal({bool includeWorkspace = false}) =>
      settingsController.dismissActiveModal(includeWorkspace: includeWorkspace);
  void handleEscape() => settingsController.handleEscape();
}
