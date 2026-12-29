import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:vector_graphics/vector_graphics.dart' show PictureInfo;

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/engraved_icon.dart';
import '../../../design/theme/bistre_theme.dart';
import 'code_block_bands.dart' show CodeBandStore;
import 'code_block_controller.dart'
    show CodeActionKind, CodeActionSlot, CodeSurfaceConfig, CodeSurfaceEnv;
import 'code_block_header_layout.dart' show CodeSurfaceChromeState;
import 'code_block_interaction.dart'
    show
        CodeChromeColors,
        StreamingCodeMetrics,
        paintCodeHorizontalScrollChrome;

export 'code_block_interaction.dart'
    show CodeChromeColors, StreamingCodeMetrics;

final BorderRadius _kHeaderTopRadius = BorderRadius.vertical(
  top: BistreRadius.surface.topLeft,
);

/// Paints the unified code card surface, tonal header strip, action buttons,
/// divider, line-number gutter, selection highlights, syntax-highlighted bands,
/// horizontal scroll fade/thumb, and hairline border directly on [canvas].
({int codeBands, int gutterBands}) paintCodeBlockSurface(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required Paint strokePaint,
  required CodeSurfaceEnv env,
  required CodeSurfaceConfig config,
  required CodeSurfaceChromeState chrome,
  required CodeBandStore bandStore,
  required BistreUiIcon icon,
  required Map<String, PictureInfo?> pictures,
  required CodeActionKind? hoveredAction,
  required double codeLeftX,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required List<Rect> selectionRects,
}) {
  if (!size.isFinite || size.isEmpty) {
    return (codeBands: 0, gutterBands: 0);
  }
  final cardRect = offset & size;
  final clip = canvas.getLocalClipBounds();
  if (clip.isEmpty ||
      cardRect.bottom < clip.top ||
      cardRect.top > clip.bottom ||
      cardRect.right < clip.left ||
      cardRect.left > clip.right) {
    return (codeBands: 0, gutterBands: 0);
  }
  final theme = env.theme;
  final chromeColors = chrome.resolveColors(theme);
  final cardRRect = BistreRadius.surface.toRRect(cardRect);
  final codeSurface = theme.codeCardSurface;
  final suppressOuterFrame = config.hasExternalBody && !config.folded;
  final borderColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;

  canvas.save();
  if (!suppressOuterFrame) {
    canvas
      ..clipRRect(cardRRect)
      ..drawRRect(cardRRect, fillPaint..color = codeSurface);
  }

  final foldedClosed = config.hasExternalBody || config.foldProgress <= 0.001;
  if (offset.dy <= clip.bottom && offset.dy + chrome.headerHeight >= clip.top) {
    _paintHeader(
      canvas,
      offset,
      size,
      fillPaint: fillPaint,
      strokePaint: strokePaint,
      env: env,
      config: config,
      chrome: chrome,
      chromeColors: chromeColors,
      fullRadius: foldedClosed && !suppressOuterFrame,
      icon: icon,
      pictures: pictures,
      hoveredAction: hoveredAction,
    );
  }
  var painted = (codeBands: 0, gutterBands: 0);
  if (!foldedClosed) {
    painted = _paintBody(
      canvas,
      offset,
      size,
      clipTop: math.max(clip.top, cardRect.top),
      clipBottom: math.min(clip.bottom, cardRect.bottom),
      fillPaint: fillPaint,
      env: env,
      chrome: chrome,
      chromeColors: chromeColors,
      bandStore: bandStore,
      codeSurface: codeSurface,
      codeLeftX: codeLeftX,
      scrollOffsetX: scrollOffsetX,
      maxScrollExtentX: maxScrollExtentX,
      selectionRects: selectionRects,
    );
  }
  if (!suppressOuterFrame) {
    canvas.drawRRect(cardRRect.deflate(0.5), strokePaint..color = borderColor);
  }
  canvas.restore();
  return painted;
}

