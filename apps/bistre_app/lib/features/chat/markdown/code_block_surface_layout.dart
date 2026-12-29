import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import 'code_block_bands.dart';
import 'code_block_controller.dart';
import 'code_block_header_layout.dart';
import 'code_block_interaction.dart';

/// Owns layout-pass state, fold-animation caching, header/body measurement,
/// and horizontal overflow notification for [RenderCodeBlockSurface].
final class CodeSurfaceLayout {
  bool _lastOverflow = false;
  bool _hasBoundedWidth = true;
  double _codeLeftX = 16.0;
  double _lastLabelMaxW = double.nan;
  bool _lastLabelIsOpen = true;
  bool _hasBodyLayout = false;
  bool _lastLayoutBounded = true;
  double _lastLayoutMaxW = double.nan;
  double _lastFullBodyH = 0.0;
  double _lastTotalW = 0.0;

  bool get hasBoundedWidth => _hasBoundedWidth;
  double get codeLeftX => _codeLeftX;

  void invalidateBody() {
    _hasBodyLayout = false;
  }

  Size layout({
    required BoxConstraints constraints,
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
    required CodeSurfaceEnv env,
    required TextStyle parentCodeStyle,
    required CodeSurfaceChromeState chrome,
    required CodeBandStore bandStore,
    required CodeHorizontalScrollDelegate hScroll,
  }) {
    _hasBoundedWidth = constraints.hasBoundedWidth;
    final outerMaxW = _hasBoundedWidth ? constraints.maxWidth : double.infinity;
    final collapsed =
        config.hasExternalBody ||
        (config.folded && config.foldProgress <= 0.001);
    if (!collapsed &&
        _hasBodyLayout &&
        !chrome.labelDirty &&
        !bandStore.bandsNeedRelayout &&
        !bandStore.gutterDirty &&
        !bandStore.activeDirty &&
        _lastLayoutBounded == _hasBoundedWidth &&
        _lastLayoutMaxW == outerMaxW) {
      return constraints.constrain(
        Size(
          _lastTotalW,
          chrome.headerHeight + _lastFullBodyH * config.foldProgress,
        ),
      );
    }

    final actionsW = _layoutHeader(
      env: env,
      controller: controller,
      config: config,
      chrome: chrome,
      bandStore: bandStore,
      outerMaxW: outerMaxW,
    );

    if (collapsed) {
      return _layoutCollapsed(
        constraints: constraints,
        env: env,
        config: config,
        chrome: chrome,
        hScroll: hScroll,
        outerMaxW: outerMaxW,
        actionsW: actionsW,
      );
    }

    return _layoutBody(
      constraints: constraints,
      controller: controller,
      config: config,
      env: env,
      parentCodeStyle: parentCodeStyle,
      chrome: chrome,
      bandStore: bandStore,
      hScroll: hScroll,
      outerMaxW: outerMaxW,
    );
  }

  double _layoutHeaderActions({
    required CodeSurfaceEnv env,
    required CodeSurfaceConfig config,
    required CodeBlockController controller,
    required CodeSurfaceChromeState chrome,
    required double outerMaxW,
  }) => chrome.layoutHeaderActions(
    env: env,
    config: config,
    isOpen: controller.isOpen,
    outerMaxW: outerMaxW,
    hasBoundedWidth: _hasBoundedWidth,
  );

  double _layoutHeader({
    required CodeSurfaceEnv env,
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
    required CodeSurfaceChromeState chrome,
    required CodeBandStore bandStore,
    required double outerMaxW,
  }) {
    final iconSize = StreamingCodeMetrics.iconBase * env.iconScale;
    final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
    final cachedLabelH = chrome.labelPainter?.height ?? 0.0;
    chrome.headerHeight =
        StreamingCodeMetrics.padV * 2.0 +
        math.max(actionDim, math.max(iconSize, cachedLabelH));
    final actionsW = _layoutHeaderActions(
      env: env,
      config: config,
      controller: controller,
      chrome: chrome,
      outerMaxW: outerMaxW,
    );
    final labelMaxW = _hasBoundedWidth
        ? math.max(
            0.0,
            outerMaxW -
                StreamingCodeMetrics.padStart -
                StreamingCodeMetrics.padEnd -
                iconSize -
                StreamingCodeMetrics.iconGap -
                actionsW -
                (actionsW > 0 ? 6.0 : 0.0),
          )
        : double.infinity;
    final lp = chrome.labelPainter;
    if (chrome.labelDirty ||
        lp == null ||
        bandStore.bandsNeedRelayout ||
        (_lastLabelMaxW != labelMaxW &&
            (lp.didExceedMaxLines || labelMaxW < lp.width)) ||
        _lastLabelIsOpen != controller.isOpen ||
        (!controller.isOpen && bandStore.gutterDirty)) {
      chrome.layoutHeaderLabel(
        env: env,
        language: controller.language,
        totalLineCount: bandStore.totalLineCount,
        isOpen: controller.isOpen,
        maxLabelWidth: labelMaxW,
      );
      _lastLabelMaxW = labelMaxW;
      _lastLabelIsOpen = controller.isOpen;
      if (actionsW > 0) {
        _layoutHeaderActions(
          env: env,
          config: config,
          controller: controller,
          chrome: chrome,
          outerMaxW: outerMaxW,
        );
      }
    }
    return actionsW;
  }

