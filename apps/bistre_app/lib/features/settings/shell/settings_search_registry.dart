import 'dart:io';

import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Maximum number of matched settings shown per tab before the inline expander.
const int kSettingsSearchCollapsedLimit = 3;

/// Disclosure group identifiers auto-expanded when navigating to a hidden setting.
abstract final class SettingsDisclosureIds {
  static const String moreDisplay = 'more_display';
  static const String mcpRegistry = 'mcp_registry';
  static const String diagnosticLog = 'diagnostic_log';
}

/// Platform visibility filter for a searchable settings control.
enum SettingsSearchPlatform {
  all,
  desktop,
  desktopNonWayland,
  windows,
  android;

  bool get isVisibleOnCurrentPlatform => switch (this) {
    SettingsSearchPlatform.all => true,
    SettingsSearchPlatform.desktop => Platform.isWindows || Platform.isLinux,
    SettingsSearchPlatform.desktopNonWayland =>
      !BistrePowerGuardHost.isAndroid &&
          !(Platform.isLinux &&
              (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty),
    SettingsSearchPlatform.windows => Platform.isWindows,
    SettingsSearchPlatform.android => BistrePowerGuardHost.isAndroid,
  };
}

/// Declarative descriptor for a single searchable control in Settings.
class SettingsSearchEntry {
  const SettingsSearchEntry(
    this.tab,
    this.sectionKey,
    this.anchorKey,
    this.labelKey, {
    this.descriptionKey,
    this.disclosureId,
    this.platform = SettingsSearchPlatform.all,
  });

  final SettingsTab tab;
  final String sectionKey, anchorKey;
  final L10nKey labelKey;
  final L10nKey? descriptionKey;
  final String? disclosureId;
  final SettingsSearchPlatform platform;
}

const Map<String, L10nKey> _kDescriptions = {
  'providers.default_provider': L10nKey.settingsDefaultModelsGlobalHint,
  'providers.thinking_levels': L10nKey.settingsDefaultModelsThinkingLevelsHint,
  'providers.history_limit': L10nKey.settingsHistoryLimitHint,
  'providers.stt': L10nKey.settingsDefaultModelsSttHint,
  'assistants.greeting': L10nKey.settingsAssistantsGreetingHint,
  'assistants.custom_tools': L10nKey.settingsAssistantToolsCustomHint,
  'projects.folder': L10nKey.settingsProjectsFolderHint,
  'projects.instructions': L10nKey.settingsProjectsInstructionsHint,
  'appearance.profile_name': L10nKey.settingsProfileNameHint,
  'appearance.code_wrap': L10nKey.settingsAppearanceCodeWrapHint,
  'appearance.enter_sends': L10nKey.settingsAppearanceEnterSendsOff,
  'appearance.shortcuts.quick_entry': L10nKey.shortcutsQuickEntryHint,
  'trust.prices_auto_refresh': L10nKey.settingsPricesAutoRefreshHint,
  'trust.stateless': L10nKey.settingsTrustStatelessHint,
  'trust.mask_titles': L10nKey.settingsTrustMaskTitlesHint,
  'agent.persistent_mode': L10nKey.settingsAgentPersistentModeHint,
  'agent.keep_awake': L10nKey.settingsSleepSectionSubtitle,
  'agent.windows_battery': L10nKey.settingsSleepWindowsBatteryDesc,
  'agent.computer_use': L10nKey.settingsAgentComputerUseHint,
  'agent.phone_use': L10nKey.settingsAgentPhoneUseHint,
  'agent.android_keep_ready': L10nKey.settingsSleepAndroidKeepReadyDesc,
  'agent.app_skills': L10nKey.skillsAppHint,
  'updates.current_version': L10nKey.settingsOtaSectionSubtitle,
  'updates.feed_url': L10nKey.settingsOtaRepoHint,
  'updates.export_chats': L10nKey.settingsStorageExportImportHint,
  'updates.reset_settings': L10nKey.settingsStorageResetSettingsHint,
  'updates.erase_all': L10nKey.settingsStorageEraseHint,
  'updates.diagnostic_log': L10nKey.settingsStorageAppLogHint,
  'updates.sync': L10nKey.settingsSyncSubtitle,
};

const _p = SettingsTab.providers;
const _a = SettingsTab.assistants;
const _j = SettingsTab.projects;
const _u = SettingsTab.appearance;
const _t = SettingsTab.trust;
const _g = SettingsTab.agent;
const _s = SettingsTab.updates;
const _md = SettingsDisclosureIds.moreDisplay;
const _desk = SettingsSearchPlatform.desktop;
const _dnw = SettingsSearchPlatform.desktopNonWayland;
const _win = SettingsSearchPlatform.windows;
const _and = SettingsSearchPlatform.android;

const Map<String, SettingsSearchPlatform> _kPlatforms = {
  'appearance.desktop.notify': _desk,
  'appearance.desktop.notify_sound': _desk,
  'appearance.desktop.run_startup': _desk,
  'appearance.desktop.system_tray': _desk,
  'appearance.shortcuts.quick_entry': _win,
  'agent.windows_battery': _win,
  'agent.computer_use': _dnw,
  'agent.phone_use': _and,
  'agent.android_keep_ready': _and,
  'agent.android_battery': _and,
  'agent.termux': _and,
};

const Map<String, String> _kDisclosures = {
  'agent.mcp.registry': SettingsDisclosureIds.mcpRegistry,
  'updates.diagnostic_log_clear': SettingsDisclosureIds.diagnosticLog,
};

List<SettingsSearchEntry> _e(
  SettingsTab tab,
  String sec,
  String pfx,
  List<(String, L10nKey)> rows, [
  String? d,
]) => [
  for (final (k, l) in rows)
    SettingsSearchEntry(
      tab,
      sec,
      '$pfx$k',
      l,
      descriptionKey: _kDescriptions['$pfx$k'],
      disclosureId: d ?? _kDisclosures['$pfx$k'],
      platform: _kPlatforms['$pfx$k'] ?? SettingsSearchPlatform.all,
    ),
];

/// A ranked search match pairing its [entry] with its localized display [label].
class SettingsSearchMatch {
  const SettingsSearchMatch({
    required this.entry,
    required this.label,
    required this.rank,
  });

