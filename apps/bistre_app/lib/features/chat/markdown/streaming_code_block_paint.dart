import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart' show PictureInfo;

import '../../../design/controls/bistre_scrollbar.dart' show BistreScrollbar;
import '../../../design/motion/scroll_edge_fade.dart'
    show paintHorizontalScrollEdgeFade;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/engraved_icon.dart';
import '../../../design/theme/bistre_theme.dart';
import 'code_block_bands.dart' show CodeLineBand;
import 'code_block_controller.dart' show CodeActionKind, CodeActionSlot;
import 'code_block_header_layout.dart' show GutterBand;

/// Cached theme-derived chrome colors resolved once per theme change on
/// `CodeSurfaceChromeState` so paint frames perform zero contrast searches.
typedef CodeChromeColors = ({
  Color headerSurface,
  Color gutterBg,
  Color gutterInk,
  Color langIconColor,
  Color labelColor,
  Color restInk,
  Color prominentInk,
  Color copiedInk,
  Color svgToggleIconColor,
  Color svgToggleActiveIconColor,
});

/// Shared geometry constants matching `CodeBlockSurface` to sub-pixel precision.
abstract final class StreamingCodeMetrics {
  static const double padStart = 14.0;
  static const double padEnd = 8.0;
  static const double padV = 6.0;
  static const double iconBase = 13.0;
  static const double iconGap = 7.0;
  static const double actionBase = 26.0;
  static const double actionGap = 2.0;
  static const double dividerH = 1.0;
  static const double codeL = 16.0;
  static const double codeR = 20.0;
  static const double codeLUnwrapped = 14.0;
  static const double codeRUnwrapped = 18.0;
  static const double codeLWrapped = 16.0;
  static const double codeRWrapped = 16.0;
  static const double codeV = 12.0;
  static const double gutterPadL = 12.0;
  static const double gutterPadR = 10.0;
  static const double gutterBorderW = 1.0;
}

/// Paints the unified code card surface, tonal header strip, action buttons,
/// divider, line-number gutter, selection highlights, syntax-highlighted bands,
/// horizontal scroll fade/thumb, and hairline border directly on [canvas].
({int codeBands, int gutterBands}) paintCodeBlockSurface(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required BistreThemeData theme,
  required CodeChromeColors chromeColors,
  required TextDirection textDirection,
  required double iconScale,
  required double textScale,
  required double dpr,
  required double headerHeight,
  required double foldProgress,
  required bool showBody,
  bool suppressOuterFrame = false,
  bool actionsProminent = true,
  required BistreUiIcon icon,
  required PictureInfo? iconPicture,
  required TextPainter? labelPainter,
  required List<CodeActionSlot> actionSlots,
  required CodeActionKind? hoveredAction,
  required double foldTurns,
  required double copyProgress,
  required bool copied,
  required Map<String, PictureInfo?> actionPictures,
  required TextPainter? svgTogglePainter,
  required double gutterWidth,
  required List<GutterBand> gutterBands,
  required TextPainter? activeGutterPainter,
  required bool hasActiveGutter,
  required double activeGutterHeight,
  required double codeLeftX,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required List<Rect> selectionRects,
  required Color selectionColor,
  required List<CodeLineBand> bands,
  required TextPainter? activePainter,
  required bool hasActiveLine,
  required double activeHeight,
}) {
  if (!size.isFinite || size.isEmpty) {
    return (codeBands: 0, gutterBands: 0);
  }
  final cardRect = offset & size;
  final cardRRect = BistreRadius.surface.toRRect(cardRect);
  final codeSurface = theme.codeCardSurface;
  final borderColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  canvas.save();
  if (!suppressOuterFrame) {
    canvas
      ..clipRRect(cardRRect)
      ..drawRRect(cardRRect, fillPaint..color = codeSurface);
    Border.all(color: borderColor)
        .paint(canvas, cardRect, borderRadius: BistreRadius.surface);
  }

  final foldedClosed = !showBody || foldProgress <= 0.001;
  _paintHeader(
    canvas,
    offset,
    size,
    fillPaint: fillPaint,
    theme: theme,
    chromeColors: chromeColors,
    textDirection: textDirection,
    iconScale: iconScale,
    dpr: dpr,
    headerHeight: headerHeight,
    fullRadius: foldedClosed && !suppressOuterFrame,
    actionsProminent: actionsProminent,
    icon: icon,
    iconPicture: iconPicture,
    labelPainter: labelPainter,
    actionSlots: actionSlots,
    hoveredAction: hoveredAction,
    foldTurns: foldTurns,
    copyProgress: copyProgress,
    copied: copied,
    actionPictures: actionPictures,
    svgTogglePainter: svgTogglePainter,
  );
  var painted = (codeBands: 0, gutterBands: 0);
  if (!foldedClosed) {
    painted = _paintBody(
      canvas,
      offset,
      size,
      fillPaint: fillPaint,
      theme: theme,
      chromeColors: chromeColors,
      codeSurface: codeSurface,
      headerHeight: headerHeight,
      gutterWidth: gutterWidth,
      gutterBands: gutterBands,
      activeGutterPainter: activeGutterPainter,
      hasActiveGutter: hasActiveGutter,
      activeGutterHeight: activeGutterHeight,
      codeLeftX: codeLeftX,
      scrollOffsetX: scrollOffsetX,
      maxScrollExtentX: maxScrollExtentX,
      textScale: textScale,
      selectionRects: selectionRects,
      selectionColor: selectionColor,
      bands: bands,
      activePainter: activePainter,
      hasActiveLine: hasActiveLine,
      activeHeight: activeHeight,
    );
  }
  canvas.restore();
  return painted;
}

