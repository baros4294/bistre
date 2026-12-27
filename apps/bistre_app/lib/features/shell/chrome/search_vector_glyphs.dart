import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../../design/theme/bistre_theme.dart';

/// Direction for [FindChevronGlyph] prev/next navigation marks.
enum FindChevronDirection { up, down }

/// Optical magnifying-lens vector glyph with a purposeful VSYNC active morph.
///
/// Built on a normalized `16x16` pixel-aligned grid with consistent `1.5`
/// optical stroke weight, rounded caps, and zero `saveLayer` calls.
class SearchLensGlyph extends StatefulWidget {
  const SearchLensGlyph({
    super.key,
    required this.active,
    this.size = 16,
    this.reduceMotionOverride = false,
  });

  final bool active;
  final double size;
  final bool reduceMotionOverride;

  @override
  State<SearchLensGlyph> createState() => _SearchLensGlyphState();
}

class _SearchLensGlyphState extends State<SearchLensGlyph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
    value: widget.active ? 1.0 : 0.0,
  );
  late final Animation<double> _progress = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );

  void _sync({required bool animate}) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce || !animate) {
      _controller.stop();
      _controller.value = widget.active ? 1.0 : 0.0;
      return;
    }
    if (widget.active) {
      _controller.forward().ignore();
    } else {
      _controller.reverse().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync(animate: false);
  }

  @override
  void didUpdateWidget(covariant SearchLensGlyph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _sync(animate: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final scaledSize = widget.size * iconScaleOf(context);
    return AnimatedBuilder(
      animation: _progress,
      builder: (_, _) => CustomPaint(
        size: Size.square(scaledSize),
        painter: _SearchLensPainter(
          restingColor: theme.inkMuted,
          activeColor: theme.accentBrass,
          progress: _progress.value,
          reducedEffects: theme.reducedEffects,
        ),
      ),
    );
  }
}

class _SearchLensPainter extends CustomPainter {
  const _SearchLensPainter({
    required this.restingColor,
    required this.activeColor,
    required this.progress,
    required this.reducedEffects,
  });

  final Color restingColor, activeColor;
  final double progress;
  final bool reducedEffects;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final s = size.width / 16.0;
    final color = Color.lerp(restingColor, activeColor, progress)!;
    final center = Offset(6.85 * s, 6.85 * s);
    final radius = (4.35 + 0.25 * progress) * s;

    if (!reducedEffects && progress > 0.001) {
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..color = activeColor.withValues(alpha: 0.10 * progress)
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
    }

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    canvas.drawCircle(center, radius, stroke);

    const diag = math.sqrt1_2;
    final handleStart = Offset(
      center.dx + radius * diag,
      center.dy + radius * diag,
    );
    final endCoord = (13.75 - 0.15 * progress) * s;
    canvas.drawLine(handleStart, Offset(endCoord, endCoord), stroke);
  }

  @override
  bool shouldRepaint(covariant _SearchLensPainter oldDelegate) =>
      oldDelegate.restingColor != restingColor ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.progress != progress ||
      oldDelegate.reducedEffects != reducedEffects;
}

/// Tonal circular clear-input glyph distinguishing "clear query" from panel dismiss.
class SearchClearGlyph extends StatelessWidget {
  const SearchClearGlyph({super.key, required this.color, this.size = 14});

  final Color color;
  final double size;

  /// Resolves the subtle tonal disc fill behind the clear `x` for [theme].
  static Color wellFill(BistreThemeData theme) =>
      theme.inkMuted.withValues(alpha: theme.isDark ? 0.22 : 0.14);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return CustomPaint(
      size: Size.square(size * iconScaleOf(context)),
      painter: _SearchClearPainter(
        color: color,
        wellColor: wellFill(theme),
        reducedEffects: theme.reducedEffects,
      ),
    );
  }
}

class _SearchClearPainter extends CustomPainter {
  const _SearchClearPainter({
    required this.color,
    required this.wellColor,
    required this.reducedEffects,
  });

  final Color color, wellColor;
  final bool reducedEffects;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final s = size.width / 14.0;
    final center = Offset(7.0 * s, 7.0 * s);
    if (reducedEffects) {
      canvas.drawCircle(
        center,
        5.75 * s,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.25 * s
          ..isAntiAlias = true,
      );
    } else {
      canvas.drawCircle(
        center,
        6.0 * s,
        Paint()
          ..color = wellColor
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
    }

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 * s
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    canvas.drawLine(
      Offset(4.75 * s, 4.75 * s),
      Offset(9.25 * s, 9.25 * s),
      stroke,
    );
    canvas.drawLine(
      Offset(9.25 * s, 4.75 * s),
      Offset(4.75 * s, 9.25 * s),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _SearchClearPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.wellColor != wellColor ||
      oldDelegate.reducedEffects != reducedEffects;
}

/// Optically centroid-balanced 90-degree chevron for in-thread find prev/next.
class FindChevronGlyph extends StatelessWidget {
  const FindChevronGlyph({
    super.key,
    required this.direction,
    required this.color,
    this.size = 14,
  });

  final FindChevronDirection direction;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size * iconScaleOf(context)),
    painter: _FindChevronPainter(direction: direction, color: color),
  );
}

class _FindChevronPainter extends CustomPainter {
  const _FindChevronPainter({required this.direction, required this.color});

  final FindChevronDirection direction;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final s = size.width / 14.0;
    final isUp = direction == FindChevronDirection.up;
    final legY = (isUp ? 8.5 : 5.5) * s;
    final apexY = (isUp ? 4.75 : 9.25) * s;
    final path = Path()
      ..moveTo(3.25 * s, legY)
      ..lineTo(7.0 * s, apexY)
      ..lineTo(10.75 * s, legY);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5 * s
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _FindChevronPainter oldDelegate) =>
      oldDelegate.direction != direction || oldDelegate.color != color;
}

/// Crisp pixel-aligned editorial dismiss `x` matching the `1.5` optical stroke weight.
class SearchCloseGlyph extends StatelessWidget {
  const SearchCloseGlyph({super.key, required this.color, this.size = 14});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size * iconScaleOf(context)),
    painter: _SearchClosePainter(color: color),
  );
}

class _SearchClosePainter extends CustomPainter {
  const _SearchClosePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final s = size.width / 14.0;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5 * s
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    canvas.drawLine(
      Offset(3.5 * s, 3.5 * s),
      Offset(10.5 * s, 10.5 * s),
      stroke,
    );
    canvas.drawLine(
      Offset(10.5 * s, 3.5 * s),
      Offset(3.5 * s, 10.5 * s),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _SearchClosePainter oldDelegate) =>
      oldDelegate.color != color;
}
