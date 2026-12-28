import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import 'studio_telemetry_widgets.dart';

/// Editorial section heading with trailing tabular-figures count for Studio overview groups.
Widget studioSectionHeader(
  BistreThemeData theme,
  String title,
  int count, {
  String? trailingMeta,
}) => bistreRow(
  [
    InkText(
      title,
      role: InkTextRole.labelStrong,
      color: theme.inkPrimary,
      isHeader: true,
      singleLine: true,
    ).exp,
    if (trailingMeta != null && trailingMeta.isNotEmpty)
      StudioLtrMetricText(trailingMeta, color: theme.inkMuted),
    if (count > 0) StudioLtrMetricText('$count', color: theme.inkMuted),
  ],
  spacing: 8,
  max: true,
);

/// Borderless collapsible section header and smoothly revealed body for `RunsDockPanel`.
Widget buildCollapsibleStudioSection(
  BistreThemeData theme, {
  required String title,
  int? count,
  String? trailingMeta,
  Widget? trailingAction,
  required bool open,
  required VoidCallback onToggle,
  required Widget child,
  bool reduceMotionOverride = false,
}) => bistreColumn([
  bistreRow([
    PressableArea(
      expanded: open,
      borderRadius: BorderRadius.zero,
      onPressed: onToggle,
      child: _StudioCollapsibleHeader(
        theme: theme,
        title: title,
        count: count,
        trailingMeta: trailingMeta,
        open: open,
        reduceMotionOverride: reduceMotionOverride,
      ),
    ).exp,
    if (trailingAction != null) BistreSpacing.only(e: 10).pad(trailingAction),
  ], max: true),
  DisclosureReveal(
    open: open,
    reduceMotionOverride: reduceMotionOverride,
    child: BistreSpacing.steb(14, 2, 14, 12).pad(child),
  ),
]);

class _StudioCollapsibleHeader extends StatefulWidget {
  const _StudioCollapsibleHeader({
    required this.theme,
    required this.title,
    required this.count,
    required this.trailingMeta,
    required this.open,
    required this.reduceMotionOverride,
  });

  final BistreThemeData theme;
  final String title;
  final int? count;
  final String? trailingMeta;
  final bool open, reduceMotionOverride;

  @override
  State<_StudioCollapsibleHeader> createState() =>
      _StudioCollapsibleHeaderState();
}

class _StudioCollapsibleHeaderState extends State<_StudioCollapsibleHeader> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final count = widget.count;
    final meta = widget.trailingMeta;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: ColoredBox(
        color: _hovered
            ? theme.hoverTint
            : theme.bgSurface.withValues(alpha: 0),
        child: BistreSpacing.steb(14, 11, 14, 11).pad(
          bistreRow(
            [
              InkText(
                widget.title,
                role: InkTextRole.labelStrong,
                color: theme.inkPrimary,
                isHeader: true,
                singleLine: true,
              ).exp,
              if (meta != null && meta.isNotEmpty)
                StudioLtrMetricText(meta, color: theme.inkMuted),
              if (count != null && count > 0)
                StudioLtrMetricText(
                  '$count',
                  color: widget.open ? theme.inkSecondary : theme.inkMuted,
                ),
              VSyncDisclosureChevron(
                open: widget.open,
                size: 11,
                color: _hovered || widget.open
                    ? theme.inkSecondary
                    : theme.inkMuted,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ],
            spacing: 8,
            max: true,
          ),
        ),
      ),
    );
  }
}