void _paintHeader(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
  required Paint strokePaint,
  required CodeSurfaceEnv env,
  required CodeSurfaceConfig config,
  required CodeSurfaceChromeState chrome,
  required CodeChromeColors chromeColors,
  required bool fullRadius,
  required BistreUiIcon icon,
  required Map<String, PictureInfo?> pictures,
  required CodeActionKind? hoveredAction,
}) {
  final headerHeight = chrome.headerHeight;
  final headerRect = Rect.fromLTWH(
    offset.dx,
    offset.dy,
    size.width,
    headerHeight,
  );
  final headerRadius = fullRadius ? BistreRadius.surface : _kHeaderTopRadius;
  canvas.drawRRect(
    headerRadius.toRRect(headerRect),
    fillPaint..color = chromeColors.headerSurface,
  );

  final iconSize = StreamingCodeMetrics.iconBase * env.iconScale;
  final iconTop = offset.dy + (headerHeight - iconSize) / 2.0;
  final isRtl = env.textDirection == TextDirection.rtl;
  final iconLeft = isRtl
      ? offset.dx + size.width - StreamingCodeMetrics.padStart - iconSize
      : offset.dx + StreamingCodeMetrics.padStart;
  final iconPicture = pictures[icon.assetPath];
  if (iconPicture != null) {
    EngravedIcon.paintPicture(
      canvas,
      Rect.fromLTWH(iconLeft, iconTop, iconSize, iconSize),
      assetPath: icon.assetPath,
      pictureInfo: iconPicture,
      devicePixelRatio: env.dpr,
      color: chromeColors.langIconColor,
      flipX: icon.mirrorsInRtl && isRtl,
    );
  }
  final labelPainter = chrome.labelPainter;
  if (labelPainter != null) {
    final labelTop = offset.dy + (headerHeight - labelPainter.height) / 2.0;
    final labelLeft = isRtl
        ? iconLeft - StreamingCodeMetrics.iconGap - labelPainter.width
        : iconLeft + iconSize + StreamingCodeMetrics.iconGap;
    labelPainter.paint(canvas, Offset(labelLeft, labelTop));
  }
  for (final slot in chrome.actionSlots) {
    _paintActionSlot(
      canvas,
      offset,
      slot,
      fillPaint: fillPaint,
      strokePaint: strokePaint,
      env: env,
      config: config,
      chrome: chrome,
      chromeColors: chromeColors,
      isRtl: isRtl,
      iconSize: iconSize,
      hovered: hoveredAction == slot.kind,
      pictures: pictures,
    );
  }
}

void _paintActionSlot(
  Canvas canvas,
  Offset offset,
  CodeActionSlot slot, {
  required Paint fillPaint,
  required Paint strokePaint,
  required CodeSurfaceEnv env,
  required CodeSurfaceConfig config,
  required CodeSurfaceChromeState chrome,
  required CodeChromeColors chromeColors,
  required bool isRtl,
  required double iconSize,
  required bool hovered,
  required Map<String, PictureInfo?> pictures,
}) {
  final theme = env.theme;
  final rect = slot.rect.shift(offset);
  if (hovered || slot.active) {
    final slotRRect = BistreRadius.control.toRRect(rect);
    canvas.drawRRect(slotRRect, fillPaint..color = theme.hoverTint);
    if (theme.reducedEffects) {
      canvas.drawRRect(
        slotRRect.deflate(0.5),
        strokePaint
          ..color = slot.active ? theme.accentBrass : theme.borderControl,
      );
    }
  }
  final svgTogglePainter = chrome.svgTogglePainter;
  if (slot.kind == CodeActionKind.svgToggle && svgTogglePainter != null) {
    _paintSvgToggleSlot(
      canvas,
      rect,
      slot,
      svgTogglePainter: svgTogglePainter,
      pic: pictures[slot.icon.assetPath],
      iconSize: iconSize,
      dpr: env.dpr,
      chromeColors: chromeColors,
    );
    return;
  }

  final pic = pictures[slot.icon.assetPath];
  if (pic == null) return;
  final baseInk = (config.actionsProminent || hovered || slot.active)
      ? chromeColors.prominentInk
      : chromeColors.restInk;
  var iconColor = slot.kind == CodeActionKind.copy && config.copied
      ? chromeColors.copiedInk
      : baseInk;
  final dst = Rect.fromCenter(
    center: rect.center,
    width: iconSize,
    height: iconSize,
  );
  final rotatingFold =
      slot.kind == CodeActionKind.fold && config.foldTurns.abs() > 0.001;
  final scalingCopy =
      slot.kind == CodeActionKind.copy &&
      config.copyProgress > 0.0 &&
      config.copyProgress < 1.0;
  if (rotatingFold || scalingCopy) {
    canvas
      ..save()
      ..translate(rect.center.dx, rect.center.dy);
    if (rotatingFold) {
      canvas.rotate(config.foldTurns * math.pi * 2.0);
    } else {
      final scale = 0.8 + 0.2 * config.copyProgress;
      canvas.scale(scale, scale);
      iconColor = iconColor.withValues(
        alpha: config.copyProgress.clamp(0.0, 1.0),
      );
    }
    canvas.translate(-rect.center.dx, -rect.center.dy);
  }
  EngravedIcon.paintPicture(
    canvas,
    dst,
    assetPath: slot.icon.assetPath,
    pictureInfo: pic,
    devicePixelRatio: env.dpr,
    color: iconColor,
    flipX: !scalingCopy && slot.icon.mirrorsInRtl && isRtl,
  );
  if (rotatingFold || scalingCopy) canvas.restore();
}

