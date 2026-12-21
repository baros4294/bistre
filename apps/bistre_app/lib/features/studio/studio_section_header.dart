import 'package:flutter/widgets.dart';

import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';

/// Compact numeric badge pill shared across Studio section headers.
class _StudioCountBadge extends StatelessWidget {
  const _StudioCountBadge({required this.count, required this.horizontalPad});

  final int count;
  final double horizontalPad;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BistreRadius.full,
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.symmetric(
          horizontal: horizontalPad,
          vertical: 1,
        ),
        child: InkText(
          '$count',
          role: InkTextRole.captionMeta,
          color: theme.inkSecondary,
        ),
      ),
    );
  }
}

/// Section header with title and compact count badge for Studio Overview groups.
Widget studioSectionHeader(BistreThemeData theme, String title, int count) =>
    Row(
      children: [
        InkText(
          title,
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
          isHeader: true,
        ),
        const SizedBox(width: 6),
        _StudioCountBadge(count: count, horizontalPad: 6),
      ],
    );

/// Borderless collapsible section header and smoothly revealed body for `RunsDockPanel`.
class CollapsibleStudioSection extends StatelessWidget {
  const CollapsibleStudioSection({
    super.key,
    required this.title,
    this.count,
    required this.open,
    required this.onToggle,
    required this.child,
  });

  final String title;
  final int? count;
  final bool open;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        PressableArea(
          expanded: open,
          onPressed: onToggle,
          borderRadius: BorderRadius.zero,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 12, 10),
            child: Row(
              children: [
                BistreIcon(
                  open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd,
                  size: 13,
                  color: theme.inkMuted,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: InkText(
                    title,
                    role: InkTextRole.labelStrong,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    isHeader: true,
                  ),
                ),
                if (count != null && count! > 0) ...[
                  const SizedBox(width: 6),
                  _StudioCountBadge(count: count!, horizontalPad: 7),
                ],
              ],
            ),
          ),
        ),
        DisclosureReveal(
          open: open,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(14, 0, 14, 12),
            child: child,
          ),
        ),
      ],
    );
  }
}
