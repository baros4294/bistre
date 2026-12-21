import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_registry.dart';

typedef _E = SettingsSearchEntry;
typedef _K = L10nKey;
const _u = SettingsTab.appearance;
const _ap = 'appearance';
const _desk = SettingsSearchPlatform.desktop;
const _win = SettingsSearchPlatform.windows;

/// Declarative search registry entries for the Appearance & Shortcuts settings tab.
const List<SettingsSearchEntry> kAppearanceSearchEntries = [
  _E(_u, _ap, 'appearance.prose_font', _K.settingsAppearanceProseFont),
  _E(_u, _ap, 'appearance.mono_font', _K.settingsAppearanceMonoFont),
  _E(_u, _ap, 'appearance.font_size', _K.settingsAppearanceFontSize),
  _E(_u, _ap, 'appearance.line_spacing', _K.settingsAppearanceLineSpacing),
  _E(
    _u,
    _ap,
    'appearance.reading_width',
    _K.settingsAppearanceReadingWidthLabel,
  ),
  _E(
    _u,
    _ap,
    'appearance.profile_name',
    _K.settingsProfileName,
    descriptionKey: _K.settingsProfileNameHint,
  ),
  _E(_u, _ap, 'appearance.profile_avatar', _K.settingsProfileAvatar),
  _E(_u, _ap, 'appearance.language', _K.settingsLanguageHeading),
  _E(_u, _ap, 'appearance.theme', _K.settingsAppearanceTheme),
  _E(_u, _ap, 'appearance.theme_presets', _K.settingsAppearanceThemePresets),
  _E(_u, _ap, 'appearance.accent', _K.settingsAppearanceAccent),
  _E(_u, _ap, 'appearance.layout', _K.settingsAppearanceLayout),
  _E(
    _u,
    _ap,
    'appearance.code_wrap',
    _K.settingsAppearanceCodeWrap,
    descriptionKey: _K.settingsAppearanceCodeWrapHint,
  ),
  _E(_u, _ap, 'appearance.show_tokens', _K.settingsAppearanceShowTokens),
  _E(_u, _ap, 'appearance.motion', _K.settingsAppearanceMotion),
  _E(
    _u,
    _ap,
    'appearance.enter_sends',
    _K.settingsAppearanceEnterSends,
    descriptionKey: _K.settingsAppearanceEnterSendsOff,
  ),
  _E.moreDisplay('appearance.prefs.message_nav', _K.settingsPrefsMessageNav),
  _E.moreDisplay(
    'appearance.prefs.show_model_icon',
    _K.settingsPrefsShowModelIcon,
  ),
  _E.moreDisplay(
    'appearance.prefs.show_model_name',
    _K.settingsPrefsShowModelName,
  ),
  _E.moreDisplay(
    'appearance.prefs.show_provider_model',
    _K.settingsPrefsShowProviderModel,
  ),
  _E.moreDisplay(
    'appearance.prefs.show_thinking',
    _K.settingsPrefsShowThinking,
  ),
  _E.moreDisplay('appearance.prefs.show_tools', _K.settingsPrefsShowTools),
  _E.moreDisplay(
    'appearance.prefs.show_chat_dates',
    _K.settingsPrefsShowChatDates,
  ),
  _E.moreDisplay(
    'appearance.prefs.show_timestamps',
    _K.settingsPrefsShowTimestamps,
  ),
  _E.moreDisplay(
    'appearance.prefs.show_user_name',
    _K.settingsPrefsShowUserName,
  ),
  _E.moreDisplay(
    'appearance.prefs.show_sent_files',
    _K.settingsPrefsShowSentFiles,
  ),
  _E.moreDisplay(
    'appearance.prefs.render_user_md',
    _K.settingsPrefsRenderUserMd,
  ),
  _E.moreDisplay('appearance.prefs.render_math', _K.settingsPrefsRenderMath),
  _E.moreDisplay(
    'appearance.prefs.collapse_code',
    _K.settingsPrefsCollapseCode,
  ),
  _E.moreDisplay('appearance.prefs.syntax_theme', _K.settingsPrefsSyntaxTheme),
  _E.moreDisplay(
    'appearance.prefs.collapse_thinking',
    _K.settingsPrefsCollapseThinking,
  ),
  _E.moreDisplay(
    'appearance.prefs.confirm_regenerate',
    _K.settingsPrefsConfirmRegenerate,
  ),
  _E.moreDisplay(
    'appearance.prefs.collapse_long',
    _K.settingsPrefsCollapseLong,
  ),
  _E.moreDisplay(
    'appearance.prefs.follow_replies',
    _K.settingsPrefsFollowReplies,
  ),
  _E.moreDisplay(
    'appearance.prefs.new_chat_launch',
    _K.settingsPrefsNewChatOnLaunch,
  ),
  _E.moreDisplay(
    'appearance.prefs.new_chat_assistant',
    _K.settingsPrefsNewChatOnAssistant,
  ),
  _E.moreDisplay(
    'appearance.prefs.new_chat_delete',
    _K.settingsPrefsNewChatAfterDelete,
  ),
  _E.moreDisplay(
    'appearance.prefs.confirm_delete',
    _K.settingsPrefsConfirmDelete,
  ),
  _E.moreDisplay(
    'appearance.desktop.notify',
    _K.settingsDesktopNotify,
    platform: _desk,
  ),
  _E.moreDisplay(
    'appearance.desktop.notify_sound',
    _K.settingsDesktopNotifySound,
    platform: _desk,
  ),
  _E.moreDisplay(
    'appearance.desktop.run_startup',
    _K.settingsDesktopRunStartup,
    platform: _desk,
  ),
  _E.moreDisplay(
    'appearance.desktop.system_tray',
    _K.settingsDesktopSystemTray,
    platform: _desk,
  ),
  _E(_u, 'shortcuts', 'appearance.shortcuts', _K.settingsTabShortcuts),
  _E(
    _u,
    'shortcuts',
    'appearance.shortcuts.quick_entry',
    _K.shortcutsQuickEntry,
    descriptionKey: _K.shortcutsQuickEntryHint,
    platform: _win,
  ),
];
