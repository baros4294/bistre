import 'dart:io';

import '../../../bridge/bistre_engine.dart';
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

/// Platform visibility filter for a searchable settings control.
enum SettingsSearchPlatform {
  all,
  desktop,
  desktopOrAndroid,
  desktopNonWayland,
  windows,
  android;

  static SettingsSearchPlatform fromWire(String raw) => switch (raw) {
    'desktop' => SettingsSearchPlatform.desktop,
    'desktop_or_android' => SettingsSearchPlatform.desktopOrAndroid,
    'desktop_non_wayland' => SettingsSearchPlatform.desktopNonWayland,
    'windows' => SettingsSearchPlatform.windows,
    'android' => SettingsSearchPlatform.android,
    _ => SettingsSearchPlatform.all,
  };

  bool isVisibleOn({
    required bool isWindows,
    required bool isLinux,
    required bool isMacOS,
    required bool isAndroid,
    bool isWayland = false,
  }) {
    final isDesktop = isWindows || isLinux || isMacOS;
    return switch (this) {
      SettingsSearchPlatform.all => true,
      SettingsSearchPlatform.desktop => isDesktop,
      SettingsSearchPlatform.desktopOrAndroid => isDesktop || isAndroid,
      SettingsSearchPlatform.desktopNonWayland =>
        isDesktop && !isAndroid && !(isLinux && isWayland),
      SettingsSearchPlatform.windows => isWindows,
      SettingsSearchPlatform.android => isAndroid,
    };
  }

