import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';

/// Editorial section heading with quiet tabular-figures count for Studio overview groups.
Widget studioSectionHeader(BistreThemeData theme, String title, int count) =>
    bistreRow(
      [
        InkText(
          title,
          role: InkTextRole.labelStrong,
          color: theme.inkPrimary,
          isHeader: true,
          singleLine: true,
        ).flexible,
        if (count > 0)
          InkText.caption(
            '$count',
            color: theme.inkMuted,
            tabularFigures: true,
          ),
      ],
      spacing: 6,
      max: true,
    );

/// Borderless collapsible section header and smoothly revealed body for `RunsDockPanel`.
Widget buildCollapsibleStudioSection(
  BistreThemeData theme, {
  required String title,
  int? count,
  required bool open,
  required VoidCallback onToggle,
  required Widget child,
  bool reduceMotionOverride = false,
}) => bistreColumn([
  PressableArea(
    expanded: open,
    borderRadius: BorderRadius.zero,
    onPressed: onToggle,
    child: _StudioCollapsibleHeader(
      theme: theme,
      title: title,
      count: count,
      open: open,
      reduceMotionOverride: reduceMotionOverride,
    ),
  ),
  DisclosureReveal(
    open: open,
    reduceMotionOverride: reduceMotionOverride,
    child: BistreSpacing.steb(14, 0, 14, 12).pad(child),
  ),
]);

class _StudioCollapsibleHeader extends StatefulWidget {
  const _StudioCollapsibleHeader({
    required this.theme,
    required this.title,
    required this.count,
    required this.open,
    required this.reduceMotionOverride,
  });

  final BistreThemeData theme;
  final String title;
  final int? count;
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
              VSyncDisclosureChevron(
                open: widget.open,
                color: _hovered ? theme.inkSecondary : theme.inkMuted,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
              InkText(
                widget.title,
                role: InkTextRole.labelStrong,
                color: theme.inkPrimary,
                isHeader: true,
                singleLine: true,
              ).exp,
              if (count != null && count > 0)
                InkText.caption(
                  '$count',
                  color: theme.inkMuted,
                  tabularFigures: true,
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
