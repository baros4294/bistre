import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'ink_text.dart';

enum WaxSealStatus { ok, warn, error, neutral }

/// 5. `WaxSealBadge`: Status seal conveying meaning by engraved glyph + text (never color alone).
class WaxSealBadge extends StatelessWidget {
  const WaxSealBadge({
    super.key,
    required this.label,
    this.status = WaxSealStatus.ok,
    this.tabularFigures = false,
  });

  final String label;
  final WaxSealStatus status;
  final bool tabularFigures;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = switch (status) {
      WaxSealStatus.ok => theme.statusOk,
      WaxSealStatus.warn => theme.statusWarn,
      WaxSealStatus.error => theme.statusErr,
      WaxSealStatus.neutral => theme.inkSecondary,
    };
    final fill = BistreHsv.blendOver(
      accent.withValues(alpha: theme.isDark ? 0.14 : 0.08),
      theme.bgSurface,
    );
    final border = theme.reducedEffects
        ? accent
        : accent.withValues(alpha: theme.isDark ? 0.42 : 0.34);

    return Semantics(
      label: label,
      child: bistrePanel(
        fill,
        radius: BistreRadius.full,
        border: border,
        padding: BistreSpacing.xy(10, 4),
        child: bistreRow([
          CustomPaint(
            size: const Size.square(10),
            painter: _SealGlyphPainter(color: accent, status: status),
          ),
          InkText.caption(
            label,
            color: accent,
            singleLine: true,
            tabularFigures: tabularFigures,
          ).flexible,
        ], spacing: BistreSpacing.s8),
      ),
    );
  }
}

class _SealGlyphPainter extends CustomPainter {
  const _SealGlyphPainter({required this.color, required this.status});

  static final Paint _fillPaint = Paint()..style = PaintingStyle.fill;
  static final Paint _strokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  static final Path _path = Path();

  final Color color;
  final WaxSealStatus status;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final s = size.shortestSide;
    final fill = _fillPaint..color = color;
    final center = Offset(size.width / 2, size.height / 2);
    switch (status) {
      case WaxSealStatus.ok:
        canvas.drawCircle(center, s * 0.40, fill);
      case WaxSealStatus.warn:
        final roundStroke = _strokePaint
          ..color = color
          ..strokeWidth = (s * 0.14).clamp(1.0, 1.8);
        _path
          ..reset()
          ..moveTo(center.dx, s * 0.14)
          ..lineTo(s * 0.88, s * 0.85)
          ..lineTo(s * 0.12, s * 0.85)
          ..close();
        canvas
          ..drawPath(_path, fill)
          ..drawPath(_path, roundStroke);
      case WaxSealStatus.error:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: center, width: s * 0.72, height: s * 0.72),
            Radius.circular(s * 0.18),
          ),
          fill,
        );
      case WaxSealStatus.neutral:
        final roundStroke = _strokePaint
          ..color = color
          ..strokeWidth = (s * 0.14).clamp(1.0, 1.8);
        final r = s * 0.36;
        _path
          ..reset()
          ..moveTo(center.dx, center.dy - r)
          ..lineTo(center.dx + r, center.dy)
          ..lineTo(center.dx, center.dy + r)
          ..lineTo(center.dx - r, center.dy)
          ..close();
        canvas
          ..drawPath(_path, fill)
          ..drawPath(_path, roundStroke);
    }
  }

  @override
  bool shouldRepaint(_SealGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.status != status;
}