  bool get isVisibleOnCurrentPlatform => isVisibleOn(
    isWindows: Platform.isWindows,
    isLinux: Platform.isLinux,
    isMacOS: Platform.isMacOS,
    isAndroid: BistrePowerGuardHost.isAndroid,
    isWayland:
        Platform.isLinux &&
        (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty,
  );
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
const _u = SettingsTab.appearance;
const _p = SettingsTab.providers;
const _dm = SettingsTab.defaultModels;
const _t = SettingsTab.trust;
const _g = SettingsTab.agent;
const _d = SettingsTab.data;
const _and = SettingsSearchPlatform.android;

/// Minimal non-schema UI-only anchors not projected by Rust `SettingsProjection`.
const List<SettingsSearchEntry> _kUiOnlySearchEntries = <SettingsSearchEntry>[
  SettingsSearchEntry(
    _gen,
    'general',
    'appearance.profile_avatar',
    L10nKey.settingsProfileAvatar,
  ),
  SettingsSearchEntry(
    _gen,
    'shortcuts',
    'appearance.shortcuts',
    L10nKey.settingsTabShortcuts,
  ),
  SettingsSearchEntry(
    _u,
    'appearance',
    'appearance.prose_font',
    L10nKey.settingsAppearanceProseFont,
  ),
  SettingsSearchEntry(
    _u,
    'appearance',
    'appearance.mono_font',
    L10nKey.settingsAppearanceMonoFont,
  ),
  SettingsSearchEntry(
    _u,
    'appearance',
    'appearance.theme_presets',
    L10nKey.settingsAppearanceThemePresets,
  ),
  SettingsSearchEntry(
    _u,
    'appearance',
    'appearance.custom_surfaces',
    L10nKey.settingsAppearanceCustomizeSurfaces,
  ),
  SettingsSearchEntry(
    _u,
    'custom_surfaces',
    'appearance.prefs.syntax_theme',
    L10nKey.settingsPrefsSyntaxTheme,
  ),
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
    _dm,
    'default_models',
    'providers.default_provider',
    L10nKey.settingsAssistantsDefaultProvider,
    descriptionKey: L10nKey.settingsDefaultModelsGlobalHint,
  ),
  SettingsSearchEntry(
    _dm,
    'default_models',
    'providers.default_model',
    L10nKey.settingsAssistantsDefaultModel,
  ),
  SettingsSearchEntry(
    _dm,
    'default_models',
    'providers.thinking_levels',
    L10nKey.settingsDefaultModelsThinkingLevelsHeading,
    descriptionKey: L10nKey.settingsDefaultModelsThinkingLevelsHint,
  ),
  SettingsSearchEntry(
    _dm,
    'default_models',
    'providers.history_limit',
    L10nKey.settingsHistoryLimit,
    descriptionKey: L10nKey.settingsHistoryLimitHint,
  ),
  SettingsSearchEntry(
    _dm,
    'default_models',
    'providers.speech',
    L10nKey.settingsDefaultModelsSpeechHeading,
  ),
  SettingsSearchEntry(
    _dm,
    'default_models',
    'providers.stt',
    L10nKey.settingsDefaultModelsSttHeading,
    descriptionKey: L10nKey.settingsDefaultModelsSttHint,
  ),
  SettingsSearchEntry(
    _t,
    'prices',
    'trust.prices',
    L10nKey.settingsPricesHeading,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.workspace_dir',
    L10nKey.settingsAgentWorkspaceDir,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.permissions',
    L10nKey.settingsAgentPermissionsTitle,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.web_search',
    L10nKey.settingsAgentWebSearch,
  ),
  SettingsSearchEntry(_g, 'mcp', 'agent.mcp', L10nKey.settingsAgentMcpTitle),
  SettingsSearchEntry(
    _g,
    'mcp',
    'agent.mcp.registry',
    L10nKey.settingsAgentMcpRegistryOpen,
    disclosureId: SettingsDisclosureIds.mcpRegistry,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.phone_use',
    L10nKey.settingsAgentPhoneUse,
    descriptionKey: L10nKey.settingsAgentPhoneUseHint,
    platform: _and,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.android_battery',
    L10nKey.settingsSleepAndroidBattery,
    platform: _and,
  ),
  SettingsSearchEntry(_g, 'memory', 'agent.memory', L10nKey.memoryTitle),
  SettingsSearchEntry(
    _g,
    'memory',
    'agent.automations',
    L10nKey.automationsTitle,
  ),
  SettingsSearchEntry(_g, 'skills', 'agent.skills', L10nKey.skillsTitle),
  SettingsSearchEntry(
    _g,
    'skills',
    'agent.app_skills',
    L10nKey.skillsAppTitle,
    descriptionKey: L10nKey.skillsAppHint,
  ),
  SettingsSearchEntry(
    _d,
    'updates',
    'updates.current_version',
    L10nKey.settingsOtaCurrentVersion,
    descriptionKey: L10nKey.settingsOtaSectionSubtitle,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.export_chats',
    L10nKey.settingsStorageChatsDataLabel,
    descriptionKey: L10nKey.settingsStorageExportImportHint,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.export_settings',
    L10nKey.settingsStorageSettingsDataLabel,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.data_dir',
    L10nKey.settingsStorageDataDir,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.db_size',
    L10nKey.settingsStorageDbSize,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.erase_all',
    L10nKey.settingsStorageEraseAll,
    descriptionKey: L10nKey.settingsStorageEraseHint,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.diagnostic_log',
    L10nKey.settingsStorageAppLogTitle,
    descriptionKey: L10nKey.settingsStorageAppLogHint,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.diagnostic_log_clear',
    L10nKey.settingsStorageAppLogClear,
    disclosureId: SettingsDisclosureIds.diagnosticLog,
  ),
  SettingsSearchEntry(
    _d,
    'storage',
    'updates.file_manager',
    L10nKey.settingsStorageFileManagerTitle,
  ),
];

SettingsTab? _tabFromWire(String tab) => switch (tab) {
  'general' => SettingsTab.general,
  'appearance' => SettingsTab.appearance,
  'providers' => SettingsTab.providers,
  'default_models' => SettingsTab.defaultModels,
  'trust' => SettingsTab.trust,
  'agent' => SettingsTab.agent,
  'data' => SettingsTab.data,
  _ => null,
};

String _sectionKeyFromProjection(String tab, String sectionId) {
  if (tab == 'general') return 'general';
  if (tab == 'appearance') return 'appearance';
  final dot = sectionId.indexOf('.');
  return dot >= 0 ? sectionId.substring(dot + 1) : sectionId;
}

/// Derives searchable settings entries from Rust's [projection] plus UI-only anchors.
List<SettingsSearchEntry> settingsSearchEntries(
  EngineSettingsProjection projection,
) {
  final out = <SettingsSearchEntry>[];
  final seenAnchors = <String>{};
  for (final sec in projection.sections) {
    for (final row in sec.rows) {
      if (row.id == 'layout_mode') continue;
      final tab = _tabFromWire(row.tab);
      final labelKey = L10nKey.byKey[row.labelKey];
      if (tab == null || labelKey == null) continue;
      if (!seenAnchors.add(row.anchorKey)) continue;
      out.add(
        SettingsSearchEntry(
          tab,
          _sectionKeyFromProjection(row.tab, row.sectionId),
          row.anchorKey,
          labelKey,
          descriptionKey: row.descriptionKey == null
              ? null
              : L10nKey.byKey[row.descriptionKey!],
          platform: SettingsSearchPlatform.fromWire(row.platform),
        ),
      );
    }
  }
  for (final entry in _kUiOnlySearchEntries) {
    if (seenAnchors.add(entry.anchorKey)) {
      out.add(entry);
    }
  }
  return out;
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

/// Returns all visible settings on [tab] matching [query], ranked by:
/// 0 = exact label prefix, 1 = label substring, 2 = description substring.
List<SettingsSearchMatch> settingsMatchingEntries(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection,
  SettingsTab tab,
  String query, {
  bool Function(SettingsSearchPlatform platform)? isPlatformVisible,
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  final entries = settingsSearchEntries(projection);
  final scored = <(int, int, SettingsSearchMatch)>[];
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final visible = isPlatformVisible != null
        ? isPlatformVisible(e.platform)
        : e.platform.isVisibleOnCurrentPlatform;
    if (e.tab != tab || !visible) continue;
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

/// Whether [tab] matches [query] by its own name or any visible setting on it.
bool settingsTabMatches(
  BistreLocalizationController l10n,
  EngineSettingsProjection projection,
  (SettingsTab, L10nKey, BistreUiIcon) tab,
  String query, {
  bool Function(SettingsSearchPlatform platform)? isPlatformVisible,
}) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty || l10n.t(tab.$2).toLowerCase().contains(q)) return true;
  return settingsMatchingEntries(
    l10n,
    projection,
    tab.$1,
    q,
    isPlatformVisible: isPlatformVisible,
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
