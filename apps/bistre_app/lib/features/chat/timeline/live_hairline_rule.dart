import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/motion/disclosure_reveal.dart'
    show CriticallyDampedSpringSimulation;
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Calm 2 px GPU-composited VSYNC hairline activity rule inside a
/// [RepaintBoundary] (zero `saveLayer`, `size.isFinite` guarded, RTL-aware).
///
/// While [active] is true and motion is enabled, a feathered directional accent
/// shimmer sweeps across a 1 px hairline track with critically damped entrance.
/// Under `reducedEffects`, `MediaQuery.disableAnimations`, or
/// [reduceMotionOverride], motion stops immediately and renders a crisp static
/// accent hairline. When [active] is false, renders a quiet 1 px [FolioDivider].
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
    with TickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.progressIndeterminate,
  );
  late final AnimationController _revealCtrl = AnimationController.unbounded(
    vsync: this,
    value: widget.active ? 1.0 : 0.0,
  );
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion(initial: true);
  }

  @override
  void didUpdateWidget(covariant LiveHairlineActivityRule oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion(wasActive: oldWidget.active);
  }

  void _syncMotion({bool initial = false, bool? wasActive}) {
    _reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!widget.active || _reduceMotion) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0.0;
      _revealCtrl.stop();
      _revealCtrl.value = widget.active ? 1.0 : 0.0;
      return;
    }
    if (!_controller.isAnimating) unawaited(_controller.repeat());
    if (!initial && wasActive == false) {
      final desc = BistreMotion.disclosureSpring;
      final sim = CriticallyDampedSpringSimulation(
        stiffness: desc.stiffness,
        mass: desc.mass,
        start: _revealCtrl.value,
        end: 1.0,
        velocity: _revealCtrl.velocity,
        tolerance: BistreMotion.springTolerance,
      );
      unawaited(_revealCtrl.animateWith(sim));
    } else if (_revealCtrl.value != 1.0 && !_revealCtrl.isAnimating) {
      _revealCtrl.value = 1.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _revealCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) return const FolioDivider();
    final theme = BistreTheme.of(context);
    final rawAccent = widget.color ?? theme.accentBrass;
    final accent = Color(
      BistreContrast.ensureContrast(
        rawAccent.toARGB32(),
        <int>[theme.bgCanvas.toARGB32()],
        towardArgb: theme.inkPrimary.toARGB32(),
        minRatio: theme.reducedEffects ? 7.0 : 3.5,
        minApcaLc: theme.reducedEffects ? 75.0 : 50.0,
      ),
    );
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
              reveal: _revealCtrl,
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
    this.reveal,
    required this.accentColor,
    required this.trackColor,
    required this.reducedMotion,
    required this.isRtl,
  }) : super(
         repaint: reveal == null
             ? animation
             : Listenable.merge(<Listenable>[animation, reveal]),
       );

  final Animation<double> animation;
  final Animation<double>? reveal;
  final Color accentColor;
  final Color trackColor;
  final bool reducedMotion;
  final bool isRtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final radius = Radius.circular(size.height * 0.5);
    if (reducedMotion) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Offset.zero & size, radius),
        Paint()..color = accentColor.withValues(alpha: 0.90),
      );
      return;
    }
    final alphaFactor = (reveal?.value ?? 1.0).clamp(0.0, 1.0);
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
        size.width * (0.28 + 0.14 * (1.0 - (2.0 * eased - 1.0).abs()));
    final rawX = -spanW + (size.width + spanW) * eased;
    final left = isRtl ? size.width - spanW - rawX : rawX;
    final clampedLeft = left.clamp(0.0, size.width);
    final clampedRight = (left + spanW).clamp(0.0, size.width);
    final visibleW = clampedRight - clampedLeft;
    if (visibleW <= 0 || alphaFactor <= 0.01) return;
    final outerRect = Rect.fromLTWH(clampedLeft, 0, visibleW, size.height);
    canvas.drawRRect(
      RRect.fromRectAndRadius(outerRect, radius),
      Paint()..color = accentColor.withValues(alpha: 0.30 * alphaFactor),
    );
    final coreInset = visibleW * 0.16;
    final coreW = visibleW - coreInset * 2;
    if (coreW > 0.5) {
      final coreRect = Rect.fromLTWH(
        clampedLeft + coreInset,
        0,
        coreW,
        size.height,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(coreRect, radius),
        Paint()..color = accentColor.withValues(alpha: 0.90 * alphaFactor),
      );
    }
  }

  @override
  bool shouldRepaint(LiveHairlineActivityPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.reducedMotion != reducedMotion ||
      oldDelegate.isRtl != isRtl ||
      oldDelegate.animation != animation ||
      oldDelegate.reveal != reveal;
}
