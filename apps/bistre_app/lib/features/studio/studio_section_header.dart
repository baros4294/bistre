import 'package:flutter/widgets.dart';

import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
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
}) => bistreColumn([
  PressableArea(
    expanded: open,
    onPressed: onToggle,
    borderRadius: BorderRadius.zero,
    child: BistreSpacing.steb(14, 11, 14, 11).pad(
      bistreRow(
        [
          (open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd).glyph(
            12,
            theme.inkMuted,
          ),
          InkText(
            title,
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
  DisclosureReveal(
    open: open,
    child: BistreSpacing.steb(14, 0, 14, 12).pad(child),
  ),
]);
