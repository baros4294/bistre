import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/folio_activity_indicators.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// GPU-composited VSYNC entrance/exit slot for [ScrollToLatestPill].
///
/// Animates `FadeTransition` + `SlideTransition` + `ScaleTransition` inside a
/// [RepaintBoundary] (zero `saveLayer`) and unmounts the pill once dismissed so
/// idle feeds hold zero extra composited layers. Snaps instantly under
/// `reducedEffects` or `MediaQuery.disableAnimations`.
class ScrollToLatestSlot extends StatefulWidget {
  const ScrollToLatestSlot({
    super.key,
    required this.visible,
    required this.isStreaming,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool visible, isStreaming, reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  State<ScrollToLatestSlot> createState() => _ScrollToLatestSlotState();
}

class _ScrollToLatestSlotState extends State<ScrollToLatestSlot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
    reverseDuration: BistreMotion.leaving,
  );
  late final Animation<double> _progress = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.28),
    end: Offset.zero,
  ).animate(_progress);
  late final Animation<double> _scale = Tween<double>(
    begin: 0.88,
    end: 1.0,
  ).animate(_progress);

  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !widget.visible && mounted) {
      setState(() {});
    }
  }

  void _syncMotion({required bool wasVisible}) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
      _controller
        ..stop()
        ..value = widget.visible ? 1.0 : 0.0;
      return;
    }
    if (widget.visible && (!wasVisible || !_initialized)) {
      unawaited(_controller.forward());
    } else if (!widget.visible && wasVisible) {
      unawaited(_controller.reverse());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion(wasVisible: _initialized ? widget.visible : false);
    _initialized = true;
  }

  @override
  void didUpdateWidget(covariant ScrollToLatestSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion(wasVisible: oldWidget.visible);
  }

  @override
  void dispose() {
    _controller
      ..removeStatusListener(_onStatus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!widget.visible && (reduce || _controller.isDismissed)) {
      return const SizedBox.shrink();
    }
    final pill = ScrollToLatestPill(
      isStreaming: widget.isStreaming,
      reduceMotionOverride: widget.reduceMotionOverride,
      onPressed: widget.onPressed,
    );
    if (reduce) return RepaintBoundary(child: pill);
    return IgnorePointer(
      ignoring: !widget.visible,
      child: RepaintBoundary(
        child: FadeTransition(
          opacity: _progress,
          alwaysIncludeSemantics: true,
          child: SlideTransition(
            position: _slide,
            child: ScaleTransition(scale: _scale, child: pill),
          ),
        ),
      ),
    );
  }
}

/// Sculpted editorial floating pill that returns the reading stream to the latest
/// message, pairing warm `bgElevated` + `folioFloatingShadows(theme)` with a subtle
/// `accentWax` live streaming pulse dot while the assistant is actively generating.
class ScrollToLatestPill extends StatefulWidget {
  const ScrollToLatestPill({
    super.key,
    required this.isStreaming,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool isStreaming, reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  State<ScrollToLatestPill> createState() => _ScrollToLatestPillState();
}

class _ScrollToLatestPillState extends State<ScrollToLatestPill> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatActionJumpLatest);
    final scale = iconScaleOf(context);
    final height = (36.0 * scale).clamp(36.0, 46.0);
    final restingBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: label,
        child: BistreInteractive(
          onTap: widget.onPressed,
          semanticsLabel: label,
          showDefaultFocusRing: false,
          pressScale: 0.95,
          hoverScale: 1.02,
          builder: (context, hovered, focused) {
            final bg = hovered || _pressed
                ? BistreHsv.blendOver(
                    theme.hoverTint.withValues(
                      alpha: theme.hoverTint.a * (_pressed ? 1.5 : 1.0),
                    ),
                    theme.bgElevated,
                  )
                : theme.bgElevated;
            final borderColor = focused
                ? theme.accentBrass
                : hovered
                ? (theme.reducedEffects
                      ? theme.accentBrass
                      : theme.borderControl)
                : restingBorder;
            final shadows = focused
                ? dualFocusRingShadows(
                    theme,
                    baseShadows: folioFloatingShadows(theme),
                  )
                : folioFloatingShadows(theme);
            return Listener(
              onPointerDown: (_) => _setPressed(true),
              onPointerUp: (_) => _setPressed(false),
              onPointerCancel: (_) => _setPressed(false),
              child: EaseDecoration(
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BistreRadius.chip,
                  border: Border.all(
                    color: borderColor,
                    width: focused ? 1.6 : 1.0,
                  ),
                  boxShadow: shadows,
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: height,
                    minHeight: height,
                  ),
                  child: Padding(
                    padding: widget.isStreaming
                        ? EdgeInsetsDirectional.fromSTEB(
                            10 * scale,
                            0,
                            9 * scale,
                            0,
                          )
                        : EdgeInsetsDirectional.zero,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 7,
                      children: [
                        if (widget.isStreaming) ...[
                          StreamingPulseDot(
                            key: const Key('scroll_to_latest_streaming_dot'),
                            color: theme.accentWax,
                            size: (6.5 * scale).clamp(6.5, 9.0),
                            reduceMotionOverride: widget.reduceMotionOverride,
                          ),
                          SizedBox(
                            width: 1,
                            height: (14 * scale).clamp(14.0, 18.0),
                            child: ColoredBox(color: restingBorder),
                          ),
                        ],
                        BistreIcon(
                          BistreUiIcon.chevronDown,
                          size: 16,
                          color: hovered || focused
                              ? theme.inkPrimary
                              : theme.inkSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
