import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

final Paint _pickerGradientPaint = Paint();
final Paint _pickerFillPaint = Paint();
final Paint _pickerStrokePaint = Paint()..style = PaintingStyle.stroke;

void _drawDirectionalGradient(
  Canvas canvas,
  Rect rect,
  List<Color> colors,
  TextDirection textDirection,
) => canvas.drawRect(
  rect,
  _pickerGradientPaint
    ..shader = LinearGradient(
      begin: AlignmentDirectional.centerStart,
      end: AlignmentDirectional.centerEnd,
      colors: colors,
    ).createShader(rect, textDirection: textDirection),
);

class SvGradientPainter extends CustomPainter {
  const SvGradientPainter({required this.hue, required this.textDirection});

  final double hue;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite) return;
    final rect = Offset.zero & size;
    _drawDirectionalGradient(
      canvas,
      rect,
      BistreHsv(hue: hue, saturation: 1, value: 1).svHorizontalColors(),
      textDirection,
    );
    canvas.drawRect(
      rect,
      _pickerGradientPaint
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: BistreHsv.svVerticalOverlayColors(),
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(SvGradientPainter oldDelegate) =>
      oldDelegate.hue != hue || oldDelegate.textDirection != textDirection;
}

class SvThumbPainter extends CustomPainter {
  const SvThumbPainter({
    required this.saturation,
    required this.value,
    required this.thumbStroke,
    required this.thumbOuter,
    required this.textDirection,
  });

  final double saturation, value;
  final Color thumbStroke, thumbOuter;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite) return;
    final xFrac = textDirection == TextDirection.rtl
        ? 1.0 - saturation
        : saturation;
    final rawX = xFrac * size.width;
    final rawY = (1.0 - value) * size.height;
    final center = Offset(
      size.width > 16 ? rawX.clamp(8.0, size.width - 8.0) : rawX,
      size.height > 16 ? rawY.clamp(8.0, size.height - 8.0) : rawY,
    );
    canvas.drawCircle(
      center,
      7.5,
      _pickerStrokePaint
        ..color = thumbOuter
        ..strokeWidth = 1.5,
    );
    canvas.drawCircle(
      center,
      6.0,
      _pickerStrokePaint
        ..color = thumbStroke
        ..strokeWidth = 2.0,
    );
  }

  @override
  bool shouldRepaint(SvThumbPainter oldDelegate) =>
      oldDelegate.saturation != saturation ||
      oldDelegate.value != value ||
      oldDelegate.thumbStroke != thumbStroke ||
      oldDelegate.thumbOuter != thumbOuter ||
      oldDelegate.textDirection != textDirection;
}

class HueSpectrumPainter extends CustomPainter {
  const HueSpectrumPainter({required this.textDirection});

  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite) return;
    _drawDirectionalGradient(
      canvas,
      Offset.zero & size,
      BistreHsv.hueSpectrumColors(),
      textDirection,
    );
  }

  @override
  bool shouldRepaint(HueSpectrumPainter oldDelegate) =>
      oldDelegate.textDirection != textDirection;
}

class OklchLightnessPainter extends CustomPainter {
  const OklchLightnessPainter({
    required this.chroma,
    required this.hue,
    required this.textDirection,
  });

  final double chroma, hue;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite) return;
    _drawDirectionalGradient(
      canvas,
      Offset.zero & size,
      BistreHsv.oklchLightnessRampColors(chroma, hue),
      textDirection,
    );
  }

  @override
  bool shouldRepaint(OklchLightnessPainter oldDelegate) =>
      oldDelegate.chroma != chroma ||
      oldDelegate.hue != hue ||
      oldDelegate.textDirection != textDirection;
}

/// Shared 1D thumb painter for Hue and OKLCH lightness tracks (`fraction` in `0..1`).
class LinearThumbPainter extends CustomPainter {
  const LinearThumbPainter({
    required this.fraction,
    required this.thumbStroke,
    required this.thumbOuter,
    required this.textDirection,
  });

  final double fraction;
  final Color thumbStroke, thumbOuter;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite) return;
    final t = fraction.clamp(0.0, 1.0);
    final x = (textDirection == TextDirection.rtl ? 1.0 - t : t) * size.width;
    final center = Offset(x.clamp(8.0, size.width - 8.0), size.height / 2.0);
    canvas.drawCircle(center, 7.5, _pickerFillPaint..color = thumbOuter);
    canvas.drawCircle(center, 5.5, _pickerFillPaint..color = thumbStroke);
  }

  @override
  bool shouldRepaint(LinearThumbPainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.thumbStroke != thumbStroke ||
      oldDelegate.thumbOuter != thumbOuter ||
      oldDelegate.textDirection != textDirection;
}
