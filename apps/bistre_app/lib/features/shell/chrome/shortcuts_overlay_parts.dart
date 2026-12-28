import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shared/settings_rows.dart'
    show buildSettingsLedgerFilter;
import '../controller/folio_controller.dart';
import 'global_search_hit_card.dart';

export '../../../design/layout/fuzzy_search.dart'
    show buildFuzzyHighlightedLabel;

/// Surface groups for the keyboard shortcuts navigation rail and filter dropdown.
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

/// Returns the surface [ShortcutSection] group for a canonical shortcut [actionId].
ShortcutSection shortcutSectionForAction(String actionId) => switch (actionId) {
  'palette' ||
  'sidebar' ||
  'find_in_chat' ||
  'search' ||
  'focus_next' ||
  'focus_prev' ||
  'list_navigate' ||
  'activate' => ShortcutSection.navigation,
  'toggle_plan_mode' ||
  'jump_prompt' ||
  'stop_reply' => ShortcutSection.composer,
  'new_chat' => ShortcutSection.conversation,
  _ => ShortcutSection.window,
};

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

/// Expands a shortcut chord into searchable alias tokens (e.g. `Esc` -> `escape`, `↑+↓` -> `up down`).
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
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  mainAxisSize: MainAxisSize.min,
  children: [
    if (showTopDivider)
      const Padding(
        padding: EdgeInsetsDirectional.only(top: 6),
        child: FolioDivider(),
      ),
    BistreSpacing.steb(16, showTopDivider ? 10 : 8, 16, 4).pad(
      bistreRow([
        InkText(
          label,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkMuted,
          isHeader: true,
          singleLine: true,
        ).exp,
        const SizedBox(width: 8),
        InkText.caption(
          '$count',
          color: theme.inkMuted,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
          singleLine: true,
        ),
      ], max: true),
    ),
  ],
);

/// Builds the full live shortcut directory using [ctrl.shortcutFor] so any user
/// rebindings in Settings appear immediately.
List<ShortcutDirectoryEntry> buildShortcutDirectory({
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
}) {
  ShortcutDirectoryEntry item(
    String id,
    ShortcutSection section,
    BistreUiIcon icon,
    L10nKey labelKey,
    String combo, {
    VoidCallback? onRun,
  }) => ShortcutDirectoryEntry(
    id: id,
    section: section,
    icon: icon,
    label: l10n.t(labelKey),
    combo: combo,
    onRun: onRun,
  );

  return <ShortcutDirectoryEntry>[
    item(
      'palette',
      ShortcutSection.navigation,
      BistreUiIcon.sliders,
      L10nKey.shortcutPalette,
      ctrl.shortcutFor('palette'),
      onRun: ctrl.toggleCommandPalette,
    ),
    item(
      'sidebar',
      ShortcutSection.navigation,
      BistreUiIcon.sidebar,
      L10nKey.shortcutSidebar,
      ctrl.shortcutFor('sidebar'),
      onRun: onToggleSidebar,
    ),
    item(
      'find_in_chat',
      ShortcutSection.navigation,
      BistreUiIcon.search,
      L10nKey.shortcutFindInChat,
      ctrl.shortcutFor('find_in_chat'),
      onRun: onTriggerFindInChat,
    ),
    item(
      'search',
      ShortcutSection.navigation,
      BistreUiIcon.chat,
      L10nKey.shortcutSearch,
      ctrl.shortcutFor('search'),
      onRun: onTriggerSearch,
    ),
    item(
      'focus_next',
      ShortcutSection.navigation,
      BistreUiIcon.chevronEnd,
      L10nKey.shortcutFocusNext,
      'Tab',
    ),
    item(
      'focus_prev',
      ShortcutSection.navigation,
      BistreUiIcon.chevronStart,
      L10nKey.shortcutFocusPrev,
      'Shift+Tab',
    ),
    item(
      'list_navigate',
      ShortcutSection.navigation,
      BistreUiIcon.chevronDown,
      L10nKey.shortcutListNavigate,
      '↑+↓',
    ),
    item(
      'activate',
      ShortcutSection.navigation,
      BistreUiIcon.check,
      L10nKey.shortcutActivate,
      'Enter',
    ),
    item(
      'toggle_plan_mode',
      ShortcutSection.composer,
      BistreUiIcon.think,
      L10nKey.shortcutTogglePlanMode,
      ctrl.shortcutFor('toggle_plan_mode'),
      onRun: () => unawaited(
        ctrl.threadController.setActiveThreadMode(
          ctrl.activeThreadMode == 'plan' ? 'act' : 'plan',
        ),
      ),
    ),
    item(
      'jump_prompt',
      ShortcutSection.composer,
      BistreUiIcon.arrowBack,
      L10nKey.shortcutJumpPrompt,
      ctrl.shortcutFor('jump_prompt'),
      onRun: ctrl.jumpToPreviousUserPrompt,
    ),
    item(
      'stop_reply',
      ShortcutSection.composer,
      BistreUiIcon.stop,
      L10nKey.shortcutStopReply,
      ctrl.shortcutFor('stop_reply'),
      onRun: ctrl.isStreaming
          ? () => unawaited(ctrl.composerDraftController.cancelStreaming())
          : null,
    ),
    item(
      'new_chat',
      ShortcutSection.conversation,
      BistreUiIcon.newChat,
      L10nKey.shortcutNewFolio,
      ctrl.shortcutFor('new_chat'),
      onRun: () => unawaited(ctrl.createNewFolio()),
    ),
    item(
      'settings',
      ShortcutSection.window,
      BistreUiIcon.settings,
      L10nKey.shortcutSettings,
      ctrl.shortcutFor('settings'),
      onRun: ctrl.openSettings,
    ),
    item(
      'theme',
      ShortcutSection.window,
      BistreUiIcon.sun,
      L10nKey.shortcutTheme,
      ctrl.shortcutFor('theme'),
      onRun: ctrl.toggleTheme,
    ),
    item(
      'shortcuts',
      ShortcutSection.window,
      BistreUiIcon.keyboard,
      L10nKey.shortcutShortcuts,
      ctrl.shortcutFor('shortcuts'),
      onRun: ctrl.closeShortcutsOverlay,
    ),
    item(
      'escape',
      ShortcutSection.window,
      BistreUiIcon.close,
      L10nKey.shortcutEscape,
      'Esc',
      onRun: ctrl.closeShortcutsOverlay,
    ),
  ];
}

