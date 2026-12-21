import 'dart:async';
import 'dart:convert';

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
  bool systemIsDark = false;

  String loadedProseFontFamily = BistreTypography.fontProse;
  String loadedMonoFontFamily = BistreTypography.fontMono;
  List<LocalFontEntry> systemFonts = const <LocalFontEntry>[];
  bool systemFontsLoaded = false;
  bool loadingSystemFonts = false;

  bool sidebarOpen = true;
  final ValueNotifier<bool> sidebarOpenNotifier = ValueNotifier<bool>(true);
  bool inspectorOpen = false;
  bool studioPaneOpen = false;
  SidebarTab sidebarTab = SidebarTab.chat;
  final ValueNotifier<String> sidebarFilterQuery = ValueNotifier<String>('');

  bool searchPanelOpen = false;
  bool settingsOpen = false;
  bool settingsOpenedExplicitly = false;
  SettingsTab settingsTab = SettingsTab.providers;
  bool projectEditorOpen = false;
  bool assistantEditorOpen = false;
  bool Function()? projectEditorCloseGuard;
  bool Function()? assistantEditorCloseGuard;

  void openInlineEditor({required bool project}) {
    projectEditorOpen = project;
    assistantEditorOpen = !project;
  }

  bool dismissInlineEditor({required bool project, bool respectGuard = false}) {
    final open = project ? projectEditorOpen : assistantEditorOpen;
    if (!open) return false;
    final guard = project ? projectEditorCloseGuard : assistantEditorCloseGuard;
    if (respectGuard && guard?.call() == true) return false;
    if (project) {
      projectEditorOpen = false;
    } else {
      assistantEditorOpen = false;
    }
    return true;
  }

  bool commandPaletteOpen = false;
  bool tabSwitcherOpen = false;
  bool pinnedPanelOpen = false;
  bool sessionTreeOpen = false;
  bool sessionTreePromptsOnly = false;
  bool splitViewOpen = false;
  String? splitSecondaryThreadId;

  String profileAvatarPath = '';
  String? highlightedSettingKey;
  String? pendingSettingsSectionKey;
  String? pendingSettingsAnchorKey;
  String? pendingSettingsDisclosureId;
  int settingsNavigationSeq = 0;

  void openSettingsState({
    required SettingsTab? tab,
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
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
    commandPaletteOpen = false;
    projectEditorOpen = false;
    assistantEditorOpen = false;
    settingsOpenedExplicitly = tab != null;
    settingsTab = tab ?? SettingsTab.providers;
    settingsOpen = true;
  }

  void setSettingsTarget({
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
  }) {
    final resolved = (anchorKey != null && anchorKey.isNotEmpty)
        ? anchorKey
        : ((settingKey != null && settingKey.isNotEmpty) ? settingKey : null);
    highlightedSettingKey = resolved;
    pendingSettingsAnchorKey = resolved;
    pendingSettingsDisclosureId =
        (disclosureId != null && disclosureId.isNotEmpty) ? disclosureId : null;
    settingsNavigationSeq++;
  }

  void clearSettingsTarget({bool clearHighlight = false}) {
    if (clearHighlight) highlightedSettingKey = null;
    pendingSettingsAnchorKey = null;
    pendingSettingsDisclosureId = null;
  }

  String? lastWindowTitleKey;
  int historyMessageLimit = 0;
  MediaOptions mediaOptions = const MediaOptions();
  Set<String> disabledThinkingLevels = const <String>{};

  int settingsSeq = 0;
  Timer? settingsSaveTimer;
  EngineSettings? pendingQuietSettings;
  Future<void>? settingsSaveChain;

  late final ValueNotifier<AppAppearance> appearance =
      ValueNotifier<AppAppearance>(_computeAppearance());
  final ToastNotifier toast = ToastNotifier();

  bool _disposed = false;
  bool _appearanceCreated = false;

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

  void applyUiPrefsJson(String? raw, void Function(Object error) onError) {
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        uiPrefs = UiDisplayPrefs.fromJson(decoded);
      }
    } on FormatException catch (e) {
      onError(e);
    }
  }

  Future<void> hydrateCustomFonts() async {
    if (settings.proseFontPath.isNotEmpty) {
      final loaded = await BistreFontManager.loadFontFromFile(
        settings.proseFontPath,
        preferredFamily: settings.proseFontFamily,
      );
      loadedProseFontFamily = loaded ?? BistreTypography.fontProse;
    } else if (settings.proseFontFamily.isNotEmpty) {
      loadedProseFontFamily = settings.proseFontFamily;
    } else {
      loadedProseFontFamily = BistreTypography.fontProse;
    }

    if (settings.monoFontPath.isNotEmpty) {
      final loaded = await BistreFontManager.loadFontFromFile(
        settings.monoFontPath,
        preferredFamily: settings.monoFontFamily,
      );
      loadedMonoFontFamily = loaded ?? BistreTypography.fontMono;
    } else if (settings.monoFontFamily.isNotEmpty) {
      loadedMonoFontFamily = settings.monoFontFamily;
    } else {
      loadedMonoFontFamily = BistreTypography.fontMono;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    settingsSaveTimer?.cancel();
    sidebarOpenNotifier.dispose();
    sidebarFilterQuery.dispose();
    toast.dispose();
    if (_appearanceCreated) appearance.dispose();
    super.dispose();
  }
}
