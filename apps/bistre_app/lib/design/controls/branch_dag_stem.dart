import 'package:flutter/widgets.dart';

/// Continuous topological DAG fork stem painted along the start edge of a row.
/// Shared by Sidebar active-thread branch trees, Titlebar branch switcher,
/// Chat Fork Junctions, and Branch Navigator ledgers (zero `IntrinsicHeight`).
class BranchDagStemPainter extends CustomPainter {
  const BranchDagStemPainter({
    required this.isFirst,
    required this.isLast,
    required this.isActive,
    required this.isCompared,
    required this.isRtl,
    required this.trunkColor,
    required this.activeColor,
    required this.nodeBgColor,
  });

  final bool isFirst, isLast, isActive, isCompared, isRtl;
  final Color trunkColor, activeColor, nodeBgColor;

  static final Paint _trunkPaint = Paint()
    ..strokeWidth = 1.25
    ..strokeCap = StrokeCap.round
    ..style = PaintingStyle.stroke;
  static final Paint _elbowPaint = Paint()
    ..strokeCap = StrokeCap.round
    ..style = PaintingStyle.stroke;
  static final Paint _fillPaint = Paint()..style = PaintingStyle.fill;
  static final Paint _ringPaint = Paint()
    ..strokeWidth = 1.4
    ..style = PaintingStyle.stroke;
  static final Path _elbowPath = Path();

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final w = size.width;
    final h = size.height;
    final cy = h * 0.5;
    final trunkX = isRtl ? w - 4.0 : 4.0;
    final nodeX = isRtl ? 5.0 : w - 5.0;

    final trunkEndY = isLast ? (cy - 4.0).clamp(0.0, h) : h;
    if (trunkEndY > 0) {
      canvas.drawLine(
        Offset(trunkX, 0),
        Offset(trunkX, trunkEndY),
        _trunkPaint..color = trunkColor,
      );
    }

    final elbowColor = isActive || isCompared ? activeColor : trunkColor;
    final elbowTop = (cy - 8.0).clamp(0.0, cy);
    _elbowPath
      ..reset()
      ..moveTo(trunkX, elbowTop)
      ..quadraticBezierTo(trunkX, cy, nodeX, cy);
    canvas.drawPath(
      _elbowPath,
      _elbowPaint
        ..color = elbowColor
        ..strokeWidth = isActive ? 1.6 : 1.25,
    );

    final center = Offset(nodeX, cy);
    if (isActive) {
      // Sculpted 3D domed antique-brass jewel junction bead with halo well.
      canvas.drawCircle(
        center,
        5.2,
        _fillPaint..color = activeColor.withValues(alpha: 0.22),
      );
      final beadRect = Rect.fromCircle(center: center, radius: 3.4);
      final beadPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.35, -0.35),
          radius: 0.9,
          colors: <Color>[
            Color.lerp(activeColor, const Color(0xFFFFF5DE), 0.55)!,
            activeColor,
            Color.lerp(activeColor, const Color(0xFF3A1D06), 0.35)!,
          ],
        ).createShader(beadRect);
      canvas.drawCircle(center, 3.4, beadPaint);
    } else if (isCompared) {
      canvas
        ..drawCircle(center, 3.2, _fillPaint..color = nodeBgColor)
        ..drawCircle(center, 3.2, _ringPaint..color = activeColor);
    } else {
      canvas
        ..drawCircle(center, 2.6, _fillPaint..color = nodeBgColor)
        ..drawCircle(
          center,
          2.6,
          _ringPaint
            ..color = trunkColor
            ..strokeWidth = 1.2,
        );
    }
  }

  @override
  bool shouldRepaint(BranchDagStemPainter old) =>
      old.isFirst != isFirst ||
      old.isLast != isLast ||
      old.isActive != isActive ||
      old.isCompared != isCompared ||
      old.isRtl != isRtl ||
      old.trunkColor != trunkColor ||
      old.activeColor != activeColor ||
      old.nodeBgColor != nodeBgColor;
}

/// Zero-`IntrinsicHeight` row wrapper that positions [BranchDagStemPainter]
/// along the start edge via `PositionedDirectional(top: 0, bottom: 0)`.
class BranchDagStemRow extends StatelessWidget {
  const BranchDagStemRow({
    super.key,
    required this.isFirst,
    required this.isLast,
    required this.isActive,
    required this.trunkColor,
    required this.activeColor,
    required this.nodeBgColor,
    required this.child,
    this.isCompared = false,
    this.startInset = 10.0,
    this.stemWidth = 18.0,
    this.contentGap = 8.0,
  });

  final bool isFirst, isLast, isActive, isCompared;
  final Color trunkColor, activeColor, nodeBgColor;
  final double startInset, stemWidth, contentGap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return Stack(
      children: [
        Padding(
          padding: EdgeInsetsDirectional.only(
            start: startInset + stemWidth + contentGap,
          ),
          child: child,
        ),
        PositionedDirectional(
          start: startInset,
          top: 0,
          bottom: 0,
          width: stemWidth,
          child: IgnorePointer(
            child: CustomPaint(
              painter: BranchDagStemPainter(
                isFirst: isFirst,
                isLast: isLast,
                isActive: isActive,
                isCompared: isCompared,
                isRtl: isRtl,
                trunkColor: trunkColor,
                activeColor: activeColor,
                nodeBgColor: nodeBgColor,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