/// Vertical desktop section rail (`bgSurface`) with tabular counts and a flush
/// `2 px` directional start-edge selection bar (`accentBrass`, or `borderControl` in High Contrast).
class ShortcutsSectionRail extends StatelessWidget {
  const ShortcutsSectionRail({
    super.key,
    required this.selected,
    required this.counts,
    required this.onSelected,
  });

  final ShortcutSection selected;
  final Map<ShortcutSection, int> counts;
  final ValueChanged<ShortcutSection> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return ColoredBox(
      color: theme.bgSurface,
      child: SizedBox(
        width: 184,
        child: SingleChildScrollView(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: BistreSpacing.s8,
            vertical: BistreSpacing.s12,
          ),
          child: bistreColumn([
            for (final sec in ShortcutSection.values)
              _buildRailRow(context, theme, l10n, sec),
          ], spacing: 2),
        ),
      ),
    );
  }

  Widget _buildRailRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    ShortcutSection sec,
  ) {
    final active = sec == selected;
    final label = shortcutSectionLabel(l10n, sec);
    final count = counts[sec] ?? 0;
    return BistreInteractive(
      key: ValueKey<String>('shortcuts_rail_${sec.name}'),
      semanticsLabel: joinSemanticsLabel(label, '$count'),
      selected: active,
      onTap: () => onSelected(sec),
      builder: (_, hovered, focused) {
        final railColor = theme.reducedEffects
            ? theme.borderControl
            : theme.accentBrass;
        final fill = active
            ? BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.09),
                theme.bgSurface,
              )
            : (hovered ? theme.hoverTint : null);
        return Stack(
          children: [
            DecoratedBox(
              decoration: bistreBox(color: fill, radius: BistreRadius.control),
              child: BistreSpacing.xy(10, 9).pad(
                bistreRow([
                  InkText.compact(
                    label,
                    color: active ? theme.inkPrimary : theme.inkSecondary,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    singleLine: true,
                  ).exp,
                  const SizedBox(width: BistreSpacing.s8),
                  InkText.caption(
                    '$count',
                    color: active ? railColor : theme.inkMuted,
                    tabularFigures: true,
                    textDirection: TextDirection.ltr,
                    singleLine: true,
                  ),
                ], max: true),
              ),
            ),
            if (active || hovered || focused)
              PositionedDirectional(
                start: 0,
                top: 6,
                bottom: 6,
                width: 2,
                child: ColoredBox(
                  color: active || focused
                      ? railColor
                      : railColor.withValues(alpha: 0.65),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Compact vertical searchable dropdown section filter for Settings and narrow overlays.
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

/// Single shortcut row with flush hairline styling, fuzzy match highlight,
/// and live engraved keycap highlight.
Widget buildShortcutDirectoryRow({
  required BuildContext context,
  required BistreThemeData theme,
  required ShortcutDirectoryEntry entry,
  required bool isSelected,
  required bool showHeader,
  required bool showTopDivider,
  required String sectionLabel,
  required int sectionCount,
  required String query,
  required GlobalKey itemKey,
  required GlobalKey tileKey,
  required VoidCallback onHoverEnter,
  required VoidCallback onTap,
}) {
  final phone = isPhoneWidth(context);
  final compactWrap =
      phone ||
      MediaQuery.sizeOf(context).width <= 380 ||
      textScaleOf(context) >= 1.25;
  final keycaps = BistreKeycapGroup(
    combo: entry.combo,
    highlighted: isSelected,
    query: query,
    compact: phone,
    wrap: compactWrap,
    reduceMotionOverride: theme.reducedEffects,
  );
  final labelRow = bistreRow([
    entry.icon.glyph(
      14,
      isSelected
          ? (theme.reducedEffects ? theme.inkPrimary : theme.accentBrass)
          : theme.inkSecondary,
    ),
    const SizedBox(width: 10),
    buildFuzzyHighlightedLabel(
      context: context,
      theme: theme,
      text: entry.label,
      query: query,
      isSelected: isSelected,
      singleLine: !compactWrap,
    ).exp,
  ], max: true);

  return Column(
    key: itemKey,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (showHeader)
        buildEditorialSectionHeader(
          theme: theme,
          label: sectionLabel,
          count: sectionCount,
          showTopDivider: showTopDivider,
        ),
      buildPaletteTile(
        tileKey: tileKey,
        theme: theme,
        semanticsLabel: joinSemanticsLabel(entry.label, entry.combo),
        isSelected: isSelected,
        externalSelectionHighlight: true,
        flush: true,
        onHoverEnter: onHoverEnter,
        onTap: onTap,
        padding: BistreSpacing.xy(16, 9),
        child: compactWrap
            ? bistreColumn([
                labelRow,
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: keycaps,
                ),
              ], spacing: 6)
            : bistreRow([
                labelRow.exp,
                const SizedBox(width: 12),
                keycaps,
              ], max: true),
      ),
    ],
  );
}
