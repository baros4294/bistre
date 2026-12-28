import 'dart:io';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../shell/controller/folio_controller.dart';

/// Maximum number of matched settings shown per tab before the inline expander.
const int kSettingsSearchCollapsedLimit = 3;

/// Disclosure group identifiers auto-expanded when navigating to a hidden setting.
abstract final class SettingsDisclosureIds {
  static const String mcpRegistry = 'mcp_registry';
  static const String diagnosticLog = 'diagnostic_log';
}

/// Platform environment snapshot for deterministic visibility checks and tests.
class SettingsPlatformEnv {
  const SettingsPlatformEnv({
    this.isWindows = false,
    this.isLinux = false,
    this.isMacOS = false,
    this.isAndroid = false,
    this.isWayland = false,
  });

  factory SettingsPlatformEnv.current() => SettingsPlatformEnv(
    isWindows: Platform.isWindows,
    isLinux: Platform.isLinux,
    isMacOS: Platform.isMacOS,
    isAndroid: BistrePowerGuardHost.isAndroid,
    isWayland:
        Platform.isLinux &&
        (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty,
  );

  final bool isWindows, isLinux, isMacOS, isAndroid, isWayland;
  bool get isDesktop => isWindows || isLinux || isMacOS;
}

/// Canonical platform visibility matcher shared by [SchemaSettingsSheet] and search.
bool settingsPlatformMatches(
  EngineSettingPlatform platform, {
  SettingsPlatformEnv? env,
}) {
  final e = env ?? SettingsPlatformEnv.current();
  return switch (platform) {
    EngineSettingPlatform.all => true,
    EngineSettingPlatform.desktop => e.isDesktop,
    EngineSettingPlatform.windows => e.isWindows,
    EngineSettingPlatform.android => e.isAndroid,
    EngineSettingPlatform.desktopOrAndroid => e.isDesktop || e.isAndroid,
    EngineSettingPlatform.desktopNonWayland => e.isDesktop && !e.isWayland,
  };
}

/// Searchable settings control derived from Rust [EngineSettingsProjection] or UI-only anchors.
class SettingsSearchEntry {
  const SettingsSearchEntry({
    required this.tab,
    required this.sectionKey,
    required this.anchorKey,
    this.labelKey = '',
    this.labelL10nKey,
    this.descriptionKey,
    this.descriptionL10nKey,
    this.disclosureId,
    this.platform = EngineSettingPlatform.all,
  });

