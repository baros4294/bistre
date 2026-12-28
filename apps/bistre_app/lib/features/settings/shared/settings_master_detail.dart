import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Vertical drill-down row inside a [BistreSettingsSection]: optional leading icon,
/// label, optional muted description, and trailing `chevronEnd` (zero nested card borders).
class SettingsDrilldownRow extends StatelessWidget {
  const SettingsDrilldownRow({
    super.key,
    required this.label,
    required this.onTap,
    this.description,
    this.icon,
    this.anchorKey,
  });

  final String label;
  final String? description, anchorKey;
  final BistreUiIcon? icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final tile = buildSettingsHoverTile(
      label: label,
      borderRadius: BorderRadius.zero,
      onTap: onTap,
      builder: (_, hovered) => bistrePanel(
        hovered ? theme.hoverTint : null,
        padding: BistreSpacing.xy(
          icon == null ? BistreSpacing.s4 : BistreSpacing.s16,
          13,
        ),
        child: bistreRow(
          [
            if (icon case final lead?)
              SizedBox.square(
                dimension: 20,
                child: lead.glyph(16, theme.inkSecondary).centered,
              ),
            bistreColumn(
              [
                InkText.compact(
                  label,
                  color: theme.inkPrimary,
                  fontWeight: FontWeight.w500,
                ),
                if (description != null && description!.isNotEmpty)
                  InkText.caption(description!, color: theme.inkMuted),
              ],
              spacing: 2,
              start: true,
            ).exp,
            BistreUiIcon.chevronEnd.glyph(14, theme.inkMuted),
          ],
          spacing: BistreSpacing.s12,
          max: true,
        ),
      ).constrain(minHeight: minTapTarget),
    );
    return anchorKey == null
        ? tile
        : BistreSettingAnchor(anchorKey: anchorKey!, child: tile);
  }
}

/// Shared hover + press-feedback + keyboard-accessible row wrapper for Settings items.
Widget buildSettingsHoverTile({
  Key? key,
  FocusNode? focusNode,
  required String label,
  required VoidCallback onTap,
  required Widget Function(BuildContext context, bool hovered) builder,
  BorderRadius borderRadius = BistreRadius.control,
  bool? selected,
  bool? excludeSemantics,
  String? semanticsValue,
  bool repaintBoundary = false,
}) {
  final tile = BistreInteractive(
    key: key,
    focusNode: focusNode,
    semanticsLabel: label,
    selected: selected,
    excludeSemantics: excludeSemantics,
    semanticsValue: semanticsValue,
    insetFocusRing: borderRadius == BorderRadius.zero,
    focusBorderRadius: borderRadius.topLeft.x,
    onTap: onTap,
    builder: (ctx, hovered, _) => builder(ctx, hovered),
  );
  return repaintBoundary ? RepaintBoundary(child: tile) : tile;
}

/// Shared selectable option row with hover/press feedback, keyboard activation, and check mark.
Widget buildSettingsOptionTile(
  BuildContext context, {
  required String label,
  required bool selected,
  required VoidCallback onTap,
  bool highlighted = false,
  Widget? leading,
  bool compact = false,
  bool cardRow = false,
  double? minHeight,
}) {
  final theme = BistreTheme.of(context);
  final selectedFill = cardRow
      ? BistreHsv.blendOver(
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.12 : 0.07),
          theme.bgElevated,
        )
      : theme.hoverTint;
  final pad = cardRow
      ? BistreSpacing.xy(BistreSpacing.s16, 11)
      : (compact ? BistreSpacing.xy(8, 6) : BistreSpacing.xy(10, 7));
  final targetH =
      minHeight ?? (cardRow ? (isTouchPlatform ? 44.0 : 40.0) : minTapTarget);
  return buildSettingsHoverTile(
    label: label,
    selected: selected,
    borderRadius: cardRow ? BorderRadius.zero : BistreRadius.control,
    onTap: onTap,
    builder: (_, hovered) => bistrePanel(
      selected
          ? selectedFill
          : (highlighted || hovered ? theme.hoverTint : null),
      radius: cardRow ? BorderRadius.zero : BistreRadius.control,
      child: pad.pad(
        bistreRow([
          if (leading case final lead?) ...[lead, const SizedBox(width: 8)],
          InkText(
            label,
            role: compact ? InkTextRole.captionMeta : InkTextRole.bodyCompact,
            color: selected ? theme.inkPrimary : theme.inkSecondary,
            fontWeight: selected && cardRow ? FontWeight.w600 : null,
            maxLines: compact ? 1 : null,
            overflow: compact ? TextOverflow.ellipsis : null,
          ).exp,
          if (selected) const BistreIcon.accent(BistreUiIcon.check, size: 13),
        ], max: true),
      ),
    ).constrain(minHeight: targetH),
  );
}

/// Renders a list of master-pane entities as a card section on phones or spaced tiles on desktop.
List<Widget> buildSettingsEntityList<T>(
  Iterable<T> items, {
  required bool phone,
  required Widget Function(T item, bool cardRow) itemBuilder,
}) {
  if (phone) {
    return [
      BistreSettingsSection(
        children: [for (final item in items) itemBuilder(item, true)],
      ),
    ];
  }
  return [
    for (final item in items) ...[
      itemBuilder(item, false),
      const SizedBox(height: 4),
    ],
  ];
}

/// Shared master-list tile for Settings master-detail views (such as Providers).
class SettingsEntityTile extends StatelessWidget {
  const SettingsEntityTile({
    super.key,
    required this.label,
    required this.leading,
    required this.selected,
    required this.onTap,
    this.subtitle = '',
    this.muted = false,
    this.trailing,
    this.cardRow = false,
    this.suppressActiveChrome = false,
  });

