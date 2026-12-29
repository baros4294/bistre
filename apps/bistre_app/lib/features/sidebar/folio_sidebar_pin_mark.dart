import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../design/theme/bistre_theme.dart';

/// Pixel-aligned pin vector mark for sidebar headers, resting badges, and
/// quick-pin actions. Morphs smoothly between tilted outline (unpinned) and
/// upright filled (pinned) via bounded VSYNC motion.
class SidebarPinMark extends StatefulWidget {
  const SidebarPinMark({
    super.key,
    required this.pinned,
    required this.color,
    this.size = 12,
    this.reduceMotionOverride = false,
  });

  final bool pinned, reduceMotionOverride;
  final Color color;
  final double size;

  @override
  State<SidebarPinMark> createState() => _SidebarPinMarkState();
}

class _SidebarPinMarkState extends State<SidebarPinMark>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curved;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!
        ..stop()
        ..value = widget.pinned ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(covariant SidebarPinMark oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pinned == widget.pinned) return;
    final target = widget.pinned ? 1.0 : 0.0;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _ctrl?.stop();
      _ctrl?.value = target;
      return;
    }
    var ctrl = _ctrl;
    if (ctrl == null) {
      ctrl = _ctrl = AnimationController(
        vsync: this,
        value: oldWidget.pinned ? 1.0 : 0.0,
        duration: BistreMotion.micro,
        reverseDuration: BistreMotion.leaving,
      );
      _curved = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
    }
    unawaited(widget.pinned ? ctrl.forward() : ctrl.reverse());
  }

  @override
  void dispose() {
    _curved?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl;
    final scaledSize = widget.size * iconScaleOf(context);
    if (ctrl == null) {
      return SizedBox.square(
        dimension: scaledSize,
        child: CustomPaint(
          painter: SidebarPinMarkPainter(
            progress: widget.pinned ? 1.0 : 0.0,
            color: widget.color,
          ),
        ),
      );
    }
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: ctrl,
        builder: (_, _) => SizedBox.square(
          dimension: scaledSize,
          child: CustomPaint(
            painter: SidebarPinMarkPainter(
              progress: _curved!.value,
              color: widget.color,
            ),
          ),
        ),
      ),
    );
  }
}

/// Custom vector painter for [SidebarPinMark] with consistent `1.4 px` optical
/// stroke weight, crisp pixel-aligned geometry, and balanced negative space.
@visibleForTesting
class SidebarPinMarkPainter extends CustomPainter {
  const SidebarPinMarkPainter({required this.progress, required this.color});

  /// Normalized pin morph progress: `0.0` (unpinned tilted outline) to `1.0`
  /// (pinned upright filled silhouette).
  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) return;
    final t = progress.clamp(0.0, 1.0);
    final s = size.shortestSide;
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final strokeWidth = (s * 0.12).clamp(1.25, 1.55);

    canvas.save();
    canvas.translate(cx, cy);
    // Subtle purposeful tilt: 24 deg unpinned -> 0 deg locked upright when pinned.
    canvas.rotate((1.0 - t) * (24.0 * math.pi / 180.0));
    final settleScale = 1.0 - 0.06 * math.sin(t * math.pi);
    canvas.scale(settleScale);
    canvas.translate(-cx, -cy);

    // Architectural pin head: crisp cap + tapered body with balanced negative space.
    final head = Path()
      ..moveTo(cx - s * 0.24, s * 0.15)
      ..lineTo(cx + s * 0.24, s * 0.15)
      ..lineTo(cx + s * 0.17, s * 0.44)
      ..lineTo(cx + s * 0.30, s * 0.59)
      ..lineTo(cx - s * 0.30, s * 0.59)
      ..lineTo(cx - s * 0.17, s * 0.44)
      ..close();

    if (t > 0.01) {
      canvas.drawPath(
        head,
        Paint()
          ..color = color.withValues(alpha: color.a * (0.88 * t))
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
    }

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    canvas.drawPath(head, stroke);
    canvas.drawLine(Offset(cx, s * 0.59), Offset(cx, s * 0.88), stroke);
    canvas.restore();
  }

  @override
  bool shouldRepaint(SidebarPinMarkPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}
