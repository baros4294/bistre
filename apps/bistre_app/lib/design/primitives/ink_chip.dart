import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_theme.dart';
import 'ink_text.dart';
import 'tap_target_expander.dart';

/// 8. `InkChip`: Compact toggleable chip with explicit selected state semantics & focus ring.
class InkChip extends StatelessWidget {
  const InkChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.semanticsLabel,
    this.tooltip,
    this.leading,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;
  final String? semanticsLabel, tooltip;

  /// Drawn before the label (a format chip's shape).
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: tooltip ?? semanticsLabel ?? label,
        child: BistreInteractive(
          onTap: onSelected,
          selected: selected,
          semanticsLabel: semanticsLabel ?? label,
          pressScale: 0.96,
          hoverScale: 1.012,
          builder: (context, hovered, _) => EaseDecoration(
            decoration: bistreBox(
              color: selected
                  ? theme.bgElevated
                  : (hovered
                        ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
                        : theme.bgSurface),
              borderColor: selected
                  ? theme.accentBrass
                  : (hovered || theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline),
              borderWidth: selected ? 1.5 : 1,
              radius: BistreRadius.control,
              boxShadow: selected ? theme.cardShadow : null,
            ),
            child: BistreSpacing.xy(BistreSpacing.s12, 6).pad(
              Center(
                widthFactor: 1,
                heightFactor: 1,
                child: bistreRow([
                  if (leading case final lead?) lead,
                  InkText.caption(
                    label,
                    color: selected ? theme.inkPrimary : theme.inkSecondary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ).flexible,
                ], spacing: 6),
              ),
            ),
          ).constrain(minHeight: 36, minWidth: 36),
        ),
      ),
    );
  }
}
