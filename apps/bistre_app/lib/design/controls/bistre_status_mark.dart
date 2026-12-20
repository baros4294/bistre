import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../theme/bistre_theme.dart';

/// Geometrically distinct compact status shapes so status never relies on color alone (WCAG 1.4.1).
enum BistreStatusShape { ring, triangle, dot, cross, filledCheck, dash }

/// Compact color-independent status mark pairing a distinct geometric [shape] with
/// an explicit localized [semanticsLabel].
class BistreStatusMark extends StatelessWidget {
  const BistreStatusMark({
    super.key,
    required this.shape,
    required this.color,
    this.innerColor,
    this.size = 10,
    this.semanticsLabel = '',
  });

  static L10nKey providerStatusKey({
    required bool isActiveGlobal,
    required bool isReady,
  }) => isActiveGlobal
      ? L10nKey.providerStatusActive
      : isReady
      ? L10nKey.providerStatusConnected
      : L10nKey.providerStatusNotConnected;

  factory BistreStatusMark.providerStatus(
    BuildContext context, {
    required bool isActiveGlobal,
    required bool isReady,
  }) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final key = providerStatusKey(
      isActiveGlobal: isActiveGlobal,
      isReady: isReady,
    );
    return BistreStatusMark(
      shape: isActiveGlobal
          ? BistreStatusShape.filledCheck
          : isReady
          ? BistreStatusShape.ring
          : BistreStatusShape.dash,
      color: isActiveGlobal
          ? theme.accentWax
          : isReady
          ? theme.statusOk
          : theme.inkMuted,
      innerColor: theme.onAccentWax,
      semanticsLabel: l10n.t(key),
    );
  }

  final BistreStatusShape shape;
  final Color color;
  final Color? innerColor;
  final double size;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) => Semantics(
    label: semanticsLabel,
    container: semanticsLabel.isNotEmpty,
    child: SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: BistreStatusMarkPainter(
          shape: shape,
          color: color,
          innerColor: innerColor ?? BistreTheme.of(context).onAccentWax,
        ),
      ),
    ),
  );
}

/// Custom painter for [BistreStatusMark], exposed for geometry and shape tests.
@visibleForTesting
class BistreStatusMarkPainter extends CustomPainter {
  const BistreStatusMarkPainter({
    required this.shape,
    required this.color,
    required this.innerColor,
  });

  final BistreStatusShape shape;
  final Color color;
  final Color innerColor;

  static Paint _stroke(Color c, double w) => Paint()
    ..color = c
    ..style = PaintingStyle.stroke
    ..strokeWidth = w
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) return;
    final s = size.shortestSide;
    final c = Offset(size.width / 2, size.height / 2);
    final fill = Paint()..color = color;
    switch (shape) {
      case BistreStatusShape.ring:
        final w = (s * 0.22).clamp(1.4, 2.2);
        canvas.drawCircle(c, (s - w) / 2, _stroke(color, w));
      case BistreStatusShape.triangle:
        canvas.drawPath(
          Path()
            ..moveTo(c.dx, s * 0.08)
            ..lineTo(s * 0.94, s * 0.90)
            ..lineTo(s * 0.06, s * 0.90)
            ..close(),
          fill,
        );
      case BistreStatusShape.dot:
        canvas.drawCircle(c, s * 0.40, fill);
      case BistreStatusShape.cross:
        final inset = s * 0.18;
        final p = _stroke(color, (s * 0.20).clamp(1.4, 2.2));
        canvas.drawLine(Offset(inset, inset), Offset(s - inset, s - inset), p);
        canvas.drawLine(Offset(s - inset, inset), Offset(inset, s - inset), p);
      case BistreStatusShape.filledCheck:
        canvas.drawCircle(c, s * 0.48, fill);
        canvas.drawPath(
          Path()
            ..moveTo(s * 0.28, s * 0.52)
            ..lineTo(s * 0.44, s * 0.68)
            ..lineTo(s * 0.74, s * 0.34),
          _stroke(innerColor, (s * 0.16).clamp(1.2, 1.8)),
        );
      case BistreStatusShape.dash:
        canvas.drawLine(
          Offset(s * 0.14, c.dy),
          Offset(s * 0.86, c.dy),
          _stroke(color, (s * 0.22).clamp(1.5, 2.4)),
        );
    }
  }

  @override
  bool shouldRepaint(BistreStatusMarkPainter old) =>
      old.shape != shape || old.color != color || old.innerColor != innerColor;
}
