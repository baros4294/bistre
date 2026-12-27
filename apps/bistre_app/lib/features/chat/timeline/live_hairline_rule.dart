import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Calm 2 px GPU-composited VSYNC hairline activity rule inside a
/// [RepaintBoundary] (zero `saveLayer`, `size.isFinite` guarded, RTL-aware).
///
/// While [active] is true and motion is enabled, a soft directional accent
/// shimmer sweeps across a 1 px hairline track. Under `reducedEffects`,
/// `MediaQuery.disableAnimations`, or [reduceMotionOverride], the controller
/// stops immediately and renders a crisp static accent hairline. When [active]
/// is false, renders a quiet 1 px [FolioDivider].
class LiveHairlineActivityRule extends StatefulWidget {
  const LiveHairlineActivityRule({
    super.key,
    required this.active,
    this.color,
    this.height = 2.0,
    this.reduceMotionOverride = false,
  });

  final bool active;
  final Color? color;
  final double height;
  final bool reduceMotionOverride;

  @override
  State<LiveHairlineActivityRule> createState() =>
      _LiveHairlineActivityRuleState();
}

class _LiveHairlineActivityRuleState extends State<LiveHairlineActivityRule>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.progressIndeterminate,
  );
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant LiveHairlineActivityRule oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion();
  }

  void _syncMotion() {
    _reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!widget.active || _reduceMotion) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0.0;
    } else if (!_controller.isAnimating) {
      unawaited(_controller.repeat());
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) return const FolioDivider();
    final theme = BistreTheme.of(context);
    final accent = widget.color ?? theme.accentBrass;
    final trackColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return ExcludeSemantics(
      child: SizedBox(
        height: widget.height,
        width: double.infinity,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: LiveHairlineActivityPainter(
              animation: _controller,
              accentColor: accent,
              trackColor: trackColor,
              reducedMotion: _reduceMotion,
              isRtl: isRtl,
            ),
          ),
        ),
      ),
    );
  }
}

/// Leaf painter for [LiveHairlineActivityRule] (zero `saveLayer`, finite-guarded).
@visibleForTesting
class LiveHairlineActivityPainter extends CustomPainter {
  LiveHairlineActivityPainter({
    required this.animation,
    required this.accentColor,
    required this.trackColor,
    required this.reducedMotion,
    required this.isRtl,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final Color accentColor;
  final Color trackColor;
  final bool reducedMotion;
  final bool isRtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    if (reducedMotion) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = accentColor.withValues(alpha: 0.85),
      );
      return;
    }
    canvas.drawRect(
      Rect.fromLTWH(
        0,
        (size.height - 1.0).clamp(0.0, size.height) * 0.5,
        size.width,
        1.0,
      ),
      Paint()..color = trackColor,
    );
    final eased = Curves.easeInOutCubic.transform(
      animation.value.clamp(0.0, 1.0),
    );
    final spanW =
        size.width * (0.26 + 0.14 * (1.0 - (2.0 * eased - 1.0).abs()));
    final rawX = -spanW + (size.width + spanW) * eased;
    final left = isRtl ? size.width - spanW - rawX : rawX;
    final clampedLeft = left.clamp(0.0, size.width);
    final clampedRight = (left + spanW).clamp(0.0, size.width);
    final visibleW = clampedRight - clampedLeft;
    if (visibleW <= 0) return;
    canvas.drawRect(
      Rect.fromLTWH(clampedLeft, 0, visibleW, size.height),
      Paint()..color = accentColor.withValues(alpha: 0.88),
    );
  }

  @override
  bool shouldRepaint(LiveHairlineActivityPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.reducedMotion != reducedMotion ||
      oldDelegate.isRtl != isRtl ||
      oldDelegate.animation != animation;
}
