import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Catalog key prefixes whose text belongs to each settings page; searching matches the page
/// name and every label on it.
const Map<SettingsTab, List<String>> settingsSearchPrefixes =
    <SettingsTab, List<String>>{
      SettingsTab.providers: <String>[
        'provider.',
        'settings.provider',
        'settings.model',
        'settings.default_models',
        'settings.history_limit',
        'settings.tab.providers',
        'settings.tab.default_models',
        'chat.reasoning_effort',
      ],
      SettingsTab.assistants: <String>[
        'settings.assistant',
        'settings.presets.',
        'settings.tab.assistants',
        'assistant.',
      ],
      SettingsTab.projects: <String>[
        'settings.projects',
        'settings.tab.projects',
      ],
      SettingsTab.appearance: <String>[
        'settings.appearance',
        'settings.prefs',
        'settings.desktop',
        'settings.profile',
        'settings.language',
        'settings.tab.appearance',
        'settings.tab.shortcuts',
        'shortcut.',
        'shortcuts.',
        'shell.theme.',
        'shell.layout.',
      ],
      SettingsTab.trust: <String>[
        'settings.trust',
        'settings.budget',
        'settings.prices',
        'settings.tab.trust',
      ],
      SettingsTab.agent: <String>[
        'settings.agent',
        'settings.sleep',
        'settings.tab.agent',
        'settings.tab.memory',
        'chat.persistent_mode',
        'memory.',
        'automations.',
        'skills.',
      ],
      SettingsTab.updates: <String>[
        'settings.ota',
        'settings.storage',
        'settings.sync',
        'settings.engine',
        'settings.updates',
        'settings.tab.updates',
      ],
    };

/// Whether [tab] matches the lower-cased query by its name or any label on it.
bool settingsTabMatches(
  BistreLocalizationController l10n,
  (SettingsTab, L10nKey, BistreUiIcon) tab,
  String q,
) {
  if (q.isEmpty || l10n.t(tab.$2).toLowerCase().contains(q)) return true;
  final prefixes = settingsSearchPrefixes[tab.$1] ?? const <String>[];
  return L10nKey.values.any(
    (k) =>
        prefixes.any(k.key.startsWith) && l10n.t(k).toLowerCase().contains(q),
  );
}

/// The settings on [tab] whose label matches [q] (short labels only, not hints), so the
/// results say which setting matched.
List<String> settingsMatchingLabels(
  BistreLocalizationController l10n,
  SettingsTab tab,
  String q,
) {
  if (q.isEmpty) return const <String>[];
  final prefixes = settingsSearchPrefixes[tab] ?? const <String>[];
  final out = <String>{};
  for (final k in L10nKey.values) {
    if (!prefixes.any(k.key.startsWith)) continue;
    final text = l10n.t(k);
    if (text.length > 48 || text.contains('{')) continue;
    if (text.toLowerCase().contains(q)) out.add(text);
    if (out.length == 3) break;
  }
  return out.toList();
}
