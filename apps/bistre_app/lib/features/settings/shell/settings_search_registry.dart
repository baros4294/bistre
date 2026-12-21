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

  const SettingsSearchEntry.moreDisplay(
    this.anchorKey,
    this.labelKey, {
    this.descriptionKey,
    this.platform = SettingsSearchPlatform.all,
  }) : tab = SettingsTab.appearance,
       sectionKey = 'more_display',
       disclosureId = SettingsDisclosureIds.moreDisplay;

  final SettingsTab tab;
  final String sectionKey;
  final String anchorKey;
  final L10nKey labelKey;
  final L10nKey? descriptionKey;
  final String? disclosureId;
  final SettingsSearchPlatform platform;
}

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

typedef _E = SettingsSearchEntry;
typedef _K = L10nKey;
const _p = SettingsTab.providers;
const _a = SettingsTab.assistants;
const _j = SettingsTab.projects;

/// Complete declarative registry of searchable controls across all 7 settings tabs.
const List<SettingsSearchEntry> kSettingsSearchRegistry = [
  // 1. Providers & Keys
  _E(_p, 'provider', 'providers.enabled', _K.providerEnabledToggle),
  _E(_p, 'provider', 'providers.name', _K.providerFieldName),
  _E(_p, 'provider', 'providers.base_url', _K.providerFieldBaseUrl),
  _E(_p, 'provider', 'providers.model', _K.providerFieldModel),
  _E(
    _p,
    'default_models',
    'providers.default_provider',
    _K.settingsAssistantsDefaultProvider,
    descriptionKey: _K.settingsDefaultModelsGlobalHint,
  ),
  _E(
    _p,
    'default_models',
    'providers.default_model',
    _K.settingsAssistantsDefaultModel,
  ),
  _E(
    _p,
    'default_models',
    'providers.thinking_levels',
    _K.settingsDefaultModelsThinkingLevelsHeading,
    descriptionKey: _K.settingsDefaultModelsThinkingLevelsHint,
  ),
  _E(
    _p,
    'default_models',
    'providers.title_prompt',
    _K.settingsDefaultModelsTitlePrompt,
  ),
  _E(
    _p,
    'default_models',
    'providers.auto_compact',
    _K.settingsDefaultModelsAutoCompact,
  ),
  _E(
    _p,
    'default_models',
    'providers.history_limit',
    _K.settingsHistoryLimit,
    descriptionKey: _K.settingsHistoryLimitHint,
  ),
  _E(
    _p,
    'default_models',
    'providers.target_lang',
    _K.settingsDefaultModelsTargetLang,
  ),
  _E(
    _p,
    'default_models',
    'providers.speech',
    _K.settingsDefaultModelsSpeechHeading,
  ),
  _E(
    _p,
    'default_models',
    'providers.stt',
    _K.settingsDefaultModelsSttHeading,
    descriptionKey: _K.settingsDefaultModelsSttHint,
  ),
  // 2. Assistants
  _E(_a, 'assistants', 'assistants.name', _K.settingsAssistantsNameLabel),
  _E(
    _a,
    'assistants',
    'assistants.subtitle',
    _K.settingsAssistantsSubtitleLabel,
  ),
  _E(_a, 'assistants', 'assistants.icon', _K.settingsAssistantsIconLabel),
  _E(
    _a,
    'assistants',
    'assistants.instructions',
    _K.settingsAssistantsInstructionsLabel,
  ),
  _E(_a, 'assistants', 'assistants.presets', _K.settingsPresetsLabel),
  _E(
    _a,
    'assistants',
    'assistants.greeting',
    _K.settingsAssistantsGreeting,
    descriptionKey: _K.settingsAssistantsGreetingHint,
  ),
  _E(
    _a,
    'assistants',
    'assistants.temperature',
    _K.settingsAssistantsTemperature,
  ),
  _E(_a, 'assistants', 'assistants.max_tokens', _K.settingsAssistantsMaxTokens),
  _E(_a, 'assistants', 'assistants.top_p', _K.settingsAssistantsTopP),
  _E(
    _a,
    'assistants',
    'assistants.custom_tools',
    _K.settingsAssistantToolsCustomToggle,
    descriptionKey: _K.settingsAssistantToolsCustomHint,
  ),
  // 3. Projects
  _E(_j, 'projects', 'projects.name', _K.settingsAssistantsNameLabel),
  _E(
    _j,
    'projects',
    'projects.folder',
    _K.settingsProjectsFolder,
    descriptionKey: _K.settingsProjectsFolderHint,
  ),
  _E(
    _j,
    'projects',
    'projects.instructions',
    _K.settingsProjectsInstructions,
    descriptionKey: _K.settingsProjectsInstructionsHint,
  ),
  // 4. Appearance & Shortcuts
  ...kAppearanceSearchEntries,
  // 5-7. Safety & Budget, Agent/Tools/Memory, Updates & Storage
  ...kSystemSearchEntries,
];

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
    if (entry.tab != tab || !entry.platform.isVisibleOnCurrentPlatform)
      continue;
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