void _paintHeader(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required BistreThemeData theme,
  required CodeChromeColors chromeColors,
  required TextDirection textDirection,
  required double iconScale,
  required double dpr,
  required double headerHeight,
  required bool fullRadius,
  required bool actionsProminent,
  required BistreUiIcon icon,
  required PictureInfo? iconPicture,
  required TextPainter? labelPainter,
  required List<CodeActionSlot> actionSlots,
  required CodeActionKind? hoveredAction,
  required double foldTurns,
  required double copyProgress,
  required bool copied,
  required Map<String, PictureInfo?> actionPictures,
  required TextPainter? svgTogglePainter,
}) {
  final headerRect = Rect.fromLTWH(
    offset.dx,
    offset.dy,
    size.width,
    headerHeight,
  );
  final headerRadius = fullRadius
      ? BistreRadius.surface
      : BorderRadius.vertical(top: BistreRadius.surface.topLeft);
  canvas.drawRRect(
    headerRadius.toRRect(headerRect),
    fillPaint..color = chromeColors.headerSurface,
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
      color: chromeColors.langIconColor,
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
  for (final slot in actionSlots) {
    _paintActionSlot(
      canvas,
      offset,
      slot,
      fillPaint: fillPaint,
      theme: theme,
      chromeColors: chromeColors,
      isRtl: isRtl,
      iconSize: iconSize,
      dpr: dpr,
      hovered: hoveredAction == slot.kind,
      actionsProminent: actionsProminent,
      foldTurns: foldTurns,
      copyProgress: copyProgress,
      copied: copied,
      actionPictures: actionPictures,
      svgTogglePainter: svgTogglePainter,
    );
  }
}

void _paintActionSlot(
  Canvas canvas,
  Offset offset,
  CodeActionSlot slot, {
  required Paint fillPaint,
  required BistreThemeData theme,
  required CodeChromeColors chromeColors,
  required bool isRtl,
  required double iconSize,
  required double dpr,
  required bool hovered,
  required bool actionsProminent,
  required double foldTurns,
  required double copyProgress,
  required bool copied,
  required Map<String, PictureInfo?> actionPictures,
  required TextPainter? svgTogglePainter,
}) {
  final rect = slot.rect.shift(offset);
  if (hovered || slot.active) {
    canvas.drawRRect(
      BistreRadius.control.toRRect(rect),
      fillPaint..color = theme.hoverTint,
    );
    if (theme.reducedEffects) {
      Border.all(color: slot.active ? theme.accentBrass : theme.borderControl)
          .paint(canvas, rect, borderRadius: BistreRadius.control);
    }
  }
  if (slot.kind == CodeActionKind.svgToggle && svgTogglePainter != null) {
    final pic = actionPictures[slot.icon.assetPath];
    final svgIconSize = 12.0 * (iconSize / StreamingCodeMetrics.iconBase);
    final iconColor = slot.active
        ? chromeColors.svgToggleActiveIconColor
        : chromeColors.svgToggleIconColor;
    final ix = rect.left + 6.0;
    final iy = rect.center.dy - svgIconSize / 2.0;
    if (pic != null) {
      EngravedIcon.paintPicture(
        canvas,
        Rect.fromLTWH(ix, iy, svgIconSize, svgIconSize),
        assetPath: slot.icon.assetPath,
        pictureInfo: pic,
        devicePixelRatio: dpr,
        color: iconColor,
      );
    }
    svgTogglePainter.paint(
      canvas,
      Offset(
        ix + svgIconSize + 4.0,
        rect.center.dy - svgTogglePainter.height / 2.0,
      ),
    );
    return;
  }

  final baseInk = (actionsProminent || hovered || slot.active)
      ? chromeColors.prominentInk
      : chromeColors.restInk;
  final iconColor = slot.kind == CodeActionKind.copy && copied
      ? chromeColors.copiedInk
      : baseInk;
  final pic = actionPictures[slot.icon.assetPath];
  if (pic == null) return;

  final dst = Rect.fromCenter(
    center: rect.center,
    width: iconSize,
    height: iconSize,
  );
  if (slot.kind == CodeActionKind.fold && foldTurns.abs() > 0.001) {
    canvas
      ..save()
      ..translate(rect.center.dx, rect.center.dy)
      ..rotate(foldTurns * math.pi * 2.0)
      ..translate(-rect.center.dx, -rect.center.dy);
    EngravedIcon.paintPicture(
      canvas,
      dst,
      assetPath: slot.icon.assetPath,
      pictureInfo: pic,
      devicePixelRatio: dpr,
      color: iconColor,
      flipX: slot.icon.mirrorsInRtl && isRtl,
    );
    canvas.restore();
    return;
  }
  if (slot.kind == CodeActionKind.copy &&
      copyProgress > 0.0 &&
      copyProgress < 1.0) {
    final scale = 0.8 + 0.2 * copyProgress;
    canvas
      ..save()
      ..translate(rect.center.dx, rect.center.dy)
      ..scale(scale, scale)
      ..translate(-rect.center.dx, -rect.center.dy);
    EngravedIcon.paintPicture(
      canvas,
      dst,
      assetPath: slot.icon.assetPath,
      pictureInfo: pic,
      devicePixelRatio: dpr,
      color: iconColor.withValues(alpha: copyProgress.clamp(0.0, 1.0)),
    );
    canvas.restore();
    return;
  }
  EngravedIcon.paintPicture(
    canvas,
    dst,
    assetPath: slot.icon.assetPath,
    pictureInfo: pic,
    devicePixelRatio: dpr,
    color: iconColor,
    flipX: slot.icon.mirrorsInRtl && isRtl,
  );
}

({int codeBands, int gutterBands}) _paintBody(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required BistreThemeData theme,
  required CodeChromeColors chromeColors,
  required Color codeSurface,
  required double headerHeight,
  required double gutterWidth,
  required List<GutterBand> gutterBands,
  required TextPainter? activeGutterPainter,
  required bool hasActiveGutter,
  required double activeGutterHeight,
  required double codeLeftX,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required double textScale,
  required List<Rect> selectionRects,
  required Color selectionColor,
  required List<CodeLineBand> bands,
  required TextPainter? activePainter,
  required bool hasActiveLine,
  required double activeHeight,
}) {
  final dividerTop = offset.dy + headerHeight;
  final bodyTop = dividerTop + StreamingCodeMetrics.dividerH;
  final bodyH = math.max(
    0.0,
    size.height - headerHeight - StreamingCodeMetrics.dividerH,
  );
  final dividerColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;

  canvas
    ..drawRect(
      Rect.fromLTWH(
        offset.dx,
        dividerTop,
        size.width,
        StreamingCodeMetrics.dividerH,
      ),
      fillPaint..color = dividerColor,
    )
    ..save();

  final clip = canvas.getLocalClipBounds();
  final bandStartY = bodyTop + StreamingCodeMetrics.codeV;
  var paintedGutterBands = 0;
  var paintedCodeBands = 0;

  if (gutterWidth > 0.0) {
    canvas
      ..drawRect(
        Rect.fromLTWH(offset.dx, bodyTop, gutterWidth, bodyH),
        fillPaint..color = chromeColors.gutterBg,
      )
      ..drawRect(
        Rect.fromLTWH(
          offset.dx + gutterWidth - StreamingCodeMetrics.gutterBorderW,
          bodyTop,
          StreamingCodeMetrics.gutterBorderW,
          bodyH,
        ),
        fillPaint..color = dividerColor,
      );
    final gutterX = offset.dx + StreamingCodeMetrics.gutterPadL;
    var gy = bandStartY;
    for (final gb in gutterBands) {
      if (gy > clip.bottom) break;
      if (gy + gb.height >= clip.top) {
        gb.painter?.paint(canvas, Offset(gutterX, gy));
        paintedGutterBands++;
      }
      gy += gb.height;
    }
    if (hasActiveGutter &&
        gy <= clip.bottom &&
        gy + activeGutterHeight >= clip.top) {
      activeGutterPainter?.paint(canvas, Offset(gutterX, gy));
      paintedGutterBands++;
    }
  }

  final codeClipLeft = offset.dx + gutterWidth;
  final codeClipWidth = math.max(0.0, size.width - gutterWidth);
  canvas
    ..save()
    ..clipRect(Rect.fromLTWH(codeClipLeft, bodyTop, codeClipWidth, bodyH));

  if (selectionRects.isNotEmpty) {
    fillPaint.color = selectionColor;
    for (final rect in selectionRects) {
      canvas.drawRect(rect.shift(offset), fillPaint);
    }
  }

  final x = offset.dx + codeLeftX - scrollOffsetX;
  var y = bandStartY;
  for (final band in bands) {
    if (y > clip.bottom) break;
    if (y + band.height >= clip.top) {
      band.painter?.paint(canvas, Offset(x, y));
      paintedCodeBands++;
    }
    y += band.height;
  }
  if (hasActiveLine && y <= clip.bottom && y + activeHeight >= clip.top) {
    activePainter?.paint(canvas, Offset(x, y));
    paintedCodeBands++;
  }

  if (maxScrollExtentX > 0.5 && codeClipWidth > 24.0) {
    _paintHorizontalScrollChrome(
      canvas,
      codeClipLeft,
      bodyTop,
      codeClipWidth,
      bodyH,
      scrollOffsetX,
      maxScrollExtentX,
      textScale,
      theme,
      codeSurface,
      fillPaint,
    );
  }
  canvas
    ..restore()
    ..restore();
  return (codeBands: paintedCodeBands, gutterBands: paintedGutterBands);
}