  final SettingsSearchEntry entry;
  final String label;

  /// 0 = exact label prefix, 1 = label substring, 2 = description substring.
  final int rank;
}

/// Complete declarative registry of searchable controls across all 7 settings tabs.
final List<SettingsSearchEntry> kSettingsSearchRegistry = List.unmodifiable([
  ..._e(_p, 'provider', 'providers.', const [
    ('enabled', L10nKey.providerEnabledToggle),
    ('name', L10nKey.providerFieldName),
    ('base_url', L10nKey.providerFieldBaseUrl),
    ('model', L10nKey.providerFieldModel),
  ]),
  ..._e(_p, 'default_models', 'providers.', const [
    ('default_provider', L10nKey.settingsAssistantsDefaultProvider),
    ('default_model', L10nKey.settingsAssistantsDefaultModel),
    ('thinking_levels', L10nKey.settingsDefaultModelsThinkingLevelsHeading),
    ('title_prompt', L10nKey.settingsDefaultModelsTitlePrompt),
    ('auto_compact', L10nKey.settingsDefaultModelsAutoCompact),
    ('history_limit', L10nKey.settingsHistoryLimit),
    ('target_lang', L10nKey.settingsDefaultModelsTargetLang),
    ('speech', L10nKey.settingsDefaultModelsSpeechHeading),
    ('stt', L10nKey.settingsDefaultModelsSttHeading),
  ]),
  ..._e(_a, 'assistants', 'assistants.', const [
    ('name', L10nKey.settingsAssistantsNameLabel),
    ('subtitle', L10nKey.settingsAssistantsSubtitleLabel),
    ('icon', L10nKey.settingsAssistantsIconLabel),
    ('instructions', L10nKey.settingsAssistantsInstructionsLabel),
    ('presets', L10nKey.settingsPresetsLabel),
    ('greeting', L10nKey.settingsAssistantsGreeting),
    ('temperature', L10nKey.settingsAssistantsTemperature),
    ('max_tokens', L10nKey.settingsAssistantsMaxTokens),
    ('top_p', L10nKey.settingsAssistantsTopP),
    ('custom_tools', L10nKey.settingsAssistantToolsCustomToggle),
  ]),
  ..._e(_j, 'projects', 'projects.', const [
    ('name', L10nKey.settingsAssistantsNameLabel),
    ('folder', L10nKey.settingsProjectsFolder),
    ('instructions', L10nKey.settingsProjectsInstructions),
  ]),
  ..._e(_u, 'appearance', 'appearance.', const [
    ('prose_font', L10nKey.settingsAppearanceProseFont),
    ('mono_font', L10nKey.settingsAppearanceMonoFont),
    ('font_size', L10nKey.settingsAppearanceFontSize),
    ('line_spacing', L10nKey.settingsAppearanceLineSpacing),
    ('reading_width', L10nKey.settingsAppearanceReadingWidthLabel),
    ('profile_name', L10nKey.settingsProfileName),
    ('profile_avatar', L10nKey.settingsProfileAvatar),
    ('language', L10nKey.settingsLanguageHeading),
    ('theme', L10nKey.settingsAppearanceTheme),
    ('theme_presets', L10nKey.settingsAppearanceThemePresets),
    ('accent', L10nKey.settingsAppearanceAccent),
    ('layout', L10nKey.settingsAppearanceLayout),
    ('code_wrap', L10nKey.settingsAppearanceCodeWrap),
    ('show_tokens', L10nKey.settingsAppearanceShowTokens),
    ('motion', L10nKey.settingsAppearanceMotion),
    ('enter_sends', L10nKey.settingsAppearanceEnterSends),
  ]),
  ..._e(_u, 'more_display', 'appearance.prefs.', const [
    ('message_nav', L10nKey.settingsPrefsMessageNav),
    ('show_model_icon', L10nKey.settingsPrefsShowModelIcon),
    ('show_model_name', L10nKey.settingsPrefsShowModelName),
    ('show_provider_model', L10nKey.settingsPrefsShowProviderModel),
    ('show_thinking', L10nKey.settingsPrefsShowThinking),
    ('show_tools', L10nKey.settingsPrefsShowTools),
    ('show_chat_dates', L10nKey.settingsPrefsShowChatDates),
    ('show_timestamps', L10nKey.settingsPrefsShowTimestamps),
    ('show_user_name', L10nKey.settingsPrefsShowUserName),
    ('show_sent_files', L10nKey.settingsPrefsShowSentFiles),
    ('render_user_md', L10nKey.settingsPrefsRenderUserMd),
    ('render_math', L10nKey.settingsPrefsRenderMath),
    ('collapse_code', L10nKey.settingsPrefsCollapseCode),
    ('syntax_theme', L10nKey.settingsPrefsSyntaxTheme),
    ('collapse_thinking', L10nKey.settingsPrefsCollapseThinking),
    ('confirm_regenerate', L10nKey.settingsPrefsConfirmRegenerate),
    ('collapse_long', L10nKey.settingsPrefsCollapseLong),
    ('follow_replies', L10nKey.settingsPrefsFollowReplies),
    ('new_chat_launch', L10nKey.settingsPrefsNewChatOnLaunch),
    ('new_chat_assistant', L10nKey.settingsPrefsNewChatOnAssistant),
    ('new_chat_delete', L10nKey.settingsPrefsNewChatAfterDelete),
    ('confirm_delete', L10nKey.settingsPrefsConfirmDelete),
  ], _md),
  ..._e(_u, 'more_display', 'appearance.desktop.', const [
    ('notify', L10nKey.settingsDesktopNotify),
    ('notify_approval', L10nKey.settingsDesktopNotifyApproval),
    ('notify_failure', L10nKey.settingsDesktopNotifyFailure),
    ('notify_sound', L10nKey.settingsDesktopNotifySound),
    ('run_startup', L10nKey.settingsDesktopRunStartup),
    ('system_tray', L10nKey.settingsDesktopSystemTray),
  ], _md),
  ..._e(_u, 'shortcuts', 'appearance.', const [
    ('shortcuts', L10nKey.settingsTabShortcuts),
    ('shortcuts.quick_entry', L10nKey.shortcutsQuickEntry),
  ]),
  ..._e(_t, 'budget', 'trust.', const [
    ('unlimited', L10nKey.settingsBudgetUnlimitedToggle),
    ('custom_amount', L10nKey.settingsBudgetCustomAmount),
  ]),
  ..._e(_t, 'prices', 'trust.', const [
    ('prices', L10nKey.settingsPricesHeading),
    ('prices_auto_refresh', L10nKey.settingsPricesAutoRefresh),
  ]),
  ..._e(_t, 'privacy', 'trust.', const [
    ('stateless', L10nKey.settingsTrustStateless),
    ('mask_titles', L10nKey.settingsTrustMaskTitles),
  ]),
  ..._e(_t, 'preset', 'trust.', const [
    ('preset', L10nKey.settingsTrustPresetRowLabel),
  ]),
  ..._e(_g, 'agent', 'agent.', const [
    ('persistent_mode', L10nKey.settingsAgentPersistentMode),
    ('workspace_dir', L10nKey.settingsAgentWorkspaceDir),
    ('permissions', L10nKey.settingsAgentPermissionsTitle),
    ('web_search', L10nKey.settingsAgentWebSearch),
    ('termux', L10nKey.settingsAgentTermuxTitle),
  ]),
  ..._e(_g, 'mcp', 'agent.', const [
    ('mcp', L10nKey.settingsAgentMcpTitle),
    ('mcp.registry', L10nKey.settingsAgentMcpRegistryOpen),
  ]),
  ..._e(_g, 'sleep', 'agent.', const [
    ('keep_awake', L10nKey.settingsSleepKeepAwake),
    ('unattended_policy', L10nKey.settingsSleepUnattendedPolicy),
    ('windows_battery', L10nKey.settingsSleepWindowsBattery),
    ('computer_use', L10nKey.settingsAgentComputerUse),
    ('phone_use', L10nKey.settingsAgentPhoneUse),
    ('android_keep_ready', L10nKey.settingsSleepAndroidKeepReady),
    ('android_battery', L10nKey.settingsSleepAndroidBattery),
  ]),
  ..._e(_g, 'memory', 'agent.', const [
    ('memory', L10nKey.memoryTitle),
    ('automations', L10nKey.automationsTitle),
    ('skills', L10nKey.skillsTitle),
    ('app_skills', L10nKey.skillsAppTitle),
  ]),
  ..._e(_s, 'updates', 'updates.', const [
    ('current_version', L10nKey.settingsOtaCurrentVersion),
    ('auto_check', L10nKey.settingsOtaAutoCheck),
    ('channel', L10nKey.settingsOtaChannel),
    ('feed_url', L10nKey.settingsOtaFeedUrl),
  ]),
  ..._e(_s, 'storage', 'updates.', const [
    ('export_chats', L10nKey.settingsStorageChatsDataLabel),
    ('export_settings', L10nKey.settingsStorageSettingsDataLabel),
    ('data_dir', L10nKey.settingsStorageDataDir),
    ('db_size', L10nKey.settingsStorageDbSize),
    ('reset_settings', L10nKey.settingsStorageResetSettings),
    ('erase_all', L10nKey.settingsStorageEraseAll),
    ('diagnostic_log', L10nKey.settingsStorageAppLogTitle),
    ('diagnostic_log_clear', L10nKey.settingsStorageAppLogClear),
    ('file_manager', L10nKey.settingsStorageFileManagerTitle),
    ('sync', L10nKey.settingsSyncTitle),
  ]),
]);

/// Looks up a registered control by its [anchorKey], or null if unregistered.
SettingsSearchEntry? settingsSearchEntryByAnchor(String anchorKey) {
  for (final entry in kSettingsSearchRegistry) {
    if (entry.anchorKey == anchorKey) return entry;
  }
  return null;
}

/// Returns all visible settings on [tab] matching [query], ranked by:
/// 0 = exact label prefix, 1 = label substring, 2 = description substring.
List<SettingsSearchMatch> settingsMatchingEntries(
  BistreLocalizationController l10n,
  SettingsTab tab,
  String query,
) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  final scored = <(int, int, SettingsSearchMatch)>[];
  for (var i = 0; i < kSettingsSearchRegistry.length; i++) {
    final e = kSettingsSearchRegistry[i];
    if (e.tab != tab || !e.platform.isVisibleOnCurrentPlatform) continue;
    final label = l10n.t(e.labelKey);
    final low = label.toLowerCase();
    final rank = low.startsWith(q)
        ? 0
        : low.contains(q)
        ? 1
        : e.descriptionKey != null &&
              l10n.t(e.descriptionKey!).toLowerCase().contains(q)
        ? 2
        : null;
    if (rank != null) {
      scored.add((
        rank,
        i,
        SettingsSearchMatch(entry: e, label: label, rank: rank),
      ));
    }
  }
  scored.sort(
    (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
  );
  return [for (final item in scored) item.$3];
}

/// Whether [tab] matches [query] by its own name or any visible registered setting on it.
bool settingsTabMatches(
  BistreLocalizationController l10n,
  (SettingsTab, L10nKey, BistreUiIcon) tab,
  String query,
) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty || l10n.t(tab.$2).toLowerCase().contains(q)) return true;
  return settingsMatchingEntries(l10n, tab.$1, q).isNotEmpty;
}

/// Localized "Show more (+N)" / "Show less" toggle label for collapsed search match lists.
String settingsSearchOverflowLabel(
  BistreLocalizationController l10n,
  int totalCount, {
  required bool expanded,
}) => expanded
    ? l10n.t(L10nKey.settingsSearchShowLess)
    : l10n.t(L10nKey.settingsSearchShowMore, {
        'count': totalCount - kSettingsSearchCollapsedLimit,
      });
