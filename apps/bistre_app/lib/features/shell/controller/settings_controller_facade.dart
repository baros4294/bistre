import 'package:flutter/foundation.dart' show Listenable;

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../platform/host_bridge.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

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
