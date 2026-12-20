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
  bool systemIsDark = false;

  String loadedProseFontFamily = BistreTypography.fontProse;
  String loadedMonoFontFamily = BistreTypography.fontMono;
  List<LocalFontEntry> systemFonts = const <LocalFontEntry>[];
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

  void notify() {
    if (_disposed) return;
    syncAppearance();
    notifyListeners();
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