void _paintHorizontalScrollChrome(
  Canvas canvas,
  double left,
  double top,
  double viewportW,
  double height,
  double scrollOffsetX,
  double maxScrollExtentX,
  double textScale,
  BistreThemeData theme,
  Color fadeColor,
  Paint fillPaint,
) {
  final totalW = viewportW + maxScrollExtentX;
  final trackW = math.max(0.0, viewportW - 8.0);
  if (trackW > 0.0 && totalW > 0.0) {
    final thickness = theme.reducedEffects ? 5.0 : 4.0;
    final thumbW = (viewportW / totalW * trackW)
        .clamp(math.min(32.0, trackW), trackW)
        .toDouble();
    final frac = (scrollOffsetX / maxScrollExtentX).clamp(0.0, 1.0);
    final thumbX = left + 4.0 + frac * (trackW - thumbW);
    final thumbRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(thumbX, top + height - 2.0 - thickness, thumbW, thickness),
      Radius.circular(thickness / 2.0),
    );
    canvas.drawRRect(
      thumbRect,
      fillPaint..color = BistreScrollbar.resolveThumbColor(theme),
    );
  }
  paintHorizontalScrollEdgeFade(
    canvas,
    left: left,
    top: top,
    viewportWidth: viewportW,
    height: height,
    scrollOffsetX: scrollOffsetX,
    maxScrollExtentX: maxScrollExtentX,
    textScale: textScale,
    fadeColor: fadeColor,
  );
}
