import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_theme.dart';
import 'ink_text.dart';
import 'tap_target_expander.dart';

/// 8. `InkChip`: Compact toggleable chip with explicit selected state semantics & focus ring.
class InkChip extends StatefulWidget {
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
  State<InkChip> createState() => _InkChipState();
}

class _InkChipState extends State<InkChip> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hintMessage =
        widget.tooltip ??
        (widget.semanticsLabel != null && widget.semanticsLabel != widget.label
            ? widget.semanticsLabel!
            : '');
    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return AdaptiveTapTarget(
      compact: true,
      child: HoverHint(
        message: hintMessage,
        child: BistreInteractive(
          onTap: widget.onSelected,
          selected: widget.selected,
          semanticsLabel: widget.semanticsLabel ?? widget.label,
          pressScale: 0.96,
          hoverScale: 1.012,
          builder: (context, hovered, _) => Listener(
            onPointerDown: (_) => _setPressed(true),
            onPointerUp: (_) => _setPressed(false),
            onPointerCancel: (_) => _setPressed(false),
            child: EaseDecoration(
              decoration: bistreBox(
                color: widget.selected
                    ? oklchSurfaceState(
                        theme.bgElevated,
                        theme,
                        hovered: hovered,
                        pressed: _pressed,
                      )
                    : oklchSurfaceState(
                        theme.bgSurface,
                        theme,
                        hovered: hovered,
                        pressed: _pressed,
                      ),
                borderColor: widget.selected
                    ? theme.accentBrass
                    : (hovered || _pressed || theme.reducedEffects
                          ? theme.borderControl
                          : theme.borderHairline),
                borderWidth: widget.selected ? 1.5 : 1,
                radius: BistreRadius.control,
                boxShadow: widget.selected && !_pressed
                    ? theme.cardShadow
                    : null,
              ),
              child: BistreSpacing.xy(BistreSpacing.s12, 6).pad(
                Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: bistreRow([
                    if (widget.leading case final lead?) lead,
                    InkText.caption(
                      widget.label,
                      color: widget.selected
                          ? theme.inkPrimary
                          : theme.inkSecondary,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w500,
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
