import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/app_appearance.dart';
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

  static const Duration settingsSaveDebounce = Duration(milliseconds: 200);
  static const Duration sidebarSaveDebounce = Duration(milliseconds: 350);

  final AppAppearance Function() _computeAppearance;

  EngineSettings settings = const EngineSettings();
  UiDisplayPrefs uiPrefs = const UiDisplayPrefs();
  EngineSettingsProjection settingsProjection =
      const EngineSettingsProjection();
  bool systemIsDark = false;

  String loadedProseFontFamily = BistreTypography.fontProse;
  String loadedMonoFontFamily = BistreTypography.fontMono;
  List<LocalFontEntry> systemFonts = const <LocalFontEntry>[];
  bool systemFontsLoaded = false, loadingSystemFonts = false;

  bool sidebarOpen = true;
  final ValueNotifier<bool> sidebarOpenNotifier = ValueNotifier<bool>(true);
  final ValueNotifier<int> panelRevision = ValueNotifier<int>(0);
  bool workbenchOpen = false;
  WorkbenchTab workbenchTab = WorkbenchTab.work;
  String studioFilesFilter = 'all';
  int studioFilesRevealVersion = 0;
  SidebarTab sidebarTab = SidebarTab.chat;
  final ValueNotifier<String> sidebarFilterQuery = ValueNotifier<String>('');

  bool searchPanelOpen = false, globalSearchOpen = false, settingsOpen = false;
  bool settingsOpenedExplicitly = false;
  SettingsTab settingsTab = SettingsTab.providers;
  String? activeProjectWorkspaceId;
  bool projectEditorOpen = false, assistantEditorOpen = false;
  bool Function()? projectEditorCloseGuard, assistantEditorCloseGuard;

  void openInlineEditor({required bool project}) {
    projectEditorOpen = project;
    assistantEditorOpen = !project;
  }

  bool dismissInlineEditor({required bool project, bool respectGuard = false}) {
    if (!(project ? projectEditorOpen : assistantEditorOpen)) return false;
    final guard = project ? projectEditorCloseGuard : assistantEditorCloseGuard;
    if (respectGuard && guard?.call() == true) return false;
    project ? projectEditorOpen = false : assistantEditorOpen = false;
    return true;
  }

  bool commandPaletteOpen = false, tabSwitcherOpen = false;
  bool pinnedPanelOpen = false, sessionTreeOpen = false;
  bool sessionTreePromptsOnly = false, rewindMenuOpen = false;
  bool splitViewOpen = false;
  String? rewindCheckpointId, splitSecondaryThreadId;
  SplitDiffTarget? splitDiffTarget;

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
    commandPaletteOpen = projectEditorOpen = assistantEditorOpen = false;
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

  bool get studioPaneOpen => workbenchOpen && workbenchTab != WorkbenchTab.chat;
  bool get inspectorOpen => workbenchOpen && workbenchTab == WorkbenchTab.chat;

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

  int settingsSeq = 0;
  Timer? settingsSaveTimer;
  EngineSettings? pendingQuietSettings;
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

  void applyUiPrefsJson(String? raw, void Function(Object error) onError) {
    if (tryDecodeJsonMap(raw, onError) case final m?) {
      uiPrefs = UiDisplayPrefs.fromJson(m);
    }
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
    settingsSaveTimer?.cancel();
    sidebarOpenNotifier.dispose();
    panelRevision.dispose();
    sidebarFilterQuery.dispose();
    toast.dispose();
    if (_appearanceCreated) appearance.dispose();
    super.dispose();
  }
}
