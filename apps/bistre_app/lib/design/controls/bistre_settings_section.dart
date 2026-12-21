import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_settings_anchor.dart';

export 'bistre_settings_anchor.dart';

/// Responsive horizontal page padding for settings views: `16 dp` on phones (`< 720 dp`) so
/// segmented controls and input rows keep generous breathing room, `28 dp` on desktop.
EdgeInsetsDirectional settingsPagePadding(
  BuildContext context, {
  double top = 22,
  double bottom = 36,
}) {
  final horizontal = isPhoneWidth(context) ? 16.0 : 28.0;
  return EdgeInsetsDirectional.fromSTEB(horizontal, top, horizontal, bottom);
}

/// Shared Settings page and subpage title exposing `Semantics(header: true)` and optional
/// programmatic focus handoff (`skipTraversal: true` so Tab order stays uncluttered).
class SettingsPageHeader extends StatelessWidget {
  const SettingsPageHeader({
    super.key,
    required this.title,
    this.role = InkTextRole.titleLarge,
    this.color,
    this.maxLines,
    this.overflow,
    this.focusNode,
  });

  final String title;
  final InkTextRole role;
  final Color? color;
  final int? maxLines;
  final TextOverflow? overflow;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final heading = Semantics(
      header: true,
      child: InkText(
        title,
        role: role,
        color: color,
        maxLines: maxLines,
        overflow: overflow,
      ),
    );
    final node = focusNode;
    if (node == null) return heading;
    return Focus(focusNode: node, skipTraversal: true, child: heading);
  }
}

Widget _buildSectionHeading(
  BistreThemeData theme,
  String title,
  String? subtitle,
) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    SettingsPageHeader(title: title, role: InkTextRole.titleMedium),
    if (subtitle != null && subtitle.isNotEmpty) ...[
      const SizedBox(height: 3),
      InkText(subtitle, role: InkTextRole.captionMeta, color: theme.inkMuted),
    ],
  ],
);

/// Spacious vertical settings card & section header enforcing consistent Studio Atelier rhythm.
class BistreSettingsSection extends StatelessWidget {
  const BistreSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    this.anchorKey,
    required this.children,
  });

  /// Empty when the page title above already names the card (no heading repeats it).
  final String title;
  final String? subtitle;
  final String? anchorKey;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final section = RepaintBoundary(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty) ...[
            _buildSectionHeading(theme, title, subtitle),
            const SizedBox(height: BistreSpacing.s12),
          ],
          FolioSurface(
            tone: FolioTone.elevated,
            padding: EdgeInsetsDirectional.zero,
            borderRadius: 12,
            boxShadow: theme.cardShadow,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0) const FolioDivider(),
                    children[i],
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
    if (anchorKey == null) return section;
    return BistreSettingAnchor(
      anchorKey: anchorKey!,
      borderRadius: BorderRadius.circular(12),
      child: section,
    );
  }
}

/// Row-level lazy sliver counterpart to [BistreSettingsSection] for `CustomScrollView` pages.
///
/// Builds only rows currently within the viewport + `cacheExtent`, painting one shared card
/// background, hairline outline, and shadow via `DecoratedSliver`.
List<Widget> _settingsSectionHeader(
  BistreThemeData theme,
  String title,
  String? subtitle,
) => <Widget>[
  Semantics(header: true, child: InkText(title, role: InkTextRole.titleMedium)),
  if (subtitle != null && subtitle.isNotEmpty) ...[
    const SizedBox(height: 3),
    InkText(subtitle, role: InkTextRole.captionMeta, color: theme.inkMuted),
  ],
];

class SliverSettingsSection extends StatelessWidget {
  const SliverSettingsSection({
    super.key,
    this.title = '',
    this.subtitle,
    required this.itemCount,
    required this.itemBuilder,
  });

  final String title;
  final String? subtitle;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SliverMainAxisGroup(
      slivers: [
        if (title.isNotEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(
                bottom: BistreSpacing.s12,
              ),
              child: _buildSectionHeading(theme, title, subtitle),
            ),
          ),
        DecoratedSliver(
          decoration: BoxDecoration(
            color: theme.bgElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: theme.borderHairline),
            boxShadow: theme.cardShadow,
          ),
          sliver: SliverPadding(
            padding: const EdgeInsetsDirectional.all(1),
            sliver: SliverList.separated(
              itemCount: itemCount,
              separatorBuilder: (_, _) => const FolioDivider(),
              itemBuilder: itemBuilder,
            ),
          ),
        ),
      ],
    );
  }
}

