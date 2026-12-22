import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'ink_primitives.dart';

/// Shared panel, popover, modal, and section header row with `isHeader: true`
/// semantics enabled by default.
class BistrePanelHeader extends StatelessWidget {
  const BistrePanelHeader({
    super.key,
    required this.title,
    this.role = InkTextRole.labelStrong,
    this.titleColor,
    this.singleLine = false,
    this.isHeader = true,
    this.leading,
    this.subtitle,
    this.subtitleGap = 2,
    this.badge,
    this.badgeGap = 0,
    this.trailing,
    this.trailingGap = 0,
  });

  final String title;
  final String? subtitle;
  final InkTextRole role;
  final Color? titleColor;
  final bool singleLine, isHeader;
  final Widget? leading, badge, trailing;
  final double subtitleGap, badgeGap, trailingGap;

  @override
  Widget build(BuildContext context) {
    final titleText = InkText(
      title,
      role: role,
      color: titleColor,
      singleLine: singleLine,
      isHeader: isHeader,
    );
    final Widget heading = subtitle == null
        ? titleText
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: subtitleGap,
            children: [titleText, InkText.caption(subtitle!)],
          );
    if (leading == null && badge == null && trailing == null) return heading;
    return Row(
      children: [
        if (leading case final l?) ...[
          l,
          const SizedBox(width: BistreSpacing.s8),
        ],
        Expanded(child: heading),
        if (badge case final b?) ...[
          if (badgeGap > 0) SizedBox(width: badgeGap),
          b,
        ],
        if (trailing case final t?) ...[
          if (trailingGap > 0) SizedBox(width: trailingGap),
          t,
        ],
      ],
    );
  }
}
