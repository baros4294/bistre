import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart' show PictureInfo;

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/engraved_icon.dart';
import '../../../design/theme/bistre_theme.dart';

/// Shared geometry constants matching `FencedCodeCard` to sub-pixel precision.
abstract final class StreamingCodeMetrics {
  static const double padStart = 14.0;
  static const double padEnd = 8.0;
  static const double padV = 6.0;
  static const double iconBase = 13.0;
  static const double iconGap = 7.0;
  static const double actionBase = 26.0;
  static const double dividerH = 1.0;
  static const double codeL = 16.0;
  static const double codeR = 20.0;
  static const double codeV = 14.0;
}

/// Paints the streaming code card surface, tonal header strip, divider,
/// highlighted line bands, active partial line, and hairline border directly on
/// [canvas] with pixel-identical geometry to `FencedCodeCard`.
void paintStreamingCodeCard(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required BistreThemeData theme,
  required TextDirection textDirection,
  required double iconScale,
  required double dpr,
  required double headerHeight,
  required bool folded,
  required BistreUiIcon icon,
  required PictureInfo? iconPicture,
  required TextPainter? labelPainter,
  required Iterable<({TextPainter? painter, double height})> bands,
  required TextPainter? activePainter,
  required bool hasActiveLine,
}) {
  if (!size.isFinite || size.isEmpty) return;
  final cardRect = offset & size;
  final cardRRect = BistreRadius.surface.toRRect(cardRect);
  final codeSurface = theme.codeCardSurface;
  canvas.drawRRect(cardRRect, fillPaint..color = codeSurface);

  _paintHeader(
    canvas,
    offset,
    size,
    fillPaint: fillPaint,
    theme: theme,
    codeSurface: codeSurface,
    textDirection: textDirection,
    iconScale: iconScale,
    dpr: dpr,
    headerHeight: headerHeight,
    folded: folded,
    icon: icon,
    iconPicture: iconPicture,
    labelPainter: labelPainter,
  );
  if (!folded) {
    _paintBody(
      canvas,
      offset,
      size,
      cardRRect: cardRRect,
      fillPaint: fillPaint,
      theme: theme,
      headerHeight: headerHeight,
      bands: bands,
      activePainter: activePainter,
      hasActiveLine: hasActiveLine,
    );
  }
  final borderColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  Border.all(color: borderColor)
      .paint(canvas, cardRect, borderRadius: BistreRadius.surface);
}

void _paintHeader(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required BistreThemeData theme,
  required Color codeSurface,
  required TextDirection textDirection,
  required double iconScale,
  required double dpr,
  required double headerHeight,
  required bool folded,
  required BistreUiIcon icon,
  required PictureInfo? iconPicture,
  required TextPainter? labelPainter,
}) {
  final headerSurface = theme.reducedEffects
      ? theme.bgSurface
      : BistreHsv.blendOver(
          theme.bgSurface.withValues(alpha: theme.isDark ? 0.50 : 0.56),
          codeSurface,
        );
  final headerRect = Rect.fromLTWH(
    offset.dx,
    offset.dy,
    size.width,
    headerHeight,
  );
  final headerRadius = folded
      ? BistreRadius.surface
      : BorderRadius.vertical(top: BistreRadius.surface.topLeft);
  canvas.drawRRect(
    headerRadius.toRRect(headerRect),
    fillPaint..color = headerSurface,
  );

  final iconSize = StreamingCodeMetrics.iconBase * iconScale;
  final iconTop = offset.dy + (headerHeight - iconSize) / 2.0;
  final isRtl = textDirection == TextDirection.rtl;
  final iconLeft = isRtl
      ? offset.dx + size.width - StreamingCodeMetrics.padStart - iconSize
      : offset.dx + StreamingCodeMetrics.padStart;
  if (iconPicture != null) {
    EngravedIcon.paintPicture(
      canvas,
      Rect.fromLTWH(iconLeft, iconTop, iconSize, iconSize),
      assetPath: icon.assetPath,
      pictureInfo: iconPicture,
      devicePixelRatio: dpr,
      color: theme.accentBrass,
      flipX: icon.mirrorsInRtl && isRtl,
    );
  }
  if (labelPainter != null) {
    final labelTop = offset.dy + (headerHeight - labelPainter.height) / 2.0;
    final labelLeft = isRtl
        ? iconLeft - StreamingCodeMetrics.iconGap - labelPainter.width
        : iconLeft + iconSize + StreamingCodeMetrics.iconGap;
    labelPainter.paint(canvas, Offset(labelLeft, labelTop));
  }
}

void _paintBody(
  Canvas canvas,
  Offset offset,
  Size size, {
  required RRect cardRRect,
  required Paint fillPaint,
  required BistreThemeData theme,
  required double headerHeight,
  required Iterable<({TextPainter? painter, double height})> bands,
  required TextPainter? activePainter,
  required bool hasActiveLine,
}) {
  final dividerTop = offset.dy + headerHeight;
  canvas
    ..drawRect(
      Rect.fromLTWH(
        offset.dx,
        dividerTop,
        size.width,
        StreamingCodeMetrics.dividerH,
      ),
      fillPaint..color = theme.borderHairline,
    )
    ..save()
    ..clipRRect(cardRRect)
    ..clipRect(
      Rect.fromLTWH(
        offset.dx,
        dividerTop + StreamingCodeMetrics.dividerH,
        size.width,
        math.max(
          0.0,
          size.height - headerHeight - StreamingCodeMetrics.dividerH,
        ),
      ),
    );
  final x = offset.dx + StreamingCodeMetrics.codeL;
  var y =
      dividerTop + StreamingCodeMetrics.dividerH + StreamingCodeMetrics.codeV;
  for (final band in bands) {
    band.painter?.paint(canvas, Offset(x, y));
    y += band.height;
  }
  if (hasActiveLine) {
    activePainter?.paint(canvas, Offset(x, y));
  }
  canvas.restore();
}