  final SettingsTab tab;
  final String sectionKey, anchorKey, labelKey;
  final EngineSettingPlatform platform;
  final L10nKey? labelL10nKey, descriptionL10nKey;
  final String? descriptionKey, disclosureId;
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

const _gen = SettingsTab.general;
const _app = SettingsTab.appearance;
const _prv = SettingsTab.providers;
const _dm = SettingsTab.defaultModels;
const _tru = SettingsTab.trust;
const _agt = SettingsTab.agent;
const _dat = SettingsTab.data;

SettingsSearchEntry _ui(
  SettingsTab tab,
  String sec,
  String anchor,
  L10nKey label, {
  L10nKey? desc,
  String? disc,
  EngineSettingPlatform platform = EngineSettingPlatform.all,
}) => SettingsSearchEntry(
  tab: tab,
  sectionKey: sec,
  anchorKey: anchor,
  labelL10nKey: label,
  descriptionL10nKey: desc,
  disclosureId: disc,
  platform: platform,
);

/// Minimal list of non-schema UI-only controls not projected by Rust `SettingId`.
final List<SettingsSearchEntry> _kUiOnlyEntries = List.unmodifiable([
  _ui(
    _gen,
    'general',
    'appearance.profile_avatar',
    L10nKey.settingsProfileAvatar,
  ),
  _ui(_gen, 'shortcuts', 'appearance.shortcuts', L10nKey.settingsTabShortcuts),
  _ui(
    _app,
    'appearance',
    'appearance.prose_font',
    L10nKey.settingsAppearanceProseFont,
  ),
  _ui(
    _app,
    'appearance',
    'appearance.mono_font',
    L10nKey.settingsAppearanceMonoFont,
  ),
  _ui(
    _app,
    'appearance',
    'appearance.custom_surfaces',
    L10nKey.settingsAppearanceCustomizeSurfaces,
  ),
  _ui(
    _app,
    'custom_surfaces',
    'appearance.prefs.syntax_theme',
    L10nKey.settingsPrefsSyntaxTheme,
  ),
  _ui(_prv, 'provider', 'providers.enabled', L10nKey.providerEnabledToggle),
  _ui(_prv, 'provider', 'providers.name', L10nKey.providerFieldName),
  _ui(_prv, 'provider', 'providers.base_url', L10nKey.providerFieldBaseUrl),
  _ui(_prv, 'provider', 'providers.model', L10nKey.providerFieldModel),
  _ui(
    _dm,
    'default_models',
    'providers.default_provider',
    L10nKey.settingsAssistantsDefaultProvider,
    desc: L10nKey.settingsDefaultModelsGlobalHint,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.default_model',
    L10nKey.settingsAssistantsDefaultModel,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.disabled_thinking_levels',
    L10nKey.settingsDefaultModelsThinkingLevelsHeading,
    desc: L10nKey.settingsDefaultModelsThinkingLevelsHint,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.title_prompt',
    L10nKey.settingsDefaultModelsTitlePrompt,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.history_limit',
    L10nKey.settingsHistoryLimit,
    desc: L10nKey.settingsHistoryLimitHint,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.target_lang',
    L10nKey.settingsDefaultModelsTargetLang,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.speech',
    L10nKey.settingsDefaultModelsSpeechHeading,
  ),
  _ui(
    _dm,
    'default_models',
    'providers.stt',
    L10nKey.settingsDefaultModelsSttHeading,
    desc: L10nKey.settingsDefaultModelsSttHint,
  ),
  _ui(_tru, 'prices', 'trust.prices', L10nKey.settingsPricesHeading),
  _ui(
    _agt,
    'workspace',
    'agent.workspace_dir',
    L10nKey.settingsAgentWorkspaceDir,
  ),
  _ui(
    _agt,
    'workspace',
    'agent.permissions',
    L10nKey.settingsAgentPermissionsTitle,
  ),
  _ui(_agt, 'workspace', 'agent.web_search', L10nKey.settingsAgentWebSearch),
  _ui(_agt, 'mcp', 'agent.mcp', L10nKey.settingsAgentMcpTitle),
  _ui(
    _agt,
    'mcp',
    'agent.mcp.registry',
    L10nKey.settingsAgentMcpRegistryOpen,
    disc: SettingsDisclosureIds.mcpRegistry,
  ),
  _ui(
    _agt,
    'sleep',
    'agent.phone_use',
    L10nKey.settingsAgentPhoneUse,
    desc: L10nKey.settingsAgentPhoneUseHint,
    platform: EngineSettingPlatform.android,
  ),
  _ui(
    _agt,
    'sleep',
    'agent.android_battery',
    L10nKey.settingsSleepAndroidBattery,
    platform: EngineSettingPlatform.android,
  ),
  _ui(_agt, 'memory', 'agent.memory', L10nKey.memoryTitle),
  _ui(_agt, 'schedules', 'agent.automations', L10nKey.automationsTitle),
  _ui(_agt, 'skills', 'agent.skills', L10nKey.skillsTitle),
  _ui(
    _agt,
    'skills',
    'agent.app_skills',
    L10nKey.skillsAppTitle,
    desc: L10nKey.skillsAppHint,
  ),
  _ui(
    _dat,
    'updates',
    'updates.current_version',
    L10nKey.settingsOtaCurrentVersion,
    desc: L10nKey.settingsOtaSectionSubtitle,
  ),
  _ui(
    _dat,
    'storage',
    'updates.export_chats',
    L10nKey.settingsStorageChatsDataLabel,
    desc: L10nKey.settingsStorageExportImportHint,
  ),
  _ui(
    _dat,
    'storage',
    'updates.export_settings',
    L10nKey.settingsStorageSettingsDataLabel,
  ),
  _ui(_dat, 'storage', 'updates.data_dir', L10nKey.settingsStorageDataDir),
  _ui(_dat, 'storage', 'updates.db_size', L10nKey.settingsStorageDbSize),
  _ui(
    _dat,
    'storage',
    'updates.erase_all',
    L10nKey.settingsStorageEraseAll,
    desc: L10nKey.settingsStorageEraseHint,
  ),
  _ui(
    _dat,
    'storage',
    'updates.diagnostic_log',
    L10nKey.settingsStorageAppLogTitle,
    desc: L10nKey.settingsStorageAppLogHint,
  ),
  _ui(
    _dat,
    'storage',
    'updates.diagnostic_log_clear',
    L10nKey.settingsStorageAppLogClear,
    disc: SettingsDisclosureIds.diagnosticLog,
  ),
  _ui(
    _dat,
    'storage',
    'updates.file_manager',
    L10nKey.settingsStorageFileManagerTitle,
  ),
]);

SettingsTab? _tabFromProjection(String tab) => switch (tab) {
  'general' => SettingsTab.general,
  'appearance' => SettingsTab.appearance,
  'default_models' => SettingsTab.defaultModels,
  'trust' => SettingsTab.trust,
  'agent' => SettingsTab.agent,
  'data' => SettingsTab.data,
  _ => null,
};

String _sectionKeyFromProjection(String sectionId) => switch (sectionId) {
  'agent.workspace' => 'workspace',
  'agent.sleep' || 'agent.device' => 'sleep',
  'data.updates' => 'updates',
  'data.storage' => 'storage',
  _ => sectionId,
};

String _trKey(BistreLocalizationController l10n, String key) {
  final l10nKey = L10nKey.tryFromKey(key);
  return l10nKey == null ? key : l10n.t(l10nKey);
}

/// Derives the complete searchable settings list from Rust [projection] plus UI-only controls.
List<SettingsSearchEntry> settingsSearchEntries(
  EngineSettingsProjection projection,
) {
  final entries = <SettingsSearchEntry>[];
  final seenAnchors = <String>{};
  for (final sec in projection.sections) {
    final secKey = _sectionKeyFromProjection(sec.id);
    for (final row in sec.rows) {
      final tab = _tabFromProjection(row.tab);
      if (tab == null || !seenAnchors.add(row.anchorKey)) continue;
      entries.add(
        SettingsSearchEntry(
          tab: tab,
          sectionKey: secKey,
          anchorKey: row.anchorKey,
          labelKey: row.labelKey,
          descriptionKey: row.descriptionKey,
          platform: row.platform,
        ),
      );
    }
  }
  for (final entry in _kUiOnlyEntries) {
    if (seenAnchors.add(entry.anchorKey)) entries.add(entry);
  }
  return entries;
}

/// Looks up a searchable control by its [anchorKey], or null if unregistered.
SettingsSearchEntry? settingsSearchEntryByAnchor(
  EngineSettingsProjection projection,
  String anchorKey,
) {
  for (final entry in settingsSearchEntries(projection)) {
    if (entry.anchorKey == anchorKey) return entry;
  }
  return null;
}

/// Localized display label for a [SettingsSearchEntry].
String settingsSearchEntryLabel(
  BistreLocalizationController l10n,
  SettingsSearchEntry entry,
) => entry.labelL10nKey != null
    ? l10n.t(entry.labelL10nKey!)
    : _trKey(l10n, entry.labelKey);

String _entryDescription(
  BistreLocalizationController l10n,
  SettingsSearchEntry entry,
) => entry.descriptionL10nKey != null
    ? l10n.t(entry.descriptionL10nKey!)
    : (entry.descriptionKey != null ? _trKey(l10n, entry.descriptionKey!) : '');

class _CachedSettingsIndex {
  _CachedSettingsIndex({
    required this.locale,
    required this.projection,
    required this.envKey,
    required this.entries,
    required this.labels,
    required this.descriptions,
    required this.fuzzy,
  });

