import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_rows.dart'
    show settingsDropdownOptions, settingsSegmentedOptions;

enum AgentSubTab { workspace, mcp, memory }

enum AppearanceSubTab { typography, profile, shortcuts }

enum UpdatesSubTab { updates, storage, sync }

const kAgentSubTabs = [
  (AgentSubTab.workspace, L10nKey.settingsSubtabAgentWorkspaceTools),
  (AgentSubTab.mcp, L10nKey.settingsSubtabAgentMcpRuntime),
  (AgentSubTab.memory, L10nKey.settingsSubtabAgentMemorySchedules),
];

const kAppearanceSubTabs = [
  (
    AppearanceSubTab.typography,
    L10nKey.settingsSubtabAppearanceTypographyTheme,
  ),
  (AppearanceSubTab.profile, L10nKey.settingsSubtabAppearanceProfileLanguage),
  (AppearanceSubTab.shortcuts, L10nKey.settingsTabShortcuts),
];

const kUpdatesSubTabs = [
  (UpdatesSubTab.updates, L10nKey.settingsSubtabUpdatesUpdates),
  (UpdatesSubTab.storage, L10nKey.settingsSubtabUpdatesStorageBackup),
  (UpdatesSubTab.sync, L10nKey.settingsSubtabUpdatesSync),
];

T? _resolve<T>(
  String? sec,
  String? anc,
  String prefix,
  T fallback,
  List<(T, String, String)> rules,
) {
  final a = anc ?? '';
  if (a.isNotEmpty) {
    for (final (tab, anchors, _) in rules) {
      if (anchors.contains(' $a ') ||
          (anchors.contains('*') &&
              anchors
                  .split(' ')
                  .any(
                    (p) =>
                        p.endsWith('*') &&
                        a.startsWith(p.substring(0, p.length - 1)),
                  ))) {
        return tab;
      }
    }
    if (a.startsWith(prefix)) return fallback;
  }
  if (sec != null && sec.isNotEmpty) {
    for (final (tab, _, secs) in rules) {
      if (secs.contains(' $sec ')) return tab;
    }
  }
  return null;
}

AgentSubTab? resolveAgentSubTab({String? sectionKey, String? anchorKey}) =>
    _resolve(sectionKey, anchorKey, 'agent.', AgentSubTab.workspace, const [
      (
        AgentSubTab.mcp,
        ' agent.mcp agent.mcp.* agent.keep_awake agent.windows_battery '
            'agent.unattended_policy agent.computer_use agent.phone_use '
            'agent.android_keep_ready agent.android_battery agent.termux ',
        ' mcp sleep runtime ',
      ),
      (
        AgentSubTab.memory,
        ' agent.memory agent.automations agent.skills agent.app_skills ',
        ' memory skills automations schedules ',
      ),
      (AgentSubTab.workspace, '', ' agent workspace tools '),
    ]);

AppearanceSubTab? resolveAppearanceSubTab({
  String? sectionKey,
  String? anchorKey,
}) => _resolve(
  sectionKey,
  anchorKey,
  'appearance.',
  AppearanceSubTab.typography,
  const [
    (
      AppearanceSubTab.shortcuts,
      ' appearance.shortcuts appearance.shortcuts.* ',
      ' shortcuts ',
    ),
    (
      AppearanceSubTab.profile,
      ' appearance.profile_name appearance.profile_avatar appearance.language ',
      ' profile language ',
    ),
    (AppearanceSubTab.typography, '', ' appearance more_display '),
  ],
);

UpdatesSubTab? resolveUpdatesSubTab({String? sectionKey, String? anchorKey}) =>
    _resolve(sectionKey, anchorKey, 'updates.', UpdatesSubTab.storage, const [
      (UpdatesSubTab.sync, ' updates.sync updates.sync.* ', ' sync '),
      (
        UpdatesSubTab.updates,
        ' updates.current_version updates.auto_check updates.channel updates.feed_url ',
        ' updates ',
      ),
      (UpdatesSubTab.storage, '', ' storage '),
    ]);

mixin SettingsSubTabMixin<W extends StatefulWidget, T> on State<W> {
  late T subTab = initialSubTab;
  int _lastNavSeq = -1;

  FolioController get subTabController;
  ScrollController get subTabScroll;
  T get initialSubTab;
  T? resolveSubTab({String? sectionKey, String? anchorKey});

  void syncSubTabTarget({bool fromInit = false}) {
    final c = subTabController;
    final seq = c.prefs.settingsNavigationSeq;
    final sec = c.pendingSettingsSectionKey;
    final anc = c.prefs.pendingSettingsAnchorKey;
    if (seq == _lastNavSeq && sec == null && anc == null) return;
    _lastNavSeq = seq;
    final next = resolveSubTab(sectionKey: sec, anchorKey: anc);
    if (next == null) return;
    if (sec != null) c.clearPendingSettingsSectionKey();
    if (next == subTab) return;
    if (fromInit) {
      subTab = next;
    } else if (mounted) {
      setState(() => subTab = next);
      if (anc == null &&
          subTabScroll.hasClients &&
          subTabScroll.position.pixels > 0) {
        subTabScroll.jumpTo(0.0);
      }
    }
  }

  void selectSubTab(T next) {
    if (subTab == next) return;
    setState(() => subTab = next);
    if (subTabScroll.hasClients && subTabScroll.position.pixels > 0) {
      subTabScroll.jumpTo(0.0);
    }
  }
}

class SettingsSubTabBar<T> extends StatelessWidget {
  const SettingsSubTabBar({
    super.key,
    required this.keyPrefix,
    required this.options,
    required this.selected,
    required this.onSelected,
    required this.semanticsLabel,
  });

  final String keyPrefix;
  final List<(T, L10nKey)> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final style = BistreTypography.captionMeta(
      theme.inkPrimary,
      config: theme.typography,
    );
    var needed = 8.0 + (options.length - 1) * 2.0;
    for (final (_, k) in options) {
      needed +=
          measureSingleLineWidth(
            l10n.t(k),
            style,
            textDirection: dir,
            textScaler: scaler,
          ) +
          20.0;
    }
    return Semantics(
      container: true,
      label: semanticsLabel,
      child: LayoutBuilder(
        builder: (context, c) => Align(
          alignment: AlignmentDirectional.centerStart,
          child: needed > (c.maxWidth.isFinite ? c.maxWidth : double.infinity)
              ? BistreDropdown<T>(
                  key: ValueKey('${keyPrefix}_subtab_dropdown'),
                  alignStart: true,
                  semanticsLabel: semanticsLabel,
                  selected: selected,
                  onSelected: onSelected,
                  options: settingsDropdownOptions(l10n, options),
                )
              : BistreSegmentedControl<T>(
                  key: ValueKey('${keyPrefix}_subtab_segmented'),
                  selected: selected,
                  onSelected: onSelected,
                  options: settingsSegmentedOptions(l10n, options),
                ),
        ),
      ),
    );
  }
}
