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

/// Builds [SettingsSearchEntry] items sharing a [tab], [sectionKey], and metadata.
List<SettingsSearchEntry> settingsSearchGroup(
  SettingsTab tab,
  String sectionKey,
  List<(String, L10nKey)> items, {
  String? disclosureId,
  SettingsSearchPlatform platform = SettingsSearchPlatform.all,
}) => <SettingsSearchEntry>[
  for (final (anchorKey, labelKey) in items)
    SettingsSearchEntry(
      tab,
      sectionKey,
      anchorKey,
      labelKey,
      disclosureId: disclosureId,
      platform: platform,
    ),
];

/// Complete declarative registry of searchable controls across all 7 settings tabs.
final List<SettingsSearchEntry> kSettingsSearchRegistry =
    List<SettingsSearchEntry>.unmodifiable(<SettingsSearchEntry>[
      ...const <SettingsSearchEntry>[
        // 1. Providers & Keys
        SettingsSearchEntry(
          _p,
          'provider',
          'providers.enabled',
          L10nKey.providerEnabledToggle,
        ),
        SettingsSearchEntry(
          _p,
          'provider',
          'providers.name',
          L10nKey.providerFieldName,
        ),
        SettingsSearchEntry(
          _p,
          'provider',
          'providers.base_url',
          L10nKey.providerFieldBaseUrl,
        ),
        SettingsSearchEntry(
          _p,
          'provider',
          'providers.model',
          L10nKey.providerFieldModel,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.default_provider',
          L10nKey.settingsAssistantsDefaultProvider,
          descriptionKey: L10nKey.settingsDefaultModelsGlobalHint,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.default_model',
          L10nKey.settingsAssistantsDefaultModel,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.thinking_levels',
          L10nKey.settingsDefaultModelsThinkingLevelsHeading,
          descriptionKey: L10nKey.settingsDefaultModelsThinkingLevelsHint,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.title_prompt',
          L10nKey.settingsDefaultModelsTitlePrompt,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.auto_compact',
          L10nKey.settingsDefaultModelsAutoCompact,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.history_limit',
          L10nKey.settingsHistoryLimit,
          descriptionKey: L10nKey.settingsHistoryLimitHint,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.target_lang',
          L10nKey.settingsDefaultModelsTargetLang,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.speech',
          L10nKey.settingsDefaultModelsSpeechHeading,
        ),
        SettingsSearchEntry(
          _p,
          'default_models',
          'providers.stt',
          L10nKey.settingsDefaultModelsSttHeading,
          descriptionKey: L10nKey.settingsDefaultModelsSttHint,
        ),
        // 2. Assistants
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.name',
          L10nKey.settingsAssistantsNameLabel,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.subtitle',
          L10nKey.settingsAssistantsSubtitleLabel,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.icon',
          L10nKey.settingsAssistantsIconLabel,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.instructions',
          L10nKey.settingsAssistantsInstructionsLabel,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.presets',
          L10nKey.settingsPresetsLabel,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.greeting',
          L10nKey.settingsAssistantsGreeting,
          descriptionKey: L10nKey.settingsAssistantsGreetingHint,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.temperature',
          L10nKey.settingsAssistantsTemperature,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.max_tokens',
          L10nKey.settingsAssistantsMaxTokens,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.top_p',
          L10nKey.settingsAssistantsTopP,
        ),
        SettingsSearchEntry(
          _a,
          'assistants',
          'assistants.custom_tools',
          L10nKey.settingsAssistantToolsCustomToggle,
          descriptionKey: L10nKey.settingsAssistantToolsCustomHint,
        ),
        // 3. Projects
        SettingsSearchEntry(
          _j,
          'projects',
          'projects.name',
          L10nKey.settingsAssistantsNameLabel,
        ),
        SettingsSearchEntry(
          _j,
          'projects',
          'projects.folder',
          L10nKey.settingsProjectsFolder,
          descriptionKey: L10nKey.settingsProjectsFolderHint,
        ),
        SettingsSearchEntry(
          _j,
          'projects',
          'projects.instructions',
          L10nKey.settingsProjectsInstructions,
          descriptionKey: L10nKey.settingsProjectsInstructionsHint,
        ),
      ],
      // 4. Appearance & Shortcuts
      ...kAppearanceSearchEntries,
      // 5-7. Safety & Budget, Agent/Tools/Memory, Updates & Storage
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
