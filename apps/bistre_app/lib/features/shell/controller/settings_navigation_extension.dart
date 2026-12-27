import 'dart:async';

import 'package:flutter/foundation.dart' show Listenable, VoidCallback;

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Sidebar, settings panel, modals, command palette, rewind menu, and workbench
/// navigation state mixed into [SettingsController].
mixin SettingsNavigationMixin
    on SettingsControllerBase, SettingsHostPrefsMixin {
  Listenable get sidebarList =>
      folio.stores.sidebarList(prefs.sidebarTab == SidebarTab.assistant);

  void _setBoolFlag(bool current, void Function() update) {
    if (!current) return;
    update();
    folio.notify(StoreMask.prefs);
  }

  void toggleSidebar() {
    final nextOpen = !prefs.sidebarOpen;
    prefs.sidebarOpen = folio.sidebarOpenNotifier.value = nextOpen;
    if (session.bootState != BootState.ready) return;
    closeSettings();
    unawaited(
      applySettingMutation(
        EngineSettingMutation.boolValue('sidebar_open', nextOpen),
        quiet: true,
        notifyUi: false,
      ).then((ok) {
        if (!ok && !session.disposed) {
          prefs.sidebarOpen = folio.sidebarOpenNotifier.value =
              prefs.settings.sidebarOpen;
        }
      }),
    );
  }

  void setSidebarTab(SidebarTab tab) {
    _setBoolFlag(prefs.sidebarTab != tab, () => prefs.sidebarTab = tab);
    if (tab == SidebarTab.pinned && folio.hasMoreThreads) {
      unawaited(folio.threadController.ensureAllThreadsLoaded());
    }
  }

  SidebarThreadScope get sidebarThreadScope => prefs.sidebarThreadScope;

  void setSidebarThreadScope(SidebarThreadScope scope) {
    _setBoolFlag(
      prefs.sidebarThreadScope != scope,
      () => prefs.sidebarThreadScope = scope,
    );
    if (scope != SidebarThreadScope.active && folio.hasMoreThreads) {
      unawaited(folio.threadController.ensureAllThreadsLoaded());
    }
  }

  void setSidebarFilter(String query) {
    folio.sidebarFilterQuery.value = query;
    if (query.trim().isNotEmpty && folio.hasMoreThreads) {
      unawaited(folio.threadController.ensureAllThreadsLoaded());
    }
  }

  void toggleSearchPanel() {
    prefs.searchPanelOpen = !prefs.searchPanelOpen;
    if (!prefs.searchPanelOpen) folio.search.clear();
    folio.notify(StoreMask.prefs | dismissSettingsForChatMask());
  }

  void _setGlobalSearch(bool open) => _setBoolFlag(
    prefs.globalSearchOpen != open,
    () => prefs.globalSearchOpen = open,
  );
  void openGlobalSearch() => _setGlobalSearch(true);
  void closeGlobalSearch() => _setGlobalSearch(false);
  void toggleGlobalSearch() => _setGlobalSearch(!prefs.globalSearchOpen);

  String? get pendingSettingsSectionKey => prefs.pendingSettingsSectionKey;

  void clearPendingSettingsSectionKey() =>
      prefs.pendingSettingsSectionKey = null;

  void openSettings([SettingsTab? tab]) {
    prefs.openSettingsState(tab: tab, clearTarget: true);
    unawaited(
      folio.lifecycleController.ensureSecondaryPostBootMetadataLoaded(),
    );
    setSettingsTab(prefs.settingsTab);
  }

  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
  }) {
    prefs.openSettingsState(
      tab: tab,
      sectionKey: sectionKey,
      anchorKey: anchorKey,
      disclosureId: disclosureId,
      settingKey: settingKey,
      providerId: providerId,
    );
    unawaited(
      folio.lifecycleController.ensureSecondaryPostBootMetadataLoaded(),
    );
    setSettingsTab(tab);
  }

  int _clearOpenSettingsMask() {
    if (!prefs.settingsOpen) return 0;
    prefs.settingsOpen = false;
    final hadDiag = session.settingsDiagnostic != null;
    session.clearSettingsDiagnostic();
    return StoreMask.panel | (hadDiag ? StoreMask.session : 0);
  }

  /// Clears open Settings state during chat-surface navigation once booted,
  /// returning the notification mask to merge or `0` when already closed/pre-boot.
  int dismissSettingsForChatMask() =>
      session.bootState == BootState.ready ? _clearOpenSettingsMask() : 0;

  void closeSettings() {
    final mask = _clearOpenSettingsMask();
    if (mask != 0) folio.notify(mask);
  }

  void setSettingsTab(SettingsTab tab) {
    prefs.settingsTab = tab;
    if (tab == SettingsTab.appearance) unawaited(ensureSystemFontsLoaded());
    folio.notify(StoreMask.panel);
  }

  void togglePinnedPanel() {
    prefs.pinnedPanelOpen = !prefs.pinnedPanelOpen;
    if (prefs.pinnedPanelOpen) {
      final tid = folio.activeThread?.id;
      if (tid != null &&
          folio.threadStore.pinnedNodeIds.isNotEmpty &&
          folio.threadStore.pinnedNodesCache.length <
              folio.threadStore.pinnedNodeIds.length) {
        unawaited(
          folio.threadBranchController.loadThreadKvExtras(
            tid,
            folio.threadEpoch,
          ),
        );
      }
    }
    folio.notify(StoreMask.prefs);
  }

  void closePinnedPanel() => prefs.pinnedPanelOpen ? togglePinnedPanel() : null;

  void clearHighlightedSetting() {
    if (prefs.highlightedSettingKey == null) return;
    prefs.highlightedSettingKey = null;
    folio.notify(StoreMask.prefs);
  }

  void toggleCommandPalette() {
    prefs.commandPaletteOpen = !prefs.commandPaletteOpen;
    folio.notify(StoreMask.prefs);
  }

  void closeCommandPalette() => _setBoolFlag(
    prefs.commandPaletteOpen,
    () => prefs.commandPaletteOpen = false,
  );

  void toggleShortcutsOverlay() {
    prefs.shortcutsOverlayOpen = !prefs.shortcutsOverlayOpen;
    if (prefs.shortcutsOverlayOpen) prefs.commandPaletteOpen = false;
    folio.notify(StoreMask.prefs);
  }

  void openShortcutsOverlay() {
    if (prefs.shortcutsOverlayOpen) return;
    prefs.shortcutsOverlayOpen = true;
    prefs.commandPaletteOpen = false;
    folio.notify(StoreMask.prefs);
  }

  void closeShortcutsOverlay() => _setBoolFlag(
    prefs.shortcutsOverlayOpen,
    () => prefs.shortcutsOverlayOpen = false,
  );

  void closeRewindMenu() => _setBoolFlag(prefs.rewindMenuOpen, () {
    prefs.rewindMenuOpen = false;
    prefs.rewindCheckpointId = null;
  });

  bool get rewindMenuOpen => prefs.rewindMenuOpen;
  String? get rewindCheckpointId => prefs.rewindCheckpointId;
  String get studioFilesFilter => prefs.studioFilesFilter;
  int get studioFilesRevealVersion => prefs.studioFilesRevealVersion;

  void setStudioFilesFilter(String filter) {
    if (prefs.studioFilesFilter == filter) return;
    prefs.studioFilesFilter = filter;
    folio.notify(StoreMask.prefs);
  }

  void openStudioDiff() {
    prefs.studioFilesFilter = 'edited';
    prefs.studioFilesRevealVersion++;
    unawaited(folio.refreshCheckpoints());
    prefs.workbenchOpen = true;
    prefs.workbenchTab = WorkbenchTab.files;
    prefs.inspectedSubagentRun = null;
    unawaited(folio.refreshThreadSummary());
    folio.notify(StoreMask.prefs);
  }

  void openRewindMenu({String? checkpointId}) {
    unawaited(folio.refreshCheckpoints());
    prefs.rewindMenuOpen = true;
    prefs.rewindCheckpointId = checkpointId;
    prefs.commandPaletteOpen = false;
    folio.notify(StoreMask.prefs);
  }

  // --- Workbench ---

  bool get workbenchOpen => prefs.workbenchOpen;
  WorkbenchTab get workbenchTab => prefs.workbenchTab;
  bool get studioPaneOpen => prefs.studioPaneOpen;
  EngineAgentRun? get inspectedSubagentRun => prefs.inspectedSubagentRun;

  void openSubagentDrawer(EngineAgentRun run) {
    prefs.inspectedSubagentRun = run;
    prefs.workbenchOpen = false;
    folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void closeSubagentDrawer() {
    if (prefs.inspectedSubagentRun == null) return;
    prefs.inspectedSubagentRun = null;
    folio.notify(StoreMask.panel);
  }

  void _refreshForWorkbenchTab(WorkbenchTab tab) {
    if (tab == WorkbenchTab.work) {
      unawaited(folio.agentRunController.refreshRunsAndPower());
    }
    if (tab == WorkbenchTab.files) {
      unawaited(folio.refreshChatFiles());
      unawaited(folio.refreshCheckpoints());
    }
    unawaited(folio.refreshThreadSummary());
  }

  void toggleWorkbench({WorkbenchTab? tab}) {
    if (prefs.toggleWorkbenchState(tab: tab)) {
      _refreshForWorkbenchTab(prefs.workbenchTab);
    }
    folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void openWorkbenchTab(WorkbenchTab tab) {
    if (prefs.openWorkbenchState(tab)) _refreshForWorkbenchTab(tab);
    folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void setWorkbenchTab(WorkbenchTab tab) {
    if (prefs.workbenchTab == tab) return;
    prefs.workbenchTab = tab;
    if (prefs.workbenchOpen) _refreshForWorkbenchTab(tab);
    folio.notify(StoreMask.panel);
  }

  void closeWorkbench() {
    if (!prefs.workbenchOpen) return;
    prefs.workbenchOpen = false;
    folio.notify(StoreMask.panel);
  }

  void openStudioPane() => openWorkbenchTab(WorkbenchTab.work);
  void toggleStudioPane() => toggleWorkbench(tab: WorkbenchTab.work);

  // --- Modal Dismissal ---

  bool dismissActiveModal({bool includeWorkspace = false}) {
    for (final (open, dismiss) in <(bool, VoidCallback)>[
      (media.previewingAttachment != null, folio.closeAttachmentPreview),
      (media.inspectingTurnNode != null, folio.closeTurnDetails),
      (prefs.pinnedPanelOpen, closePinnedPanel),
      (prefs.rewindMenuOpen, closeRewindMenu),
      (prefs.globalSearchOpen, closeGlobalSearch),
      (prefs.shortcutsOverlayOpen, closeShortcutsOverlay),
      (prefs.commandPaletteOpen, closeCommandPalette),
      if (includeWorkspace) ...[
        (prefs.settingsOpen, closeSettings),
        (
          threadStore.quotedExcerpt != null,
          folio.composerDraftController.clearQuote,
        ),
        (prefs.searchPanelOpen, toggleSearchPanel),
        (prefs.inspectedSubagentRun != null, closeSubagentDrawer),
        (
          prefs.workbenchOpen,
          () {
            prefs.workbenchOpen = false;
            folio.notify(StoreMask.panel);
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
}

/// Forwarding mixin on [FolioControllerBase] delegating settings and navigation
/// to [SettingsController].
mixin SettingsControllerFacade on FolioControllerBase {
  SettingsController get _settings =>
      (this as FolioController).settingsController;

  EngineSettingsProjection get settingsProjection =>
      _settings.settingsProjection;
  Future<void> refreshSettingsProjection() =>
      _settings.refreshSettingsProjection();
  void previewCustomAccentHex(String hex) =>
      _settings.previewCustomAccentHex(hex);
  void previewCustomThemeOverrides(BistreCustomThemeOverrides next) =>
      _settings.previewCustomThemeOverrides(next);
  Future<void> rehydrateAfterDatabaseRestore() =>
      _settings.rehydrateAfterDatabaseRestore();
  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) => _settings.exportSettingsToFile(filePath, notifySuccess: notifySuccess);
  Future<bool> importSettingsFromFile(String filePath) =>
      _settings.importSettingsFromFile(filePath);
  Future<bool> importSettingsJson(String raw, {bool allowLoosening = false}) =>
      _settings.importSettingsJson(raw, allowLoosening: allowLoosening);
  Future<bool> resetUserSettings() => _settings.resetUserSettings();
  int get historyMessageLimit => _settings.historyMessageLimit;
  String get messageNavVisibility => _settings.messageNavVisibility;
  Future<void> setHistoryMessageLimit(int limit) =>
      _settings.setHistoryMessageLimit(limit);
  Future<void> setMediaOptions(MediaOptions next) =>
      _settings.setMediaOptions(next);
  Future<void> toggleDisabledThinkingLevel(String levelKey) =>
      _settings.toggleDisabledThinkingLevel(levelKey);
  Future<void> setReasoningEffort(String effort) =>
      _settings.setReasoningEffort(effort);
  Future<void> setTermuxBridgeEnabled(bool enabled) =>
      _settings.setTermuxBridgeEnabled(enabled);
  Future<void> setProfileAvatarPath(String path) =>
      _settings.setProfileAvatarPath(path);
  bool get isPersistentMode => _settings.isPersistentMode;
  Future<void> setThreadPersistentMode(bool enabled) =>
      _settings.setThreadPersistentMode(enabled);
  Future<void> setDefaultPersistentMode(bool enabled) =>
      _settings.setDefaultPersistentMode(enabled);
  void setSystemBrightness(bool isDark) =>
      _settings.setSystemBrightness(isDark);
  Future<void> ensureSystemFontsLoaded() => _settings.ensureSystemFontsLoaded();
  Future<bool> applyLocalProseFont({
    required String familyLabel,
    required String filePath,
  }) => _settings.applyLocalProseFont(
    familyLabel: familyLabel,
    filePath: filePath,
  );
  Future<bool> applyLocalMonoFont({
    required String familyLabel,
    required String filePath,
  }) => _settings.applyLocalMonoFont(
    familyLabel: familyLabel,
    filePath: filePath,
  );
  Future<void> resetProseFont() => _settings.resetProseFont();
  Future<void> resetMonoFont() => _settings.resetMonoFont();
  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) => _settings.persistWindowBounds(bounds, immediate: immediate);
  Map<String, String> get shortcutBindings => _settings.shortcutBindings;
  String shortcutFor(String actionId) => _settings.shortcutFor(actionId);
  Future<void> setShortcutBinding(String actionId, String combo) =>
      _settings.setShortcutBinding(actionId, combo);
  Future<void> resetShortcuts() => _settings.resetShortcuts();
  String effectiveWindowTitle({
    required String appTitle,
    String? defaultThreadTitle,
  }) => _settings.effectiveWindowTitle(
    appTitle: appTitle,
    defaultThreadTitle: defaultThreadTitle,
  );
  void syncPrivacyWindowTitle({required String appTitle}) =>
      _settings.syncPrivacyWindowTitle(appTitle: appTitle);
  Listenable get sidebarList => _settings.sidebarList;
  void toggleSidebar() => _settings.toggleSidebar();
  void setSidebarTab(SidebarTab tab) => _settings.setSidebarTab(tab);
  SidebarThreadScope get sidebarThreadScope => _settings.sidebarThreadScope;
  void setSidebarThreadScope(SidebarThreadScope scope) =>
      _settings.setSidebarThreadScope(scope);
  void setSidebarFilter(String query) => _settings.setSidebarFilter(query);
  void toggleSearchPanel() => _settings.toggleSearchPanel();
  void openGlobalSearch() => _settings.openGlobalSearch();
  void closeGlobalSearch() => _settings.closeGlobalSearch();
  void toggleGlobalSearch() => _settings.toggleGlobalSearch();
  String? get pendingSettingsSectionKey => _settings.pendingSettingsSectionKey;
  void clearPendingSettingsSectionKey() =>
      _settings.clearPendingSettingsSectionKey();
  void setSettingsTab(SettingsTab tab) => _settings.setSettingsTab(tab);
  void openSettings([SettingsTab? tab]) => _settings.openSettings(tab);
  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
  }) => _settings.openSettingsAt(
    tab,
    sectionKey: sectionKey,
    anchorKey: anchorKey,
    disclosureId: disclosureId,
    settingKey: settingKey,
    providerId: providerId,
  );
  void closeSettings() => _settings.closeSettings();
  Future<void> persistCurrentWindowBounds() =>
      _settings.persistCurrentWindowBounds();
  void togglePinnedPanel() => _settings.togglePinnedPanel();
  void clearHighlightedSetting() => _settings.clearHighlightedSetting();
  void toggleCommandPalette() => _settings.toggleCommandPalette();
  void closeCommandPalette() => _settings.closeCommandPalette();
  void toggleShortcutsOverlay() => _settings.toggleShortcutsOverlay();
  void openShortcutsOverlay() => _settings.openShortcutsOverlay();
  void closeShortcutsOverlay() => _settings.closeShortcutsOverlay();
  void closeRewindMenu() => _settings.closeRewindMenu();
  bool get rewindMenuOpen => _settings.rewindMenuOpen;
  String? get rewindCheckpointId => _settings.rewindCheckpointId;
  String get studioFilesFilter => _settings.studioFilesFilter;
  int get studioFilesRevealVersion => _settings.studioFilesRevealVersion;
  void setStudioFilesFilter(String filter) =>
      _settings.setStudioFilesFilter(filter);
  void openStudioDiff() => _settings.openStudioDiff();
  void openRewindMenu({String? checkpointId}) =>
      _settings.openRewindMenu(checkpointId: checkpointId);
  bool get workbenchOpen => _settings.workbenchOpen;
  WorkbenchTab get workbenchTab => _settings.workbenchTab;
  bool get studioPaneOpen => _settings.studioPaneOpen;
  EngineAgentRun? get inspectedSubagentRun => _settings.inspectedSubagentRun;
  void openSubagentDrawer(EngineAgentRun run) =>
      _settings.openSubagentDrawer(run);
  void closeSubagentDrawer() => _settings.closeSubagentDrawer();
  void toggleWorkbench({WorkbenchTab? tab}) =>
      _settings.toggleWorkbench(tab: tab);
  void openWorkbenchTab(WorkbenchTab tab) => _settings.openWorkbenchTab(tab);
  void setWorkbenchTab(WorkbenchTab tab) => _settings.setWorkbenchTab(tab);
  void closeWorkbench() => _settings.closeWorkbench();
  void openStudioPane() => _settings.openStudioPane();
  void toggleStudioPane() => _settings.toggleStudioPane();
  bool dismissActiveModal({bool includeWorkspace = false}) =>
      _settings.dismissActiveModal(includeWorkspace: includeWorkspace);
  void handleEscape() => _settings.handleEscape();
}
