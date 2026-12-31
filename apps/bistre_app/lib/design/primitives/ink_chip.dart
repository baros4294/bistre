import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_theme.dart';
import 'ink_text.dart';
import 'tap_target_expander.dart';

/// 8. `InkChip`: Compact toggleable chip with explicit selected state semantics,
/// constant 1 px hairline border (zero layout shift), and keyboard focus ring.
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
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hintMessage =
        tooltip ??
        (semanticsLabel != null && semanticsLabel != label
            ? semanticsLabel!
            : '');
    return AdaptiveTapTarget(
      compact: true,
      child: HoverHint(
        message: hintMessage,
        child: BistreInteractive(
          onTap: onSelected,
          selected: selected,
          semanticsLabel: semanticsLabel ?? label,
          pressScale: 0.98,
          stateBuilder: (context, hovered, _, pressed) => Center(
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: EaseDecoration(
              snap: pressed,
              decoration: bistreBox(
                color: selected
                    ? oklchSurfaceState(
                        theme.activeSelectionFill(theme.bgSurface),
                        theme,
                        hovered: hovered,
                        pressed: pressed,
                      )
                    : oklchSurfaceState(
                        theme.bgSurface,
                        theme,
                        hovered: hovered,
                        pressed: pressed,
                      ),
                borderColor: selected
                    ? (theme.reducedEffects
                          ? theme.borderControl
                          : theme.accentBrass)
                    : (hovered || pressed || theme.reducedEffects
                          ? theme.borderControl
                          : theme.borderHairline),
                radius: BistreRadius.control,
              ),
              child: BistreSpacing.xy(BistreSpacing.s12, 6).pad(
                Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: bistreRow([
                    ?leading,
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
      ),
    );
  }
}
