import 'package:flutter/widgets.dart';

import '../primitives/bistre_icons.dart';
import '../theme/bistre_theme.dart';

/// Placement of the non-color check mark indicator on [BistreSelectionFrame].
enum BistreSelectionCheckPlacement {
  /// Places the check mark inline after the content (for pill rows).
  inline,

  /// Places a circular check badge at the top-end corner (for cards and icon tiles).
  cornerBadge,
}

/// Shared selection container signaling active state without relying on color alone (WCAG 1.4.1).
class BistreSelectionFrame extends StatelessWidget {
  const BistreSelectionFrame({
    super.key,
    required this.selected,
    required this.child,
    this.placement = BistreSelectionCheckPlacement.inline,
    this.borderRadius = BistreRadius.control,
    this.backgroundColor,
    this.selectedBorderColor,
    this.checkColor,
    this.badgeColor,
    this.padding,
    this.checkSize = 11,
    this.badgeInset = 6,
  });

  final bool selected;
  final Widget child;
  final BistreSelectionCheckPlacement placement;
  final BorderRadiusGeometry borderRadius;
  final Color? backgroundColor;
  final Color? selectedBorderColor;
  final Color? checkColor;
  final Color? badgeColor;
  final EdgeInsetsGeometry? padding;
  final double checkSize;
  final double badgeInset;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = selectedBorderColor ?? theme.accentBrass;
    final decoration = BoxDecoration(
      color: backgroundColor,
      borderRadius: borderRadius,
      border: Border.all(
        color: selected ? accent : theme.borderHairline,
        width: selected ? 2.0 : 1.0,
      ),
    );
    final body = placement == BistreSelectionCheckPlacement.inline
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: child),
              if (selected) ...[
                const SizedBox(width: 4),
                ExcludeSemantics(
                  child: BistreIcon(
                    BistreUiIcon.check,
                    size: checkSize,
                    color: checkColor ?? theme.inkPrimary,
                  ),
                ),
              ],
            ],
          )
        : child;
    final frame = DecoratedBox(
      decoration: decoration,
      child: padding == null ? body : Padding(padding: padding!, child: body),
    );
    if (!selected || placement == BistreSelectionCheckPlacement.inline) {
      return frame;
    }
    final fill = badgeColor ?? accent;
    final fg = checkColor ?? BistreAccentOption.highContrastInkOn(fill);
    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.passthrough,
      children: [
        frame,
        PositionedDirectional(
          top: badgeInset,
          end: badgeInset,
          child: ExcludeSemantics(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: fill,
                shape: BoxShape.circle,
                border: Border.all(color: backgroundColor ?? theme.bgElevated),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.all(2),
                child: BistreIcon(
                  BistreUiIcon.check,
                  size: checkSize,
                  color: fg,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
