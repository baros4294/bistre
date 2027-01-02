import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'code_block_bands.dart' show CodeBandStore;
import 'code_block_controller.dart' show CodeSurfaceEnv;
import 'code_block_gutter.dart' show CodeGutterLayout;
import 'code_block_interaction.dart'
    show StreamingCodeMetrics, paintCodeHorizontalScrollChrome;

export 'code_block_interaction.dart' show StreamingCodeMetrics;

/// Paints the virtualized code body: recessed line-number gutter, selection
/// highlights, culled syntax-highlighted bands, and horizontal scroll chrome.
({int codeBands, int gutterBands}) paintCodeBlockBody(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required CodeSurfaceEnv env,
  required Color gutterBg,
  required CodeGutterLayout gutter,
  required CodeBandStore bandStore,
  required double codeLeftX,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required List<Rect> selectionRects,
}) {
  if (!size.isFinite || size.isEmpty) return (codeBands: 0, gutterBands: 0);
  final bodyRect = offset & size;
  final clip = canvas.getLocalClipBounds();
  if (clip.isEmpty ||
      bodyRect.bottom < clip.top ||
      bodyRect.top > clip.bottom ||
      bodyRect.right < clip.left ||
      bodyRect.left > clip.right) {
    return (codeBands: 0, gutterBands: 0);
  }

  final theme = env.theme;
  final codeSurface = theme.codeCardSurface;
  final dividerColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final clipTop = math.max(clip.top, bodyRect.top);
  final clipBottom = math.min(clip.bottom, bodyRect.bottom);
  final bandStartY = offset.dy + StreamingCodeMetrics.codeV;
  var paintedGutterBands = 0;
  final gutterWidth = gutter.width;

  if (gutterWidth > 0.0) {
    final visibleH = math.max(0.0, clipBottom - clipTop);
    if (visibleH > 0.0) {
      canvas
        ..drawRect(
          Rect.fromLTWH(offset.dx, clipTop, gutterWidth, visibleH),
          fillPaint..color = gutterBg,
        )
        ..drawRect(
          Rect.fromLTWH(
            offset.dx + gutterWidth - StreamingCodeMetrics.gutterBorderW,
            clipTop,
            StreamingCodeMetrics.gutterBorderW,
            visibleH,
          ),
          fillPaint..color = dividerColor,
        );
    }
    paintedGutterBands = _paintCulledGutterBands(
      canvas,
      clipTop,
      clipBottom,
      x: offset.dx + StreamingCodeMetrics.gutterPadL,
      offsetY: offset.dy,
      startY: bandStartY,
      bandStore: bandStore,
      gutter: gutter,
    );
  }

  final codeClipLeft = offset.dx + gutterWidth;
  final codeClipWidth = math.max(0.0, size.width - gutterWidth);
  canvas
    ..save()
    ..clipRect(
      Rect.fromLTWH(codeClipLeft, offset.dy, codeClipWidth, size.height),
    );

  if (selectionRects.isNotEmpty) {
    fillPaint.color = env.selectionColor;
    for (var i = 0; i < selectionRects.length; i++) {
      final shifted = selectionRects[i].shift(offset);
      if (shifted.bottom < clipTop || shifted.top > clipBottom) continue;
      canvas.drawRect(shifted, fillPaint);
    }
  }

  final paintedCodeBands = _paintCulledCodeBands(
    canvas,
    clipTop,
    clipBottom,
    x: offset.dx + codeLeftX - scrollOffsetX,
    offsetY: offset.dy,
    startY: bandStartY,
    bandStore: bandStore,
  );

  if (maxScrollExtentX > 0.5 && codeClipWidth > 24.0) {
    paintCodeHorizontalScrollChrome(
      canvas,
      left: codeClipLeft,
      top: offset.dy,
      viewportW: codeClipWidth,
      height: size.height,
      scrollOffsetX: scrollOffsetX,
      maxScrollExtentX: maxScrollExtentX,
      textScale: env.textScaler.scale(1.0),
      theme: theme,
      fadeColor: codeSurface,
      fillPaint: fillPaint,
    );
  }
  canvas.restore();
  return (codeBands: paintedCodeBands, gutterBands: paintedGutterBands);
}

int _paintCulledGutterBands(
  Canvas canvas,
  double clipTop,
  double clipBottom, {
  required double x,
  required double offsetY,
  required double startY,
  required CodeBandStore bandStore,
  required CodeGutterLayout gutter,
}) {
  final bands = gutter.bands;
  final codeBands = bandStore.bands;
  var startIdx = 0;
  if (bands.length > 8 && codeBands.length == bands.length) {
    var lo = 0;
    var hi = bands.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final cb = codeBands[mid];
      if (offsetY + cb.y + cb.height < clipTop) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    startIdx = lo;
  }
  var painted = 0;
  var fallbackY = startY;
  for (var i = startIdx; i < bands.length; i++) {
    final band = bands[i];
    final hasCodeBand = i < codeBands.length;
    final y = hasCodeBand ? offsetY + codeBands[i].y : fallbackY;
    final h = hasCodeBand ? codeBands[i].height : band.height;
    if (y > clipBottom) break;
    if (y + h >= clipTop) {
      if (band.wrapped) {
        band.paintWrapped(
          canvas,
          x: x,
          bandY: y,
          clipTop: clipTop,
          clipBottom: clipBottom,
          style: gutter.style,
          scaler: gutter.textScaler,
          minWidth: gutter.minWidth,
        );
      } else {
        band.painter?.paint(canvas, Offset(x, y));
      }
      painted++;
    }
    fallbackY = y + h;
  }
  final activeY = startY + bandStore.bandsHeight;
  if (gutter.hasActive &&
      activeY <= clipBottom &&
      activeY + gutter.activeHeight >= clipTop) {
    gutter.activePainter?.paint(canvas, Offset(x, activeY));
    painted++;
  }
  return painted;
}

int _paintCulledCodeBands(
  Canvas canvas,
  double clipTop,
  double clipBottom, {
  required double x,
  required double offsetY,
  required double startY,
  required CodeBandStore bandStore,
}) {
  final bands = bandStore.bands;
  var startIdx = 0;
  if (bands.length > 8) {
    var lo = 0;
    var hi = bands.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final b = bands[mid];
      if (offsetY + b.y + b.height < clipTop) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    startIdx = lo;
  }
  var painted = 0;
  for (var i = startIdx; i < bands.length; i++) {
    final band = bands[i];
    final y = offsetY + band.y;
    if (y > clipBottom) break;
    if (y + band.height >= clipTop) {
      band.painter?.paint(canvas, Offset(x, y));
      painted++;
    }
  }
  final activeY = startY + bandStore.bandsHeight;
  if (bandStore.activeLineText.isNotEmpty &&
      activeY <= clipBottom &&
      activeY + bandStore.activeHeight >= clipTop) {
    bandStore.activePainter?.paint(canvas, Offset(x, activeY));
    painted++;
  }
  return painted;
}
