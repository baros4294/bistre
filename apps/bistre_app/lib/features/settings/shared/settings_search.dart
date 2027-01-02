import 'dart:io';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../../platform/target_platform.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_entries.dart';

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
    isWindows: kTargetIsWindows,
    isLinux: kTargetIsLinux,
    isMacOS: kTargetIsMacOS,
    isAndroid: BistrePowerGuardHost.isAndroid,
    isWayland:
        kTargetIsLinux &&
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

String _trKey(BistreLocalizationController l10n, String key) =>
    switch (L10nKey.tryFromKey(key)) {
      final k? => l10n.t(k),
      null => key,
    };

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
  for (final entry in kUiOnlySettingsSearchEntries) {
    if (seenAnchors.add(entry.anchorKey)) entries.add(entry);
  }
  return entries;
}

/// Looks up a searchable control by its [anchorKey], or null if unregistered.
SettingsSearchEntry? settingsSearchEntryByAnchor(
  EngineSettingsProjection projection,
  String anchorKey,
) =>
    settingsSearchEntries(projection)
        .where((e) => e.anchorKey == anchorKey)
        .firstOrNull;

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

typedef _CachedIndex = ({
  String locale,
  EngineSettingsProjection projection,
  String envKey,
  List<SettingsSearchEntry> entries,
  List<String> labels,
  List<String> descriptions,
  FuzzySearchIndex<int> fuzzy,
});

_CachedIndex? _cachedSearchIndex;

_CachedIndex _ensureSearchIndex(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection, {
  SettingsPlatformEnv? env,
}) {
  final e = env ?? SettingsPlatformEnv.current();
  final envKey =
      '${e.isWindows}|${e.isLinux}|${e.isMacOS}|${e.isAndroid}|${e.isWayland}';
  final existing = _cachedSearchIndex;
  if (existing != null &&
      existing.locale == l10n.activeLocale &&
      identical(existing.projection, projection) &&
      existing.envKey == envKey) {
    return existing;
  }
  final visible = [
    for (final entry in settingsSearchEntries(projection))
      if (settingsPlatformMatches(entry.platform, env: e)) entry,
  ];
  final labels = [
    for (final entry in visible) settingsSearchEntryLabel(l10n, entry),
  ];
  final descriptions = [
    for (final entry in visible) _entryDescription(l10n, entry),
  ];
  final fuzzy = FuzzySearchIndex<int>(
    List<int>.generate(visible.length, (i) => i, growable: false),
    fieldsOf: (i) => [
      labels[i],
      if (descriptions[i].isNotEmpty) descriptions[i],
    ],
  );
  return _cachedSearchIndex = (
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

int _settingsMatchRank(String label, String desc, String q) =>
    label.startsWith(q)
    ? 0
    : label.contains(q)
    ? 1
    : desc.contains(q)
    ? 2
    : 3;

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
  final idx = _ensureSearchIndex(l10n, projection, env: env);
  final scored = [
    for (final i in idx.fuzzy.search(
      query,
      where: (i) => idx.entries[i].tab == tab,
    ))
      (
        _settingsMatchRank(
          idx.labels[i].toLowerCase(),
          idx.descriptions[i].toLowerCase(),
          q,
        ),
        i,
      ),
  ]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
  return [
    for (final (rank, i) in scored)
      SettingsSearchMatch(
        entry: idx.entries[i],
        label: idx.labels[i],
        rank: rank,
      ),
  ];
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
  return q.isEmpty ||
      l10n.t(tab.$2).toLowerCase().contains(q) ||
      settingsMatchingEntries(l10n, projection, tab.$1, q, env: env).isNotEmpty;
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
