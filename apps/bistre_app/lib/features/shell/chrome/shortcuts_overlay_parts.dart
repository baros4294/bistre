import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shared/settings_rows.dart'
    show buildSettingsLedgerFilter;
import '../controller/folio_controller.dart';
import 'palette_modal_frame.dart';

export '../../../design/layout/fuzzy_search.dart'
    show buildFuzzyHighlightedLabel;

/// Surface groups for the keyboard shortcuts filter dropdown.
enum ShortcutSection { all, navigation, composer, conversation, window }

/// One searchable entry in the Keyboard Shortcuts Overlay directory.
@immutable
class ShortcutDirectoryEntry {
  const ShortcutDirectoryEntry({
    required this.id,
    required this.section,
    required this.icon,
    required this.label,
    required this.combo,
    this.onRun,
  });

  final String id;
  final ShortcutSection section;
  final BistreUiIcon icon;
  final String label;
  final String combo;
  final VoidCallback? onRun;
}

class _Spec {
  const _Spec(this.id, this.icon, this.label, [this.fixed]);

  final String id;
  final BistreUiIcon icon;
  final L10nKey label;
  final String? fixed;
}

const Map<ShortcutSection, List<_Spec>> _kSectionSpecs = {
  ShortcutSection.navigation: [
    _Spec('palette', BistreUiIcon.sliders, L10nKey.shortcutPalette),
    _Spec('sidebar', BistreUiIcon.sidebar, L10nKey.shortcutSidebar),
    _Spec('find_in_chat', BistreUiIcon.search, L10nKey.shortcutFindInChat),
    _Spec('search', BistreUiIcon.chat, L10nKey.shortcutSearch),
    _Spec(
      'focus_next',
      BistreUiIcon.chevronEnd,
      L10nKey.shortcutFocusNext,
      'Tab',
    ),
    _Spec(
      'focus_prev',
      BistreUiIcon.chevronStart,
      L10nKey.shortcutFocusPrev,
      'Shift+Tab',
    ),
    _Spec(
      'list_navigate',
      BistreUiIcon.chevronDown,
      L10nKey.shortcutListNavigate,
      '↑+↓',
    ),
    _Spec('activate', BistreUiIcon.check, L10nKey.shortcutActivate, 'Enter'),
  ],
  ShortcutSection.composer: [
    _Spec(
      'toggle_plan_mode',
      BistreUiIcon.think,
      L10nKey.shortcutTogglePlanMode,
    ),
    _Spec('jump_prompt', BistreUiIcon.arrowBack, L10nKey.shortcutJumpPrompt),
    _Spec('stop_reply', BistreUiIcon.stop, L10nKey.shortcutStopReply),
  ],
  ShortcutSection.conversation: [
    _Spec('new_chat', BistreUiIcon.newChat, L10nKey.shortcutNewFolio),
  ],
  ShortcutSection.window: [
    _Spec('settings', BistreUiIcon.settings, L10nKey.shortcutSettings),
    _Spec('theme', BistreUiIcon.sun, L10nKey.shortcutTheme),
    _Spec('shortcuts', BistreUiIcon.keyboard, L10nKey.shortcutShortcuts),
    _Spec('escape', BistreUiIcon.close, L10nKey.shortcutEscape, 'Esc'),
  ],
};

/// Returns the surface [ShortcutSection] group for a canonical shortcut [actionId].
ShortcutSection shortcutSectionForAction(String actionId) {
  for (final entry in _kSectionSpecs.entries) {
    if (entry.value.any((s) => s.id == actionId)) return entry.key;
  }
  return ShortcutSection.window;
}

/// Returns the localized label for [section].
String shortcutSectionLabel(
  BistreLocalizationController l10n,
  ShortcutSection section,
) => switch (section) {
  ShortcutSection.all => l10n.t(L10nKey.shortcutsSectionAll),
  ShortcutSection.navigation => l10n.t(L10nKey.shortcutsSectionNavigation),
  ShortcutSection.composer => l10n.t(L10nKey.shortcutsSectionComposer),
  ShortcutSection.conversation => l10n.t(L10nKey.shortcutsSectionConversation),
  ShortcutSection.window => l10n.t(L10nKey.shortcutsSectionWindow),
};

/// Counts items per [ShortcutSection], with [ShortcutSection.all] holding the total.
Map<ShortcutSection, int> shortcutSectionCounts<T>(
  Iterable<T> items,
  ShortcutSection Function(T) sectionOf,
) {
  final counts = <ShortcutSection, int>{
    for (final s in ShortcutSection.values) s: 0,
  };
  var total = 0;
  for (final item in items) {
    total++;
    final sec = sectionOf(item);
    counts[sec] = (counts[sec] ?? 0) + 1;
  }
  counts[ShortcutSection.all] = total;
  return counts;
}

/// Expands a shortcut chord into searchable alias tokens.
String shortcutChordSearchAliases(String combo) {
  final buf = StringBuffer(combo.replaceAll('+', ' '));
  final lower = combo.toLowerCase();
  if (lower.contains('esc')) buf.write(' escape');
  if (lower.contains('enter')) buf.write(' return');
  if (lower.contains('ctrl')) buf.write(' control cmd');
  if (combo.contains('↑')) buf.write(' up arrowup alt+up');
  if (combo.contains('↓')) buf.write(' down arrowdown alt+down');
  return buf.toString();
}

