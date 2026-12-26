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

  final Color color;
  final WaxSealStatus status;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite) return;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final center = Offset(size.width / 2, size.height / 2);
    switch (status) {
      case WaxSealStatus.ok:
        canvas.drawCircle(center, size.width * 0.42, paint);
      case WaxSealStatus.warn:
        canvas.drawPath(
          Path()
            ..moveTo(size.width / 2, 0)
            ..lineTo(size.width, size.height)
            ..lineTo(0, size.height)
            ..close(),
          paint,
        );
      case WaxSealStatus.error:
        canvas.drawRect(
          Rect.fromCenter(
            center: center,
            width: size.width * 0.78,
            height: size.height * 0.78,
          ),
          paint,
        );
      case WaxSealStatus.neutral:
        final r = size.width * 0.38;
        canvas.drawPath(
          Path()
            ..moveTo(center.dx, center.dy - r)
            ..lineTo(center.dx + r, center.dy)
            ..lineTo(center.dx, center.dy + r)
            ..lineTo(center.dx - r, center.dy)
            ..close(),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(_SealGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.status != status;
}
