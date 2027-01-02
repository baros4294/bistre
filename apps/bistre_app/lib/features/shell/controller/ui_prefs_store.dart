import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/bistre_root_app_shell.dart' show AppAppearance;
import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../platform/font_manager.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller_models.dart';
import 'ui_display_prefs.dart';

/// Standalone store for user settings, UI display preferences, typography/fonts,
/// shell panel/overlay visibility, narrow UI notifiers, and toast feedback.
class UiPrefsStore extends ChangeNotifier {
  UiPrefsStore({required AppAppearance Function() computeAppearance})
    : _computeAppearance = computeAppearance;

  final AppAppearance Function() _computeAppearance;

  EngineSettingsProjection settingsProjection =
      const EngineSettingsProjection();

  EngineSettings get settings => settingsProjection.settings;
  set settings(EngineSettings value) =>
      settingsProjection = settingsProjection.copyWith(settings: value);

  UiDisplayPrefs get uiPrefs => settingsProjection.uiPrefs;
  set uiPrefs(UiDisplayPrefs value) =>
      settingsProjection = settingsProjection.copyWith(uiPrefs: value);

  bool systemIsDark = false;

  String loadedProseFontFamily = BistreTypography.fontProse;
  String loadedMonoFontFamily = BistreTypography.fontMono;
  List<LocalFontEntry> systemFonts = const <LocalFontEntry>[];
  bool systemFontsLoaded = false, loadingSystemFonts = false;

  bool sidebarOpen = true;
  final ValueNotifier<bool> sidebarOpenNotifier = ValueNotifier<bool>(true);
  final ValueNotifier<int> panelRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> settingsRevision = ValueNotifier<int>(0);
  bool workbenchOpen = false;
  WorkbenchTab workbenchTab = WorkbenchTab.work;
  String studioFilesFilter = 'all';
  int studioFilesRevealVersion = 0;
  final ValueNotifier<SidebarTab> sidebarTabNotifier =
      ValueNotifier<SidebarTab>(SidebarTab.chat);
  final ValueNotifier<SidebarThreadScope> sidebarThreadScopeNotifier =
      ValueNotifier<SidebarThreadScope>(SidebarThreadScope.active);
  final ValueNotifier<String> sidebarFilterQuery = ValueNotifier<String>('');

  SidebarTab get sidebarTab => sidebarTabNotifier.value;
  set sidebarTab(SidebarTab value) => sidebarTabNotifier.value = value;

  SidebarThreadScope get sidebarThreadScope => sidebarThreadScopeNotifier.value;
  set sidebarThreadScope(SidebarThreadScope value) =>
      sidebarThreadScopeNotifier.value = value;

  bool searchPanelOpen = false, globalSearchOpen = false, settingsOpen = false;
  bool settingsOpenedExplicitly = false;
  final ValueNotifier<SettingsTab> settingsTabNotifier =
      ValueNotifier<SettingsTab>(SettingsTab.providers);

  SettingsTab get settingsTab => settingsTabNotifier.value;
  set settingsTab(SettingsTab value) => settingsTabNotifier.value = value;

  bool commandPaletteOpen = false;
  bool shortcutsOverlayOpen = false;
  bool pinnedPanelOpen = false, rewindMenuOpen = false;
  String? rewindCheckpointId;

  String profileAvatarPath = '';
  String? highlightedSettingKey, pendingSettingsSectionKey;
  String? pendingSettingsAnchorKey, pendingSettingsDisclosureId;
  String? pendingSettingsProviderId;
  int settingsNavigationSeq = 0;

