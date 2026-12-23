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
  final double badgeGap, trailingGap;

  @override
  Widget build(BuildContext context) {
    final t = InkText(
      title,
      role: role,
      color: titleColor,
      singleLine: singleLine,
      isHeader: isHeader,
    );
    final Widget heading = subtitle == null
        ? t
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [t, InkText.caption(subtitle!)],
          );
    if (leading == null && badge == null && trailing == null) return heading;
    return Row(
      children: [
        ?leading,
        if (leading != null) const SizedBox(width: BistreSpacing.s8),
        heading.exp,
        if (badge != null && badgeGap > 0) SizedBox(width: badgeGap),
        ?badge,
        if (trailing != null && trailingGap > 0) SizedBox(width: trailingGap),
        ?trailing,
      ],
    );
  }
}