  final String label, subtitle;
  final Widget leading;
  final Widget? trailing;
  final bool selected, muted, cardRow, suppressActiveChrome;
  final VoidCallback onTap;

  BoxDecoration _decoration(BistreThemeData theme, bool hovered) {
    final showCardChrome = !cardRow && selected && !suppressActiveChrome;
    final fill = cardRow
        ? (hovered ? theme.hoverTint : null)
        : (showCardChrome
              ? theme.bgElevated
              : (!selected && hovered ? theme.hoverTint : null));
    return BoxDecoration(
      color: fill,
      borderRadius: cardRow ? BorderRadius.zero : BistreRadius.card,
      border: showCardChrome && theme.reducedEffects
          ? Border.all(color: theme.borderControl)
          : null,
    );
  }

  Widget _buildRow(BistreThemeData theme) {
    final strong = selected || cardRow;
    final showRubric = !cardRow && selected && !suppressActiveChrome;
    return bistreRow([
      if (showRubric) ...[
        SizedBox(
          width: 2.5,
          height: 18,
          child: bistrePanel(theme.accentBrass, radius: BistreRadius.tiny),
        ),
        const SizedBox(width: 8.5),
      ] else if (!cardRow && selected)
        const SizedBox(width: 11),
      leading,
      const SizedBox(width: 10),
      bistreColumn([
        InkText(
          label,
          role: strong ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
          color: muted ? theme.inkMuted : theme.inkPrimary,
          singleLine: true,
        ),
        if (subtitle.isNotEmpty) InkText.caption(subtitle, singleLine: true),
      ], start: true).exp,
      if (trailing case final trailing?) ...[
        const SizedBox(width: 8),
        trailing,
      ],
      if (cardRow) ...[
        const SizedBox(width: 8),
        BistreUiIcon.chevronEnd.glyph(13, theme.inkMuted),
      ],
    ], max: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return buildSettingsHoverTile(
      label: label,
      selected: selected,
      borderRadius: cardRow ? BorderRadius.zero : BistreRadius.card,
      repaintBoundary: true,
      onTap: onTap,
      builder: (_, hovered) => DecoratedBox(
        decoration: _decoration(theme, hovered),
        child: BistreSpacing.xy(
          cardRow ? BistreSpacing.s16 : 10,
          cardRow ? 12 : 9,
        ).pad(_buildRow(theme)),
      ).constrain(minHeight: minTapTarget),
    );
  }
}

/// Inline collapsible section for single-expand continuous scrolling Settings menus.
/// Renders a hairline-separated header row with a rotating [VSyncDisclosureChevron]
/// and reveals [child] in place via [DisclosureReveal] without nested Back subpages.
class SettingsExpandableSection extends StatelessWidget {
  const SettingsExpandableSection({
    super.key,
    this.headerKey,
    required this.label,
    required this.expanded,
    required this.onToggle,
    required this.child,
    this.description,
    this.icon,
    this.anchorKey,
    this.reduceMotionOverride = false,
  });

  final Key? headerKey;
  final String label;
  final String? description, anchorKey;
  final BistreUiIcon? icon;
  final bool expanded, reduceMotionOverride;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final header = buildSettingsHoverTile(
      key: headerKey,
      label: label,
      selected: expanded,
      excludeSemantics: false,
      borderRadius: BorderRadius.zero,
      onTap: onToggle,
      builder: (_, hovered) => Stack(
        children: [
          bistrePanel(
            hovered
                ? theme.hoverTint
                : (expanded
                      ? theme.accentBrass.withValues(
                          alpha: theme.isDark ? 0.08 : 0.05,
                        )
                      : null),
            padding: BistreSpacing.xy(
              icon == null ? BistreSpacing.s4 : BistreSpacing.s16,
              13,
            ),
            child: bistreRow(
              [
                if (icon case final lead?)
                  SizedBox.square(
                    dimension: 20,
                    child: lead
                        .glyph(16, expanded ? railColor : theme.inkSecondary)
                        .centered,
                  ),
                bistreColumn(
                  [
                    InkText.compact(
                      label,
                      color: theme.inkPrimary,
                      fontWeight: FontWeight.w600,
                      isHeader: true,
                    ),
                    if (description != null && description!.isNotEmpty)
                      InkText.caption(description!, color: theme.inkMuted),
                  ],
                  spacing: 2,
                  start: true,
                ).exp,
                VSyncDisclosureChevron(
                  open: expanded,
                  vertical: true,
                  size: 14,
                  color: expanded ? railColor : theme.inkMuted,
                  reduceMotionOverride: reduceMotionOverride,
                ),
              ],
              spacing: BistreSpacing.s12,
              max: true,
            ),
          ).constrain(minHeight: minTapTarget),
          if (expanded)
            PositionedDirectional(
              start: 0,
              top: 6,
              bottom: 6,
              width: 2.5,
              child: ColoredBox(color: railColor),
            ),
        ],
      ),
    );
    final section = bistreColumn([
      header,
      DisclosureReveal(
        open: expanded,
        reduceMotionOverride: reduceMotionOverride,
        childBuilder: (_) => Padding(
          padding: const EdgeInsetsDirectional.only(top: 12, bottom: 16),
          child: child,
        ),
      ),
    ], max: true);
    return anchorKey == null
        ? section
        : BistreSettingAnchor(anchorKey: anchorKey!, child: section);
  }
}