  Size _layoutCollapsed({
    required BoxConstraints constraints,
    required CodeSurfaceEnv env,
    required CodeSurfaceConfig config,
    required CodeSurfaceChromeState chrome,
    required CodeHorizontalScrollDelegate hScroll,
    required double outerMaxW,
    required double actionsW,
  }) {
    _hasBodyLayout = false;
    final w = _hasBoundedWidth
        ? outerMaxW
        : StreamingCodeMetrics.padStart +
              StreamingCodeMetrics.iconBase * env.iconScale +
              StreamingCodeMetrics.iconGap +
              (chrome.labelPainter?.width ?? 0.0) +
              actionsW +
              StreamingCodeMetrics.padEnd;
    hScroll.resetExtent();
    _notifyOverflow(config, false);
    return constraints.constrain(Size(w, chrome.headerHeight));
  }

  Size _layoutBody({
    required BoxConstraints constraints,
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
    required CodeSurfaceEnv env,
    required TextStyle parentCodeStyle,
    required CodeSurfaceChromeState chrome,
    required CodeBandStore bandStore,
    required CodeHorizontalScrollDelegate hScroll,
    required double outerMaxW,
  }) {
    final wrap = config.wrap;
    chrome.layoutGutter(
      env: env,
      codeBands: bandStore.bands,
      totalLineCount: bandStore.totalLineCount,
      visible: !wrap && !config.folded && !config.hasExternalBody,
      forceRelayout: bandStore.bandsNeedRelayout,
    );
    bandStore.gutterDirty = false;
    final padL = wrap
        ? StreamingCodeMetrics.codeLWrapped
        : StreamingCodeMetrics.codeLUnwrapped;
    final padR = wrap
        ? StreamingCodeMetrics.codeRWrapped
        : StreamingCodeMetrics.codeRUnwrapped;
    _codeLeftX = chrome.gutterWidth + padL;
    final viewportCodeW = _hasBoundedWidth
        ? math.max(0.0, outerMaxW - chrome.gutterWidth - padL - padR)
        : double.infinity;
    final bodyTopY =
        chrome.headerHeight +
        StreamingCodeMetrics.dividerH +
        StreamingCodeMetrics.codeV;
    bandStore.layoutBands(
      controller: controller,
      env: env,
      parentStyle: parentCodeStyle,
      viewportCodeW: viewportCodeW,
      baseY: bodyTopY,
      wrap: wrap,
      highlight: config.highlight,
    );
    final contentMaxW = math.max(
      bandStore.bandsMaxWidth,
      bandStore.activeWidth,
    );
    hScroll.maxScrollExtentX = (!wrap && _hasBoundedWidth)
        ? math.max(0.0, contentMaxW - viewportCodeW)
        : 0.0;
    hScroll.clampOffset();
    _notifyOverflow(config, hScroll.maxScrollExtentX > 0.5);
    final fullBodyH =
        StreamingCodeMetrics.dividerH +
        StreamingCodeMetrics.codeV * 2.0 +
        bandStore.bandsHeight +
        bandStore.activeHeight;
    final totalW = _hasBoundedWidth
        ? outerMaxW
        : chrome.gutterWidth + padL + contentMaxW + padR;
    _lastFullBodyH = fullBodyH;
    _lastTotalW = totalW;
    _lastLayoutMaxW = outerMaxW;
    _lastLayoutBounded = _hasBoundedWidth;
    _hasBodyLayout = true;
    return constraints.constrain(
      Size(totalW, chrome.headerHeight + fullBodyH * config.foldProgress),
    );
  }

  void _notifyOverflow(CodeSurfaceConfig config, bool overflowing) {
    if (_lastOverflow == overflowing) return;
    _lastOverflow = overflowing;
    config.onOverflowChanged(overflowing);
  }
}