/// Clean standardized row inside a `BistreSettingsSection` or `SliverSettingsSection`.
class BistreSettingRow extends StatelessWidget {
  const BistreSettingRow({
    super.key,
    required this.label,
    this.description,
    this.trailing,
    this.bottom,
    this.bottomSpacing = BistreSpacing.s12,
    this.forceStacked,
    this.anchorKey,
  });

  final String label;
  final String? description;
  final Widget? trailing;
  final Widget? bottom;
  final double bottomSpacing;

  /// Overrides per-row inline/stacked auto-detection so sibling rows align as one column.
  final bool? forceStacked;
  final String? anchorKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final row = Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: BistreSpacing.s16,
        vertical: 14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The control stays on its label's row whenever its real width fits beside a
          // readable label (a switch, a compact picker, a short button), on a phone and at
          // 200% text alike; only a control too wide for that drops below the label.
          Builder(
            builder: (context) {
              final labels = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkText(
                    label,
                    role: InkTextRole.bodyCompact,
                    color: theme.inkPrimary,
                  ),
                  if (description != null && description!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    InkText(
                      description!,
                      role: InkTextRole.captionMeta,
                      color: theme.inkMuted,
                    ),
                  ],
                ],
              );
              if (trailing == null) return labels;
              return LabelControlLayout(
                label: labels,
                control: trailing!,
                forceStacked: forceStacked,
              );
            },
          ),
          if (bottom != null) ...[
            if (bottomSpacing > 0) SizedBox(height: bottomSpacing),
            bottom!,
          ],
        ],
      ),
    );
    if (anchorKey == null) return row;
    return BistreSettingAnchor(anchorKey: anchorKey!, child: row);
  }
}

/// Quiet inline status note (small checkmark + caption text, no bordered pill) for
/// normal "already OK" states such as granted permissions or up-to-date status.
class BistreStatusNote extends StatelessWidget {
  const BistreStatusNote({
    super.key,
    required this.label,
    this.icon = BistreUiIcon.check,
    this.color,
  });

  final String label;
  final BistreUiIcon icon;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final iconColor = color ?? theme.statusOk;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        BistreIcon(icon, size: 13, color: iconColor),
        const SizedBox(width: 5),
        Flexible(
          child: InkText(
            label,
            role: InkTextRole.captionMeta,
            color: theme.inkSecondary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// Responsive action bar for settings cards and form footers.
///
/// On desktop (`>= breakpoint` and normal text scale) renders a calm inline row (`Wrap`
/// with consistent spacing). On narrow phone widths renders a clean full-width primary CTA
/// above balanced equal-width 2-column rows (or full-width stacked buttons at >= 150% text
/// scale), eliminating jagged 2-1-1 button wraps.
class BistreActionBar extends StatelessWidget {
  const BistreActionBar({
    super.key,
    this.primary,
    this.secondary = const <Widget>[],
    this.breakpoint = 460,
    this.spacing = BistreSpacing.s8,
  });

  final Widget? primary;
  final List<Widget> secondary;
  final double breakpoint;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= breakpoint && scale < 1.35;
        if (wide) {
          return Wrap(
            spacing: spacing,
            runSpacing: spacing,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [if (primary != null) primary!, ...secondary],
          );
        }
        final stackEvery = constraints.maxWidth < 260 || scale >= 1.5;
        final rows = <Widget>[];
        if (primary != null) {
          rows.add(primary!);
        }
        if (secondary.isNotEmpty) {
          if (stackEvery) {
            rows.addAll(secondary);
          } else {
            for (var i = 0; i < secondary.length; i += 2) {
              if (i + 1 < secondary.length) {
                rows.add(
                  Row(
                    children: [
                      Expanded(child: secondary[i]),
                      SizedBox(width: spacing),
                      Expanded(child: secondary[i + 1]),
                    ],
                  ),
                );
              } else {
                rows.add(secondary[i]);
              }
            }
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) SizedBox(height: spacing),
              rows[i],
            ],
          ],
        );
      },
    );
  }
}
