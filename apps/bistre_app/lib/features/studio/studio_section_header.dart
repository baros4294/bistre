import 'package:flutter/widgets.dart';

import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';

/// Compact numeric badge pill shared across Studio section headers.
Widget _studioCountBadge(
  BistreThemeData theme,
  int count,
  double horizontalPad,
) => bistrePanel(
  theme.bgCanvas,
  radius: BistreRadius.full,
  child: BistreSpacing.xy(
    horizontalPad,
    1,
  ).pad(InkText.caption('$count', color: theme.inkSecondary)),
);

/// Section header with title and compact count badge for Studio Overview groups.
Widget studioSectionHeader(BistreThemeData theme, String title, int count) =>
    Row(
      spacing: 6,
      children: [
        InkText.caption(title, color: theme.inkMuted, isHeader: true),
        _studioCountBadge(theme, count, 6),
      ],
    );

/// Borderless collapsible section header and smoothly revealed body for `RunsDockPanel`.
Widget buildCollapsibleStudioSection(
  BistreThemeData theme, {
  required String title,
  int? count,
  required bool open,
  required VoidCallback onToggle,
  required Widget child,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  mainAxisSize: MainAxisSize.min,
  children: [
    PressableArea(
      expanded: open,
      onPressed: onToggle,
      borderRadius: BorderRadius.zero,
      child: BistreSpacing.steb(14, 10, 12, 10).pad(
        Row(
          spacing: 6,
          children: [
            BistreSpacing.only(e: 2).pad(
              (open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd).glyph(
                13,
                theme.inkMuted,
              ),
            ),
            InkText.label(
              title,
              color: theme.inkPrimary,
              isHeader: true,
              singleLine: true,
            ).flexible,
            if (count != null && count > 0) _studioCountBadge(theme, count, 7),
          ],
        ),
      ),
    ),
    DisclosureReveal(
      open: open,
      child: BistreSpacing.steb(14, 0, 14, 12).pad(child),
    ),
  ],
);
