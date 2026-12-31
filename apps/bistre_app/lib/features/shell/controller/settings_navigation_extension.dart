import 'dart:async';

import 'package:flutter/foundation.dart' show Listenable, VoidCallback;

import '../../../bridge/bistre_engine.dart';
import 'folio_controller.dart';

export 'settings_controller_facade.dart';

/// Sidebar, settings panel, modals, command palette, rewind menu, and workbench
/// navigation state mixed into [SettingsController].
mixin SettingsNavigationMixin
    on SettingsControllerBase, SettingsHostPrefsMixin {
  Listenable get sidebarList =>
      folio.stores.sidebarList(prefs.sidebarTab == SidebarTab.assistant);

  void _setBoolFlag(
    bool condition,
    void Function() update, [
    int mask = StoreMask.prefs,
  ]) {
    if (!condition) return;
    update();
    folio.notify(mask);
  }

  void _setSidebarOpen(bool nextOpen, {required bool dismissSettings}) {
    if (prefs.sidebarOpen == nextOpen) return;
    prefs.sidebarOpen = folio.sidebarOpenNotifier.value = nextOpen;
    if (session.bootState != BootState.ready) return;
    if (dismissSettings) closeSettings();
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

  void toggleSidebar() =>
      _setSidebarOpen(!prefs.sidebarOpen, dismissSettings: true);

  void dismissSidebarOverlay() =>
      _setSidebarOpen(false, dismissSettings: false);

  void _ensureAllThreadsIf(bool cond) {
    if (cond && folio.hasMoreThreads) {
      unawaited(folio.threadController.ensureAllThreadsLoaded());
    }
  }

  void setSidebarTab(SidebarTab tab) {
    _setBoolFlag(prefs.sidebarTab != tab, () => prefs.sidebarTab = tab);
    _ensureAllThreadsIf(tab == SidebarTab.pinned);
  }

  SidebarThreadScope get sidebarThreadScope => prefs.sidebarThreadScope;

  void setSidebarThreadScope(SidebarThreadScope scope) {
    _setBoolFlag(
      prefs.sidebarThreadScope != scope,
      () => prefs.sidebarThreadScope = scope,
    );
    _ensureAllThreadsIf(scope != SidebarThreadScope.active);
  }

  void setSidebarFilter(String query) {
    folio.sidebarFilterQuery.value = query;
    _ensureAllThreadsIf(query.trim().isNotEmpty);
  }

  void toggleSearchPanel() {
    prefs.searchPanelOpen = !prefs.searchPanelOpen;
    if (!prefs.searchPanelOpen) folio.search.clear();
    folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void _setGlobalSearch(bool open) => _setBoolFlag(
    prefs.globalSearchOpen != open,
    () => prefs.globalSearchOpen = open,
    StoreMask.panel,
  );
  void openGlobalSearch() => _setGlobalSearch(true);
  void closeGlobalSearch() => _setGlobalSearch(false);
  void toggleGlobalSearch() => _setGlobalSearch(!prefs.globalSearchOpen);

  String? get pendingSettingsSectionKey => prefs.pendingSettingsSectionKey;

  void clearPendingSettingsSectionKey() =>
      prefs.pendingSettingsSectionKey = null;

  void _openSettingsAndNotify(SettingsTab tab) {
    if (folio.inspectingTurnNode != null) folio.closeTurnDetails();
    if (folio.previewingAttachment != null) folio.closeAttachmentPreview();
    unawaited(
      folio.lifecycleController.ensureSecondaryPostBootMetadataLoaded(),
    );
    if (session.settingsMetricsStale) {
      unawaited(folio.threadActivationController.refreshStaleSettingsMetrics());
    }
    prefs.settingsTab = tab;
    if (tab == SettingsTab.appearance) unawaited(ensureSystemFontsLoaded());
    folio.notify(StoreMask.panel | StoreMask.settingsPanel);
  }

  void openSettings([SettingsTab? tab]) {
    prefs.openSettingsState(tab: tab, clearTarget: true);
    _openSettingsAndNotify(prefs.settingsTab);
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
    _openSettingsAndNotify(tab);
  }

  int _clearOpenSettingsMask() {
    if (!prefs.settingsOpen) return 0;
    prefs.settingsOpen = false;
    final hadDiag = session.settingsDiagnostic != null;
    session.clearSettingsDiagnostic();
    return StoreMask.panel |
        StoreMask.settingsPanel |
        (hadDiag ? StoreMask.session : 0);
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
    if (prefs.settingsTab == tab && prefs.settingsOpen) return;
    prefs.settingsTab = tab;
    if (tab == SettingsTab.appearance) unawaited(ensureSystemFontsLoaded());
    folio.notify(StoreMask.panel | StoreMask.settingsPanel);
  }

  void togglePinnedPanel() {
    prefs.pinnedPanelOpen = !prefs.pinnedPanelOpen;
    final tid = folio.activeThread?.id, ts = folio.threadStore;
    if (prefs.pinnedPanelOpen &&
        tid != null &&
        ts.pinnedNodesCache.length < ts.pinnedNodeIds.length) {
      unawaited(
        folio.threadBranchController.loadThreadKvExtras(tid, folio.threadEpoch),
      );
    }
    folio.notify(StoreMask.panel);
  }

  void closePinnedPanel() => prefs.pinnedPanelOpen ? togglePinnedPanel() : null;

  void clearHighlightedSetting() => _setBoolFlag(
    prefs.highlightedSettingKey != null,
    () => prefs.highlightedSettingKey = null,
    StoreMask.settingsPanel,
  );

  void _setCommandPalette(bool open) => _setBoolFlag(
    prefs.commandPaletteOpen != open,
    () => prefs.commandPaletteOpen = open,
    StoreMask.panel,
  );
  void toggleCommandPalette() => _setCommandPalette(!prefs.commandPaletteOpen);
  void closeCommandPalette() => _setCommandPalette(false);

  void _setShortcutsOverlay(bool open) =>
      _setBoolFlag(prefs.shortcutsOverlayOpen != open, () {
        prefs.shortcutsOverlayOpen = open;
        if (open) prefs.commandPaletteOpen = false;
      }, StoreMask.panel);
  void toggleShortcutsOverlay() =>
      _setShortcutsOverlay(!prefs.shortcutsOverlayOpen);
  void openShortcutsOverlay() => _setShortcutsOverlay(true);
  void closeShortcutsOverlay() => _setShortcutsOverlay(false);

  void closeRewindMenu() => _setBoolFlag(prefs.rewindMenuOpen, () {
    prefs.rewindMenuOpen = false;
    prefs.rewindCheckpointId = null;
  }, StoreMask.panel);

  bool get rewindMenuOpen => prefs.rewindMenuOpen;
  String? get rewindCheckpointId => prefs.rewindCheckpointId;
  String get studioFilesFilter => prefs.studioFilesFilter;

  void setStudioFilesFilter(String filter) => _setBoolFlag(
    prefs.studioFilesFilter != filter,
    () => prefs.studioFilesFilter = filter,
    StoreMask.panel,
  );

  void openStudioDiff() {
    prefs
      ..studioFilesFilter = 'edited'
      ..studioFilesRevealVersion += 1
      ..workbenchOpen = true
      ..workbenchTab = WorkbenchTab.files
      ..inspectedSubagentRun = null;
    unawaited(folio.refreshCheckpoints());
    unawaited(folio.refreshThreadSummary());
    folio.notify(StoreMask.panel);
  }

  void openRewindMenu({String? checkpointId}) {
    unawaited(folio.refreshCheckpoints());
    prefs
      ..rewindMenuOpen = true
      ..rewindCheckpointId = checkpointId
      ..commandPaletteOpen = false;
    folio.notify(StoreMask.panel);
  }

  bool get workbenchOpen => prefs.workbenchOpen;
  WorkbenchTab get workbenchTab => prefs.workbenchTab;
  EngineAgentRun? get inspectedSubagentRun => prefs.inspectedSubagentRun;

  void openSubagentDrawer(EngineAgentRun run) => _setBoolFlag(
    prefs.inspectedSubagentRun?.id != run.id ||
        prefs.workbenchOpen ||
        prefs.settingsOpen,
    () {
      prefs.inspectedSubagentRun = run;
      prefs.workbenchOpen = false;
    },
    StoreMask.panel | dismissSettingsForChatMask(),
  );

  void closeSubagentDrawer() => _setBoolFlag(
    prefs.inspectedSubagentRun != null,
    () => prefs.inspectedSubagentRun = null,
    StoreMask.panel,
  );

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

  void _finishWorkbenchTransition(bool opened) {
    if (opened) _refreshForWorkbenchTab(prefs.workbenchTab);
    folio.notify(StoreMask.panel | dismissSettingsForChatMask());
  }

  void toggleWorkbench({WorkbenchTab? tab}) =>
      _finishWorkbenchTransition(prefs.toggleWorkbenchState(tab: tab));

  void openWorkbenchTab(WorkbenchTab tab) =>
      _finishWorkbenchTransition(prefs.openWorkbenchState(tab));

  void setWorkbenchTab(WorkbenchTab tab) =>
      _setBoolFlag(prefs.workbenchTab != tab, () {
        prefs.workbenchTab = tab;
        if (prefs.workbenchOpen) _refreshForWorkbenchTab(tab);
      }, StoreMask.panel);

  void closeWorkbench() => _setBoolFlag(
    prefs.workbenchOpen,
    () => prefs.workbenchOpen = false,
    StoreMask.panel,
  );

  void openStudioPane() => openWorkbenchTab(WorkbenchTab.work);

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
        (prefs.workbenchOpen, closeWorkbench),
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
