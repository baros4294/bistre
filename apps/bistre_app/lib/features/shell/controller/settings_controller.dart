import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/scheduler.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';

export 'settings_host_prefs.dart';
export 'settings_navigation_extension.dart';

/// Core settings, appearance, import/export, and extended KV preference base.
abstract class SettingsControllerBase {
  SettingsControllerBase(this.folio);

  final FolioController folio;

  BistreEngineGateway get _gw => folio.gateway;
  UiPrefsStore get prefs => folio.prefs;
  SessionStore get session => folio.session;
  ThreadStore get threadStore => folio.threadStore;
  CatalogStore get _cat => folio.catalog;
  MediaVoiceStore get media => folio.media;

  String? pendingWindowBoundsJson;
  bool windowBoundsFlushScheduled = false;

  // --- Rust Settings Projection & Typed Mutations ---

  EngineSettingsProjection get settingsProjection => prefs.settingsProjection;

  Future<void> refreshSettingsProjection({bool notify = true}) =>
      folio.nonFatalVoid('settings_projection', () async {
        final proj = await _gw.getSettingsProjection();
        if (session.disposed) return;
        prefs.settingsProjection = proj.copyWith(
          settings: prefs.settings,
          uiPrefs: prefs.uiPrefs,
        );
        if (notify) folio.notify(StoreMask.prefs);
      });

  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
    bool notifyUi = true,
  }) {
    if (session.bootState != BootState.ready) return Future<bool>.value(false);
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
    final replaceEpoch = prefs.settingsReplaceEpoch;
    final prev = prefs.settingsSaveChain;
    Future<bool> run() async {
      if (session.disposed || replaceEpoch != prefs.settingsReplaceEpoch) {
        return false;
      }
      try {
        final prevSettings = prefs.settings, prevUi = prefs.uiPrefs;
        final result = await call();
        if (session.disposed || replaceEpoch != prefs.settingsReplaceEpoch) {
          return false;
        }
        final nextSections = result.projection.sections.isNotEmpty
            ? result.projection.sections
            : prefs.settingsProjection.sections;
        prefs.settingsProjection = result.projection.copyWith(
          sections: nextSections,
          settings: result.settings,
          uiPrefs: result.uiPrefs ?? prefs.uiPrefs,
        );
        prefs.sidebarOpen = folio.sidebarOpenNotifier.value =
            result.settings.sidebarOpen;
        prefs.disabledThinkingLevels = result.settings.disabledThinkingLevels
            .toSet();
        prefs.profileAvatarPath = result.settings.userAvatarPath;
        if (result.settings.locale != prevSettings.locale) {
          await folio.onLocaleSynced?.call(result.settings.locale);
        }
        if (result.settings.clockFormat != prevSettings.clockFormat) {
          folio.onClockFormatSynced?.call(result.settings.clockFormat);
        }
        if (prefs.uiPrefs.runOnStartup != prevUi.runOnStartup) {
          final desktop = BistreHostBridge.desktop;
          if (desktop != null) {
            unawaited(desktop.setAutoStart(prefs.uiPrefs.runOnStartup));
          }
        }
        if (prefs.uiPrefs.systemTrayEnabled != prevUi.systemTrayEnabled) {
          final desktop = BistreHostBridge.desktop;
          if (desktop != null) {
            unawaited(desktop.setTrayEnabled(prefs.uiPrefs.systemTrayEnabled));
          }
        }
        if (prefs.settingsOpen) folio.clearSettingsDiagnostic();
        if (!quiet) folio.showToast(L10nKey.toastSettingsSaved);
        if (notifyUi) folio.notify(StoreMask.prefsAppearance);
        return true;
      } catch (e) {
        failControllerWithToast(folio, e);
        return false;
      }
    }

    late final Future<bool> op;
    op = (prev == null ? run() : prev.then((_) => run())).whenComplete(() {
      if (identical(prefs.settingsSaveChain, op)) {
        prefs.settingsSaveChain = null;
      }
    });
    prefs.settingsSaveChain = op;
    return op;
  }

  /// Updates the in-memory custom accent preview during color picker drags
  /// without issuing SQLite writes until `onChangeEnd`.
  void previewCustomAccentHex(String hex) {
    if (session.disposed) return;
    prefs.settings = prefs.settings.copyWith(
      accentPreset: 'custom',
      customAccentHex: hex,
    );
    folio.notify(StoreMask.prefsAppearance);
  }

  /// Updates in-memory custom surface token overrides during color picker drags
  /// without issuing SQLite writes until `onChangeEnd`.
  void previewCustomThemeOverrides(BistreCustomThemeOverrides next) {
    if (session.disposed) return;
    prefs.uiPrefs = prefs.uiPrefs.copyWith(customTheme: next);
    folio.notify(StoreMask.prefsAppearance);
  }

  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) => guardControllerBoolToast(folio, () async {
    await File(filePath).writeAsString(await _gw.exportSettingsJson());
  }, notifySuccess ? L10nKey.toastExported : null);

  Future<bool> importSettingsFromFile(String filePath) =>
      guardControllerToastOr<bool>(
        folio,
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
    prefs.uiPrefs = const UiDisplayPrefs();
    if (rawUi != null && rawUi.trim().isNotEmpty) {
      applyUiPrefsKvBootstrap(
        prefs,
        rawUi,
        (e) => folio.noteNonFatal('ui_prefs_reload', e),
      );
    }
    await loadExtendedKvPrefs();
    await folio.modelCatalogController.loadModelPickerPrefs(force: true);
    await folio.threadWorkspaceController.loadAgentWorkspaceConfig();
    await folio.assistantCatalogController.loadAllAssistantTools();
    await folio.libraryController.refreshLibrary();
    await refreshSettingsProjection(notify: false);
    if (session.disposed) return;
    folio.appearance.value = folio.currentAppearance();
    await folio.onLocaleSynced?.call(prefs.settings.locale);
    folio.onClockFormatSynced?.call(prefs.settings.clockFormat);
    folio.invalidateContextUsage();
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
          folio.noteNonFatal('restore_snapshot_fallback', e),
    );
    if (session.disposed) return;
    session.health = snap.health;
    folio.replaceSettings(snap.settings);
    _cat
      ..providers = snap.providers
      ..assistants = snap.assistants;
    await _reloadAfterSettingsMutation();
    if (session.disposed) return;
    await folio.otaStorageController.refreshStorageFiles();
    if (session.disposed) return;
    final oldIds = <String>{for (final t in threadStore.threads) t.id};
    final newIds = <String>{for (final t in snap.threads) t.id};
    for (final id in oldIds) {
      if (!newIds.contains(id)) folio.cleanupThreadState(id);
    }
    threadStore.openTabIds.clear();
    threadStore.threads = snap.threads;
    if (snap.threads.isEmpty) {
      threadStore
        ..activeThread = null
        ..renderProjection = EngineRenderProjection.empty
        ..activeTodos = const <EngineTodoItemRecord>[];
      threadStore.transitions.cancelAll();
      session.activeThreadId = null;
      folio.liveTurn.clear();
    } else {
      await folio.threadActivationController.activateThread(
        snap.threads.first,
        snapshot: snap.activeThreadId == snap.threads.first.id ? snap : null,
      );
    }
    if (session.disposed) return;
    folio.notify(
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
      folio.replaceSettings(
        await _gw.importSettingsJson(raw, allowLoosening: allowLoosening),
      );
      await _reloadAfterSettingsMutation();
      folio.showToast(L10nKey.toastImported);
      folio.notify(StoreMask.provider | StoreMask.prefsAppearance);
      return true;
    } catch (e) {
      final key = FolioControllerBase.extractDiagKey(e);
      if (key == 'diag.import.loosens_safety' && !allowLoosening) {
        folio.showToast(
          L10nKey.diagImportLoosensSafety,
          actionKey: L10nKey.settingsImportAnyway,
          duration: const Duration(seconds: 12),
          onAction: () {
            folio.dismissToast();
            unawaited(importSettingsJson(raw, allowLoosening: true));
          },
        );
        return false;
      }
      failControllerWithToast(folio, e);
      return false;
    }
  }

  Future<bool> resetUserSettings() => guardControllerBoolToast(folio, () async {
    folio.replaceSettings(await _gw.resetUserSettings());
    await _reloadAfterSettingsMutation();
    folio.notify(StoreMask.provider | StoreMask.prefsAppearance);
  }, L10nKey.toastSettingsReset);

  // --- Extended KV Prefs, Display & Appearance ---

  int get historyMessageLimit => prefs.historyMessageLimit;
  String get messageNavVisibility => prefs.uiPrefs.messageNavVisibility;

  Future<void> setHistoryMessageLimit(int limit) async {
    if (!kHistoryLimits.contains(limit)) return;
    await persistOptimistic<int>(
      folio,
      limit,
      () => prefs.historyMessageLimit,
      (v) => prefs.historyMessageLimit = v,
      () => persistControllerKv(folio, kHistoryLimitKvKey, '$limit'),
      notifyMask: StoreMask.prefs,
    );
  }

  Future<void> loadExtendedKvPrefs() => folio.nonFatalVoid(
    'load_extended_prefs',
    () async {
      final (
        defaultModels,
        rawLimit,
        rawMedia,
        rawFolders,
        rawArchived,
      ) = await (
        _gw.getDefaultModels(),
        _gw.getKvMeta(kHistoryLimitKvKey),
        _gw.getKvMeta(MediaOptions.kvKey),
        _gw.getKvMeta('agent.workspace_folders'),
        _gw.getKvMeta(ThreadStore.kArchivedThreadsKvKey),
      ).wait;
      _cat.defaultModels = defaultModels;
      if (decodeKvStringList(rawArchived) case final archivedIds?) {
        threadStore.archivedThreadIds = archivedIds.toSet();
        threadStore.archivedRevision++;
      }
      final limit = int.tryParse(rawLimit ?? '') ?? 0;
      prefs.historyMessageLimit = kHistoryLimits.contains(limit) ? limit : 0;
      final desktop = BistreHostBridge.desktop;
      if (desktop != null && prefs.uiPrefs.systemTrayEnabled) {
        unawaited(desktop.setTrayEnabled(true));
      }
      if (desktop != null && prefs.uiPrefs.runOnStartup) {
        unawaited(desktop.setAutoStart(true));
      }
      if (decodeKvJsonMap(rawMedia) case final m?) {
        prefs.mediaOptions = MediaOptions.fromWireMap(m);
      }
      prefs.disabledThinkingLevels = prefs.settings.disabledThinkingLevels
          .toSet();
      if (decodeKvStringList(rawFolders) case final fs?) {
        final root = threadStore.workspaceRootPath.trim();
        threadStore.workspaceFolders = root.isNotEmpty && !fs.contains(root)
            ? <String>[...fs, root]
            : fs;
        if (root.isEmpty && fs.isNotEmpty) {
          threadStore.workspaceRootPath = fs.first;
        }
      } else if (threadStore.workspaceRootPath.isNotEmpty) {
        threadStore.workspaceFolders = <String>[threadStore.workspaceRootPath];
      }
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!session.disposed) {
          unawaited(folio.threadWorkspaceController.refreshGitBranch());
        }
      });
    },
  );

  Future<void> setMediaOptions(MediaOptions next) => persistOptimistic(
    folio,
    next,
    () => prefs.mediaOptions,
    (v) => prefs.mediaOptions = v,
    () => persistControllerKv(
      folio,
      MediaOptions.kvKey,
      jsonEncode(next.toWireMap()),
    ),
    notifyMask: StoreMask.prefs,
  );

  Future<void> toggleDisabledThinkingLevel(String levelKey) async {
    final next = Set<String>.of(prefs.disabledThinkingLevels);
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
      session.chatState.threadPersistentOverride ??
      prefs.settings.persistentMode;

  Future<void> setThreadPersistentMode(bool enabled) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    session.chatState.threadPersistentOverride = enabled;
    folio.notify(StoreMask.sessionComposer);
    await folio.guardVoid(
      () => _gw.setKvMeta('thread_persistent:$threadId', enabled ? '1' : '0'),
    );
  }

  Future<void> setDefaultPersistentMode(bool enabled) => applySettingMutation(
    EngineSettingMutation.boolValue('persistent_mode', enabled),
  );

  void setSystemBrightness(bool isDark) {
    if (prefs.systemIsDark == isDark) return;
    prefs.systemIsDark = isDark;
    if (prefs.settings.theme == 'system') {
      folio.notify(StoreMask.prefsAppearance);
    }
  }
}

/// Concrete settings controller combining core persistence, host prefs, and navigation.
class SettingsController extends SettingsControllerBase
    with SettingsHostPrefsMixin, SettingsNavigationMixin {
  SettingsController(super.folio);
}
