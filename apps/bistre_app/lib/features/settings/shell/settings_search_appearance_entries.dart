import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_registry.dart';

const _u = SettingsTab.appearance;
const _md = SettingsDisclosureIds.moreDisplay;
const _desk = SettingsSearchPlatform.desktop;
const _win = SettingsSearchPlatform.windows;

/// Declarative search registry entries for the Appearance & Shortcuts settings tab.
final List<SettingsSearchEntry>
kAppearanceSearchEntries = List<SettingsSearchEntry>.unmodifiable(
  <SettingsSearchEntry>[
    ...buildSearchEntries(_u, 'appearance', const [
      ('appearance.prose_font', L10nKey.settingsAppearanceProseFont),
      ('appearance.mono_font', L10nKey.settingsAppearanceMonoFont),
      ('appearance.font_size', L10nKey.settingsAppearanceFontSize),
      ('appearance.line_spacing', L10nKey.settingsAppearanceLineSpacing),
      ('appearance.reading_width', L10nKey.settingsAppearanceReadingWidthLabel),
      ('appearance.profile_name', L10nKey.settingsProfileName),
      ('appearance.profile_avatar', L10nKey.settingsProfileAvatar),
      ('appearance.language', L10nKey.settingsLanguageHeading),
      ('appearance.theme', L10nKey.settingsAppearanceTheme),
      ('appearance.theme_presets', L10nKey.settingsAppearanceThemePresets),
      ('appearance.accent', L10nKey.settingsAppearanceAccent),
      ('appearance.layout', L10nKey.settingsAppearanceLayout),
      ('appearance.code_wrap', L10nKey.settingsAppearanceCodeWrap),
      ('appearance.show_tokens', L10nKey.settingsAppearanceShowTokens),
      ('appearance.motion', L10nKey.settingsAppearanceMotion),
      ('appearance.enter_sends', L10nKey.settingsAppearanceEnterSends),
    ]),
    ...buildSearchEntries(_u, 'more_display', const [
      ('appearance.prefs.message_nav', L10nKey.settingsPrefsMessageNav),
      ('appearance.prefs.show_model_icon', L10nKey.settingsPrefsShowModelIcon),
      ('appearance.prefs.show_model_name', L10nKey.settingsPrefsShowModelName),
      (
        'appearance.prefs.show_provider_model',
        L10nKey.settingsPrefsShowProviderModel,
      ),
      ('appearance.prefs.show_thinking', L10nKey.settingsPrefsShowThinking),
      ('appearance.prefs.show_tools', L10nKey.settingsPrefsShowTools),
      ('appearance.prefs.show_chat_dates', L10nKey.settingsPrefsShowChatDates),
      ('appearance.prefs.show_timestamps', L10nKey.settingsPrefsShowTimestamps),
      ('appearance.prefs.show_user_name', L10nKey.settingsPrefsShowUserName),
      ('appearance.prefs.show_sent_files', L10nKey.settingsPrefsShowSentFiles),
      ('appearance.prefs.render_user_md', L10nKey.settingsPrefsRenderUserMd),
      ('appearance.prefs.render_math', L10nKey.settingsPrefsRenderMath),
      ('appearance.prefs.collapse_code', L10nKey.settingsPrefsCollapseCode),
      ('appearance.prefs.syntax_theme', L10nKey.settingsPrefsSyntaxTheme),
      (
        'appearance.prefs.collapse_thinking',
        L10nKey.settingsPrefsCollapseThinking,
      ),
      (
        'appearance.prefs.confirm_regenerate',
        L10nKey.settingsPrefsConfirmRegenerate,
      ),
      ('appearance.prefs.collapse_long', L10nKey.settingsPrefsCollapseLong),
      ('appearance.prefs.follow_replies', L10nKey.settingsPrefsFollowReplies),
      (
        'appearance.prefs.new_chat_launch',
        L10nKey.settingsPrefsNewChatOnLaunch,
      ),
      (
        'appearance.prefs.new_chat_assistant',
        L10nKey.settingsPrefsNewChatOnAssistant,
      ),
      (
        'appearance.prefs.new_chat_delete',
        L10nKey.settingsPrefsNewChatAfterDelete,
      ),
      ('appearance.prefs.confirm_delete', L10nKey.settingsPrefsConfirmDelete),
    ], disclosureId: _md),
    ...buildSearchEntries(
      _u,
      'more_display',
      const [
        ('appearance.desktop.notify', L10nKey.settingsDesktopNotify),
        ('appearance.desktop.notify_sound', L10nKey.settingsDesktopNotifySound),
        ('appearance.desktop.run_startup', L10nKey.settingsDesktopRunStartup),
        ('appearance.desktop.system_tray', L10nKey.settingsDesktopSystemTray),
      ],
      disclosureId: _md,
      platform: _desk,
    ),
    ...buildSearchEntries(_u, 'shortcuts', const [
      ('appearance.shortcuts', L10nKey.settingsTabShortcuts),
    ]),
    ...buildSearchEntries(_u, 'shortcuts', const [
      ('appearance.shortcuts.quick_entry', L10nKey.shortcutsQuickEntry),
    ], platform: _win),
  ],
);