void _paintSvgToggleSlot(
  Canvas canvas,
  Rect rect,
  CodeActionSlot slot, {
  required TextPainter svgTogglePainter,
  required PictureInfo? pic,
  required double iconSize,
  required double dpr,
  required CodeChromeColors chromeColors,
}) {
  final svgIconSize = 12.0 * (iconSize / StreamingCodeMetrics.iconBase);
  final ix = rect.left + 6.0;
  if (pic != null) {
    EngravedIcon.paintPicture(
      canvas,
      Rect.fromLTWH(
        ix,
        rect.center.dy - svgIconSize / 2.0,
        svgIconSize,
        svgIconSize,
      ),
      assetPath: slot.icon.assetPath,
      pictureInfo: pic,
      devicePixelRatio: dpr,
      color: slot.active
          ? chromeColors.svgToggleActiveIconColor
          : chromeColors.svgToggleIconColor,
    );
  }
  svgTogglePainter.paint(
    canvas,
    Offset(
      ix + svgIconSize + 4.0,
      rect.center.dy - svgTogglePainter.height / 2.0,
    ),
  );
}

int _paintCulledGutterBands(
  Canvas canvas,
  double clipTop,
  double clipBottom, {
  required double x,
  required double startY,
  required CodeSurfaceChromeState chrome,
}) {
  var painted = 0;
  var y = startY;
  final bands = chrome.gutterBands;
  for (var i = 0; i < bands.length; i++) {
    if (y > clipBottom) break;
    final band = bands[i];
    final h = band.height;
    if (y + h >= clipTop) {
      band.painter?.paint(canvas, Offset(x, y));
      painted++;
    }
    y += h;
  }
  if (chrome.hasActiveGutter &&
      y <= clipBottom &&
      y + chrome.activeGutterHeight >= clipTop) {
    chrome.activeGutterPainter?.paint(canvas, Offset(x, y));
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

({int codeBands, int gutterBands}) _paintBody(
  Canvas canvas,
  Offset offset,
  Size size, {
  required double clipTop,
  required double clipBottom,
  required Paint fillPaint,
  required CodeSurfaceEnv env,
  required CodeSurfaceChromeState chrome,
  required CodeChromeColors chromeColors,
  required CodeBandStore bandStore,
  required Color codeSurface,
  required double codeLeftX,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required List<Rect> selectionRects,
}) {
  final theme = env.theme;
  final headerHeight = chrome.headerHeight;
  final dividerTop = offset.dy + headerHeight;
  final bodyTop = dividerTop + StreamingCodeMetrics.dividerH;
  final bodyH = math.max(
    0.0,
    size.height - headerHeight - StreamingCodeMetrics.dividerH,
  );
  if (dividerTop > clipBottom || bodyTop + bodyH < clipTop) {
    return (codeBands: 0, gutterBands: 0);
  }
  final dividerColor = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;

  if (dividerTop + StreamingCodeMetrics.dividerH >= clipTop &&
      dividerTop <= clipBottom) {
    canvas.drawRect(
      Rect.fromLTWH(
        offset.dx,
        dividerTop,
        size.width,
        StreamingCodeMetrics.dividerH,
      ),
      fillPaint..color = dividerColor,
    );
  }

  final bandStartY = bodyTop + StreamingCodeMetrics.codeV;
  var paintedGutterBands = 0;
  final gutterWidth = chrome.gutterWidth;

  if (gutterWidth > 0.0) {
    final visibleTop = math.max(bodyTop, clipTop);
    final visibleBottom = math.min(bodyTop + bodyH, clipBottom);
    final visibleH = math.max(0.0, visibleBottom - visibleTop);
    if (visibleH > 0.0) {
      canvas
        ..drawRect(
          Rect.fromLTWH(offset.dx, visibleTop, gutterWidth, visibleH),
          fillPaint..color = chromeColors.gutterBg,
        )
        ..drawRect(
          Rect.fromLTWH(
            offset.dx + gutterWidth - StreamingCodeMetrics.gutterBorderW,
            visibleTop,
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
      startY: bandStartY,
      chrome: chrome,
    );
  }

  final codeClipLeft = offset.dx + gutterWidth;
  final codeClipWidth = math.max(0.0, size.width - gutterWidth);
  canvas
    ..save()
    ..clipRect(Rect.fromLTWH(codeClipLeft, bodyTop, codeClipWidth, bodyH));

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
      top: bodyTop,
      viewportW: codeClipWidth,
      height: bodyH,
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