  final String locale;
  final EngineSettingsProjection projection;
  final String envKey;
  final List<SettingsSearchEntry> entries;
  final List<String> labels;
  final List<String> descriptions;
  final FuzzySearchIndex<int> fuzzy;
}

_CachedSettingsIndex? _cachedSearchIndex;

String _envSignature(SettingsPlatformEnv env) =>
    '${env.isWindows}|${env.isLinux}|${env.isMacOS}|${env.isAndroid}|${env.isWayland}';

_CachedSettingsIndex _ensureSearchIndex(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection, {
  SettingsPlatformEnv? env,
}) {
  final effectiveEnv = env ?? SettingsPlatformEnv.current();
  final envKey = _envSignature(effectiveEnv);
  final existing = _cachedSearchIndex;
  if (existing != null &&
      existing.locale == l10n.activeLocale &&
      identical(existing.projection, projection) &&
      existing.envKey == envKey) {
    return existing;
  }
  final visible = <SettingsSearchEntry>[
    for (final e in settingsSearchEntries(projection))
      if (settingsPlatformMatches(e.platform, env: effectiveEnv)) e,
  ];
  final labels = <String>[
    for (final e in visible) settingsSearchEntryLabel(l10n, e),
  ];
  final descriptions = <String>[
    for (final e in visible) _entryDescription(l10n, e),
  ];
  final fuzzy = FuzzySearchIndex<int>(
    List<int>.generate(visible.length, (i) => i, growable: false),
    fieldsOf: (i) => <String>[
      labels[i],
      if (descriptions[i].isNotEmpty) descriptions[i],
    ],
  );
  return _cachedSearchIndex = _CachedSettingsIndex(
    locale: l10n.activeLocale,
    projection: projection,
    envKey: envKey,
    entries: visible,
    labels: labels,
    descriptions: descriptions,
    fuzzy: fuzzy,
  );
}

/// Returns `(matchedCount, totalCount)` across all platform-visible settings for [query].
(int, int) settingsSearchMatchCounts(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection,
  String query, {
  SettingsPlatformEnv? env,
}) {
  final index = _ensureSearchIndex(l10n, projection, env: env);
  final q = query.trim();
  if (q.isEmpty) return (index.entries.length, index.entries.length);
  return (index.fuzzy.search(q).length, index.entries.length);
}

int _settingsMatchRank(String labelLower, String descLower, String queryLower) {
  if (labelLower.startsWith(queryLower)) return 0;
  if (labelLower.contains(queryLower)) return 1;
  if (descLower.contains(queryLower)) return 2;
  return 3;
}

/// Returns all visible settings on [tab] matching [query], backed by a cached
/// [FuzzySearchIndex] and ranked by:
/// 0 = exact label prefix, 1 = label substring, 2 = description substring, 3 = fuzzy match.
List<SettingsSearchMatch> settingsMatchingEntries(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection,
  SettingsTab tab,
  String query, {
  SettingsPlatformEnv? env,
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  final index = _ensureSearchIndex(l10n, projection, env: env);
  final fuzzyHits = index.fuzzy.search(
    query,
    where: (i) => index.entries[i].tab == tab,
  );
  final scored = <(int, int, SettingsSearchMatch)>[];
  for (final idx in fuzzyHits) {
    final e = index.entries[idx];
    final label = index.labels[idx];
    final rank = _settingsMatchRank(
      label.toLowerCase(),
      index.descriptions[idx].toLowerCase(),
      q,
    );
    scored.add((
      rank,
      idx,
      SettingsSearchMatch(entry: e, label: label, rank: rank),
    ));
  }
  scored.sort(
    (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
  );
  return [for (final item in scored) item.$3];
}

/// Whether [tab] matches [query] by its own name or any visible setting on it.
bool settingsTabMatches(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection,
  (SettingsTab, L10nKey, BistreUiIcon) tab,
  String query, {
  SettingsPlatformEnv? env,
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty || l10n.t(tab.$2).toLowerCase().contains(q)) return true;
  return settingsMatchingEntries(
    l10n,
    projection,
    tab.$1,
    q,
    env: env,
  ).isNotEmpty;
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
