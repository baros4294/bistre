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

/// Paints the unified code card surface, tonal header strip, action buttons,
/// divider, line-number gutter, selection highlights, syntax-highlighted bands,
/// horizontal scroll fade/thumb, and hairline border directly on [canvas].
({int codeBands, int gutterBands}) paintCodeBlockSurface(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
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
  final theme = env.theme;
  final chromeColors = chrome.resolveColors(theme);
  final cardRect = offset & size;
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
  _paintHeader(
    canvas,
    offset,
    size,
    fillPaint: fillPaint,
    env: env,
    config: config,
    chrome: chrome,
    chromeColors: chromeColors,
    fullRadius: foldedClosed && !suppressOuterFrame,
    icon: icon,
    pictures: pictures,
    hoveredAction: hoveredAction,
  );
  var painted = (codeBands: 0, gutterBands: 0);
  if (!foldedClosed) {
    painted = _paintBody(
      canvas,
      offset,
      size,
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
    Border.all(color: borderColor)
        .paint(canvas, cardRect, borderRadius: BistreRadius.surface);
  }
  canvas.restore();
  return painted;
}

void _paintHeader(
  Canvas canvas,
  Offset offset,
  Size size, {
  required Paint fillPaint,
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
  final headerRadius = fullRadius
      ? BistreRadius.surface
      : BorderRadius.vertical(top: BistreRadius.surface.topLeft);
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
    canvas.drawRRect(
      BistreRadius.control.toRRect(rect),
      fillPaint..color = theme.hoverTint,
    );
    if (theme.reducedEffects) {
      Border.all(color: slot.active ? theme.accentBrass : theme.borderControl)
          .paint(canvas, rect, borderRadius: BistreRadius.control);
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

int _paintCulledBands<T>(
  Canvas canvas,
  Rect clip, {
  required double x,
  required double startY,
  required List<T> bands,
  required double Function(T) heightOf,
  required TextPainter? Function(T) painterOf,
  required bool hasActive,
  required double activeHeight,
  required TextPainter? activePainter,
}) {
  var painted = 0;
  var y = startY;
  for (final band in bands) {
    if (y > clip.bottom) break;
    final h = heightOf(band);
    if (y + h >= clip.top) {
      painterOf(band)?.paint(canvas, Offset(x, y));
      painted++;
    }
    y += h;
  }
  if (hasActive && y <= clip.bottom && y + activeHeight >= clip.top) {
    activePainter?.paint(canvas, Offset(x, y));
    painted++;
  }
  return painted;
}

({int codeBands, int gutterBands}) _paintBody(
  Canvas canvas,
  Offset offset,
  Size size, {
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
  final gutterWidth = chrome.gutterWidth;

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
    paintedGutterBands = _paintCulledBands(
      canvas,
      clip,
      x: offset.dx + StreamingCodeMetrics.gutterPadL,
      startY: bandStartY,
      bands: chrome.gutterBands,
      heightOf: (b) => b.height,
      painterOf: (b) => b.painter,
      hasActive: chrome.hasActiveGutter,
      activeHeight: chrome.activeGutterHeight,
      activePainter: chrome.activeGutterPainter,
    );
  }

  final codeClipLeft = offset.dx + gutterWidth;
  final codeClipWidth = math.max(0.0, size.width - gutterWidth);
  canvas
    ..save()
    ..clipRect(Rect.fromLTWH(codeClipLeft, bodyTop, codeClipWidth, bodyH));

  if (selectionRects.isNotEmpty) {
    fillPaint.color = env.selectionColor;
    for (final rect in selectionRects) {
      canvas.drawRect(rect.shift(offset), fillPaint);
    }
  }

  paintedCodeBands = _paintCulledBands(
    canvas,
    clip,
    x: offset.dx + codeLeftX - scrollOffsetX,
    startY: bandStartY,
    bands: bandStore.bands,
    heightOf: (b) => b.height,
    painterOf: (b) => b.painter,
    hasActive: bandStore.activeLineText.isNotEmpty,
    activeHeight: bandStore.activeHeight,
    activePainter: bandStore.activePainter,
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
  canvas
    ..restore()
    ..restore();
  return (codeBands: paintedCodeBands, gutterBands: paintedGutterBands);
}