/// Builds a `1 px` horizontal divider, section heading, and right-aligned tabular count.
Widget buildEditorialSectionHeader({
  required BistreThemeData theme,
  required String label,
  required int count,
  required bool showTopDivider,
}) => bistreColumn([
  if (showTopDivider) BistreSpacing.only(t: 6).pad(const FolioDivider()),
  BistreSpacing.steb(16, showTopDivider ? 10 : 8, 16, 4).pad(
    bistreRow(
      [
        InkText(
          label,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkSecondary,
          isHeader: true,
          singleLine: true,
        ).exp,
        InkText.caption(
          '$count',
          color: theme.inkMuted,
          fontWeight: FontWeight.w500,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
          singleLine: true,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    ),
  ),
]);

/// Builds the live shortcut directory using [ctrl.settingsController.shortcutFor] so custom
/// rebindings in Settings appear immediately.
List<ShortcutDirectoryEntry> buildShortcutDirectory({
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
}) {
  final actions = <String, VoidCallback?>{
    'palette': ctrl.settingsController.toggleCommandPalette,
    'sidebar': onToggleSidebar,
    'find_in_chat': onTriggerFindInChat,
    'search': onTriggerSearch,
    'toggle_plan_mode': () => unawaited(
      ctrl.threadController.setActiveThreadMode(
        ctrl.activeThreadMode == 'plan' ? 'act' : 'plan',
      ),
    ),
    'jump_prompt': ctrl.branchCompareController.jumpToPreviousUserPrompt,
    'stop_reply': ctrl.isStreaming
        ? () => unawaited(ctrl.composerDraftController.cancelStreaming())
        : null,
    'new_chat': () => unawaited(ctrl.threadController.createNewFolio()),
    'settings': ctrl.settingsController.openSettings,
    'theme': ctrl.toggleTheme,
    'shortcuts': ctrl.settingsController.closeShortcutsOverlay,
    'escape': ctrl.settingsController.closeShortcutsOverlay,
  };
  return <ShortcutDirectoryEntry>[
    for (final entry in _kSectionSpecs.entries)
      for (final spec in entry.value)
        ShortcutDirectoryEntry(
          id: spec.id,
          section: entry.key,
          icon: spec.icon,
          label: l10n.t(spec.label),
          combo: spec.fixed ?? ctrl.settingsController.shortcutFor(spec.id),
          onRun: actions[spec.id],
        ),
  ];
}

/// Compact vertical searchable dropdown section filter for Settings and overlays.
Widget buildCompactSectionFilter({
  Key key = const ValueKey<String>('shortcuts_compact_section_filter'),
  required BistreLocalizationController l10n,
  required ShortcutSection selected,
  required Map<ShortcutSection, int> counts,
  required bool reduceMotionOverride,
  required ValueChanged<ShortcutSection> onSelected,
  bool fullWidth = true,
}) => buildSettingsLedgerFilter<ShortcutSection>(
  key: key,
  selected: selected,
  fullWidth: fullWidth,
  reduceMotionOverride: reduceMotionOverride,
  semanticsLabel: l10n.t(L10nKey.shortcutsOverlayTitle),
  searchPlaceholder: l10n.t(L10nKey.shortcutsSearchPlaceholder),
  onSelected: onSelected,
  options: [
    for (final sec in ShortcutSection.values)
      BistreDropdownOption<ShortcutSection>(
        value: sec,
        label: shortcutSectionLabel(l10n, sec),
        badge: '${counts[sec] ?? 0}',
      ),
  ],
);

/// Single shortcut row with rounded-rectangle selection fill, fuzzy match
/// highlight, and engraved keycap group.
Widget buildShortcutDirectoryRow({
  required BuildContext context,
  required BistreThemeData theme,
  required ShortcutDirectoryEntry entry,
  required bool isSelected,
  required String query,
  required VoidCallback onHoverEnter,
  required VoidCallback onTap,
  bool reduceMotionOverride = false,
}) {
  final phone = isPhoneWidth(context);
  final compactWrap =
      phone ||
      MediaQuery.sizeOf(context).width <= 380 ||
      textScaleOf(context) >= 1.25;
  return PaletteActionRow(
    icon: entry.icon,
    iconColor: isSelected
        ? (theme.reducedEffects ? theme.inkPrimary : theme.accentBrass)
        : theme.inkSecondary,
    label: entry.label,
    semanticsLabel: joinSemanticsLabel(entry.label, entry.combo),
    query: query,
    isSelected: isSelected,
    stackTrailing: compactWrap,
    trailing: BistreKeycapGroup(
      combo: entry.combo,
      highlighted: isSelected,
      query: query,
      compact: phone,
      wrap: compactWrap,
      reduceMotionOverride: reduceMotionOverride || theme.reducedEffects,
    ),
    onHoverEnter: onHoverEnter,
    onTap: onTap,
  );
}
