import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import 'code_block_bands.dart';
import 'code_block_controller.dart';
import 'code_block_gutter.dart';
import 'code_block_interaction.dart';

/// Owns body layout caching, line-number gutter width, and horizontal overflow
/// notification for [RenderCodeBlockSurface].
final class CodeSurfaceLayout {
  bool _lastOverflow = false;
  bool _hasBoundedWidth = true;
  double _codeLeftX = StreamingCodeMetrics.codeLUnwrapped;
  bool _hasBodyLayout = false;
  bool _lastLayoutBounded = true;
  double _lastLayoutMaxW = double.nan;
  double _lastBodyH = 0.0;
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
    required Color gutterInk,
    required CodeGutterLayout gutter,
    required CodeBandStore bandStore,
    required CodeHorizontalScrollDelegate hScroll,
  }) {
    _hasBoundedWidth = constraints.hasBoundedWidth;
    final outerMaxW = _hasBoundedWidth ? constraints.maxWidth : double.infinity;
    if (_hasBodyLayout &&
        !bandStore.bandsNeedRelayout &&
        !bandStore.gutterDirty &&
        !bandStore.activeDirty &&
        _lastLayoutBounded == _hasBoundedWidth &&
        _lastLayoutMaxW == outerMaxW) {
      return constraints.constrain(Size(_lastTotalW, _lastBodyH));
    }

    final wrap = config.wrap;
    final widthOrRelayoutChanged =
        bandStore.bandsNeedRelayout ||
        _lastLayoutBounded != _hasBoundedWidth ||
        _lastLayoutMaxW != outerMaxW;
    gutter.prepareWidth(
      env: env,
      gutterInk: gutterInk,
      totalLineCount: bandStore.totalLineCount,
      visible: true,
      forceRelayout: bandStore.bandsNeedRelayout,
    );
    bandStore.gutterDirty = false;
    final padL = wrap
        ? StreamingCodeMetrics.codeLWrapped
        : StreamingCodeMetrics.codeLUnwrapped;
    final padR = wrap
        ? StreamingCodeMetrics.codeRWrapped
        : StreamingCodeMetrics.codeRUnwrapped;
    _codeLeftX = gutter.width + padL;
    final viewportCodeW = _hasBoundedWidth
        ? math.max(0.0, outerMaxW - gutter.width - padL - padR)
        : double.infinity;
    bandStore.layoutBands(
      controller: controller,
      env: env,
      parentStyle: parentCodeStyle,
      viewportCodeW: viewportCodeW,
      baseY: StreamingCodeMetrics.codeV,
      wrap: wrap,
      highlight: config.highlight,
    );
    gutter.layoutBands(
      codeBands: bandStore.bands,
      totalLineCount: bandStore.totalLineCount,
      visible: true,
      wrap: wrap,
      wrappedGeometryChanged: wrap && widthOrRelayoutChanged,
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
    final bodyH =
        StreamingCodeMetrics.codeV * 2.0 +
        bandStore.bandsHeight +
        bandStore.activeHeight;
    final totalW = _hasBoundedWidth
        ? outerMaxW
        : gutter.width + padL + contentMaxW + padR;
    _lastBodyH = bodyH;
    _lastTotalW = totalW;
    _lastLayoutMaxW = outerMaxW;
    _lastLayoutBounded = _hasBoundedWidth;
    _hasBodyLayout = true;
    return constraints.constrain(Size(totalW, bodyH));
  }

  void _notifyOverflow(CodeSurfaceConfig config, bool overflowing) {
    if (_lastOverflow == overflowing) return;
    _lastOverflow = overflowing;
    config.onOverflowChanged(overflowing);
  }
}
