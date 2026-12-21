import 'dart:io';

import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_appearance_entries.dart';
import 'settings_search_system_entries.dart';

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
  final String sectionKey;
  final String anchorKey;
  final L10nKey labelKey;
  final L10nKey? descriptionKey;
  final String? disclosureId;
  final SettingsSearchPlatform platform;
}

const Map<String, L10nKey> _kDescriptions = <String, L10nKey>{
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

/// Compact builder for a group of [SettingsSearchEntry] rows sharing a tab/section.
List<SettingsSearchEntry> buildSearchEntries(
  SettingsTab tab,
  String sectionKey,
  List<(String, L10nKey)> rows, {
  String? disclosureId,
  SettingsSearchPlatform platform = SettingsSearchPlatform.all,
}) => <SettingsSearchEntry>[
  for (final (a, l) in rows)
    SettingsSearchEntry(
      tab,
      sectionKey,
      a,
      l,
      descriptionKey: _kDescriptions[a],
      disclosureId: disclosureId,
      platform: platform,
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

const _p = SettingsTab.providers;
const _a = SettingsTab.assistants;
const _j = SettingsTab.projects;

/// Complete declarative registry of searchable controls across all 7 settings tabs.
final List<SettingsSearchEntry> kSettingsSearchRegistry =
    List<SettingsSearchEntry>.unmodifiable(<SettingsSearchEntry>[
      ...buildSearchEntries(_p, 'provider', const [
        ('providers.enabled', L10nKey.providerEnabledToggle),
        ('providers.name', L10nKey.providerFieldName),
        ('providers.base_url', L10nKey.providerFieldBaseUrl),
        ('providers.model', L10nKey.providerFieldModel),
      ]),
      ...buildSearchEntries(_p, 'default_models', const [
        (
          'providers.default_provider',
          L10nKey.settingsAssistantsDefaultProvider,
        ),
        ('providers.default_model', L10nKey.settingsAssistantsDefaultModel),
        (
          'providers.thinking_levels',
          L10nKey.settingsDefaultModelsThinkingLevelsHeading,
        ),
        ('providers.title_prompt', L10nKey.settingsDefaultModelsTitlePrompt),
        ('providers.auto_compact', L10nKey.settingsDefaultModelsAutoCompact),
        ('providers.history_limit', L10nKey.settingsHistoryLimit),
        ('providers.target_lang', L10nKey.settingsDefaultModelsTargetLang),
        ('providers.speech', L10nKey.settingsDefaultModelsSpeechHeading),
        ('providers.stt', L10nKey.settingsDefaultModelsSttHeading),
      ]),
      ...buildSearchEntries(_a, 'assistants', const [
        ('assistants.name', L10nKey.settingsAssistantsNameLabel),
        ('assistants.subtitle', L10nKey.settingsAssistantsSubtitleLabel),
        ('assistants.icon', L10nKey.settingsAssistantsIconLabel),
        (
          'assistants.instructions',
          L10nKey.settingsAssistantsInstructionsLabel,
        ),
        ('assistants.presets', L10nKey.settingsPresetsLabel),
        ('assistants.greeting', L10nKey.settingsAssistantsGreeting),
        ('assistants.temperature', L10nKey.settingsAssistantsTemperature),
        ('assistants.max_tokens', L10nKey.settingsAssistantsMaxTokens),
        ('assistants.top_p', L10nKey.settingsAssistantsTopP),
        ('assistants.custom_tools', L10nKey.settingsAssistantToolsCustomToggle),
      ]),
      ...buildSearchEntries(_j, 'projects', const [
        ('projects.name', L10nKey.settingsAssistantsNameLabel),
        ('projects.folder', L10nKey.settingsProjectsFolder),
        ('projects.instructions', L10nKey.settingsProjectsInstructions),
      ]),
      ...kAppearanceSearchEntries,
      ...kSystemSearchEntries,
    ]);

/// Looks up a registered control by its [anchorKey], or null if unregistered.
SettingsSearchEntry? settingsSearchEntryByAnchor(String anchorKey) {
  for (final entry in kSettingsSearchRegistry) {
    if (entry.anchorKey == anchorKey) return entry;
  }
  return null;
}

int? _settingsMatchRank(
  BistreLocalizationController l10n,
  SettingsSearchEntry entry,
  String lowerLabel,
  String q,
) {
  if (lowerLabel.startsWith(q)) return 0;
  if (lowerLabel.contains(q)) return 1;
  final descKey = entry.descriptionKey;
  if (descKey != null && l10n.t(descKey).toLowerCase().contains(q)) return 2;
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
  if (q.isEmpty) return const <SettingsSearchMatch>[];
  final scored = <(int, int, SettingsSearchMatch)>[];
  for (var i = 0; i < kSettingsSearchRegistry.length; i++) {
    final entry = kSettingsSearchRegistry[i];
    if (entry.tab != tab || !entry.platform.isVisibleOnCurrentPlatform) {
      continue;
    }
    final label = l10n.t(entry.labelKey);
    final rank = _settingsMatchRank(l10n, entry, label.toLowerCase(), q);
    if (rank != null) {
      scored.add((
        rank,
        i,
        SettingsSearchMatch(entry: entry, label: label, rank: rank),
      ));
    }
  }
  scored.sort((a, b) {
    final byRank = a.$1.compareTo(b.$1);
    return byRank != 0 ? byRank : a.$2.compareTo(b.$2);
  });
  return <SettingsSearchMatch>[for (final item in scored) item.$3];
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
    : l10n.t(L10nKey.settingsSearchShowMore, <String, Object?>{
        'count': totalCount - kSettingsSearchCollapsedLimit,
      });