  void openSettingsState({
    required SettingsTab? tab,
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
    bool clearTarget = false,
  }) {
    if (clearTarget) {
      clearSettingsTarget(clearHighlight: true);
    } else {
      setSettingsTarget(
        anchorKey: anchorKey,
        disclosureId: disclosureId,
        settingKey: settingKey,
      );
    }
    pendingSettingsSectionKey = sectionKey;
    pendingSettingsProviderId =
        !clearTarget && providerId != null && providerId.isNotEmpty
        ? providerId
        : null;
    commandPaletteOpen = false;
    shortcutsOverlayOpen = false;
    globalSearchOpen = false;
    pinnedPanelOpen = false;
    rewindMenuOpen = false;
    rewindCheckpointId = null;
    settingsOpenedExplicitly = tab != null;
    settingsTab = tab ?? SettingsTab.providers;
    settingsOpen = true;
  }

  static String? _nonEmpty(String? s) => s != null && s.isNotEmpty ? s : null;

  void setSettingsTarget({
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
  }) {
    highlightedSettingKey = pendingSettingsAnchorKey =
        _nonEmpty(anchorKey) ?? _nonEmpty(settingKey);
    pendingSettingsDisclosureId = _nonEmpty(disclosureId);
    settingsNavigationSeq++;
  }

  void clearSettingsTarget({bool clearHighlight = false}) {
    if (clearHighlight) highlightedSettingKey = null;
    pendingSettingsAnchorKey = pendingSettingsDisclosureId =
        pendingSettingsProviderId = null;
  }

  String? lastWindowTitleKey;
  int historyMessageLimit = 0;

  bool toggleWorkbenchState({WorkbenchTab? tab}) {
    if (tab == null) {
      workbenchOpen = !workbenchOpen;
    } else if (workbenchOpen && workbenchTab == tab) {
      workbenchOpen = false;
    } else {
      workbenchOpen = true;
      workbenchTab = tab;
    }
    return workbenchOpen;
  }

  bool openWorkbenchState(WorkbenchTab tab) {
    final changed = !workbenchOpen || workbenchTab != tab;
    workbenchOpen = true;
    workbenchTab = tab;
    return changed;
  }

  MediaOptions mediaOptions = const MediaOptions();
  Set<String> disabledThinkingLevels = const <String>{};

  int settingsReplaceEpoch = 0;
  Future<void>? settingsSaveChain;

  late final ValueNotifier<AppAppearance> appearance =
      ValueNotifier<AppAppearance>(_computeAppearance());
  final ToastNotifier toast = ToastNotifier();

  bool _disposed = false, _appearanceCreated = false;

  ValueNotifier<AppAppearance> get appearanceNotifier {
    _appearanceCreated = true;
    return appearance;
  }

  void syncAppearance() {
    if (_disposed || !_appearanceCreated) return;
    appearance.value = _computeAppearance();
  }

  void notify({bool syncAppearance = true}) {
    if (_disposed) return;
    if (syncAppearance) this.syncAppearance();
    notifyListeners();
  }

  void notifyPanel() {
    if (_disposed) return;
    panelRevision.value++;
  }

  void notifySettingsPanel() {
    if (_disposed) return;
    settingsRevision.value++;
  }

  Future<void> hydrateCustomFonts() async {
    Future<String> resolve(String path, String family, String fallback) async {
      if (path.isNotEmpty) {
        return (await BistreFontManager.loadFontFromFile(
              path,
              preferredFamily: family,
            )) ??
            fallback;
      }
      return family.isNotEmpty ? family : fallback;
    }

    loadedProseFontFamily = await resolve(
      settings.proseFontPath,
      settings.proseFontFamily,
      BistreTypography.fontProse,
    );
    loadedMonoFontFamily = await resolve(
      settings.monoFontPath,
      settings.monoFontFamily,
      BistreTypography.fontMono,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    sidebarOpenNotifier.dispose();
    sidebarTabNotifier.dispose();
    sidebarThreadScopeNotifier.dispose();
    settingsTabNotifier.dispose();
    panelRevision.dispose();
    settingsRevision.dispose();
    sidebarFilterQuery.dispose();
    toast.dispose();
    if (_appearanceCreated) appearance.dispose();
    super.dispose();
  }
}
