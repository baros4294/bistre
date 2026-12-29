part of 'streaming_code_block_paint.dart';

final BorderRadius _kHeaderTopRadius = BorderRadius.vertical(
  top: BistreRadius.surface.topLeft,
);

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
