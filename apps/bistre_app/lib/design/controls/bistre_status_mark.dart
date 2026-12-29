import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../theme/bistre_theme.dart';

export 'bistre_diagnostic_banner.dart';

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
      semanticsLabel: BistreLocalizations.of(
        context,
      ).t(providerStatusKey(isActiveGlobal: isActiveGlobal, isReady: isReady)),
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
  final Color color, innerColor;

  static final Paint _fillPaint = Paint();
  static final Paint _strokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  static final Path _path = Path();

  static Paint _stroke(Color c, double w) => _strokePaint
    ..color = c
    ..strokeWidth = w;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite || size.isEmpty) return;
    final s = size.shortestSide;
    final c = Offset(size.width / 2, size.height / 2);
    switch (shape) {
      case BistreStatusShape.ring:
        final w = (s * 0.20).clamp(1.35, 2.1);
        canvas.drawCircle(c, (s - w) / 2, _stroke(color, w));
      case BistreStatusShape.triangle:
        final strokeW = (s * 0.14).clamp(1.0, 1.8);
        _path
          ..reset()
          ..moveTo(c.dx, s * 0.16)
          ..lineTo(s * 0.88, s * 0.84)
          ..lineTo(s * 0.12, s * 0.84)
          ..close();
        canvas
          ..drawPath(_path, _fillPaint..color = color)
          ..drawPath(_path, _stroke(color, strokeW));
      case BistreStatusShape.dot:
        canvas.drawCircle(c, s * 0.39, _fillPaint..color = color);
      case BistreStatusShape.cross:
        final inset = s * 0.20;
        final p = _stroke(color, (s * 0.19).clamp(1.35, 2.1));
        canvas.drawLine(Offset(inset, inset), Offset(s - inset, s - inset), p);
        canvas.drawLine(Offset(s - inset, inset), Offset(inset, s - inset), p);
      case BistreStatusShape.filledCheck:
        canvas.drawCircle(c, s * 0.47, _fillPaint..color = color);
        _path
          ..reset()
          ..moveTo(s * 0.28, s * 0.52)
          ..lineTo(s * 0.44, s * 0.67)
          ..lineTo(s * 0.73, s * 0.35);
        canvas.drawPath(
          _path,
          _stroke(innerColor, (s * 0.155).clamp(1.2, 1.8)),
        );
      case BistreStatusShape.dash:
        canvas.drawLine(
          Offset(s * 0.16, c.dy),
          Offset(s * 0.84, c.dy),
          _stroke(color, (s * 0.20).clamp(1.4, 2.2)),
        );
    }
  }

  @override
  bool shouldRepaint(BistreStatusMarkPainter old) =>
      old.shape != shape || old.color != color || old.innerColor != innerColor;
}
