import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/rendering.dart';

import 'code_block_bands.dart';
import 'code_block_controller.dart';
import 'code_block_header_layout.dart';
import 'code_block_interaction.dart';
import 'code_block_selection.dart';
import 'markdown_code_card.dart' show codeLanguageIcon;
import 'streaming_code_block_paint.dart';

/// Unified `RenderBox` serving both open streaming and committed code blocks.
/// Keeps laid-out line bands alive across fence closure with zero widget swaps.
class RenderCodeBlockSurface extends RenderBox
    implements CodeBandSelectionHost {
  RenderCodeBlockSurface({
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
  }) : _controller = controller,
       _config = config {
    _selection = CodeBlockSelectionDelegate(this);
    _syncIconPictures();
    _syncContent(initial: true);
  }

  CodeBlockController _controller;
  CodeSurfaceConfig _config;
  late final CodeBlockSelectionDelegate _selection;
  final CodeBandStore _bandStore = CodeBandStore();
  final CodeSurfaceChromeState _chrome = CodeSurfaceChromeState();
  final CodeIconPictureCache _icons = CodeIconPictureCache();
  final CodeHorizontalScrollDelegate _hScroll = CodeHorizontalScrollDelegate();
  final Paint _fillPaint = Paint();

  bool _lastOverflow = false, _hasBoundedWidth = true, _disposed = false;
  double _codeLeftX = 16.0, _lastLabelMaxW = double.nan;
  bool _lastLabelIsOpen = true;

  @visibleForTesting
  int debugPerformLayoutCount = 0;
  @visibleForTesting
  int debugLastPaintedCodeBands = 0;
  @visibleForTesting
  int debugLastPaintedGutterBands = 0;
  @visibleForTesting
  int get debugHeaderLabelLayoutCount => _chrome.headerLabelLayoutCount;
  @visibleForTesting
  int get debugGutterBandLayoutCount => _chrome.gutterBandLayoutCount;
  @visibleForTesting
  int debugGutterBandCount() => _chrome.gutterBands.length;
  @visibleForTesting
  int get debugPainterDisposeCount => _bandStore.painterDisposeCount;
  @visibleForTesting
  int debugBandCount() => _bandStore.bands.length;
  @visibleForTesting
  String debugActiveLineText() => _bandStore.activeLineText;
  @visibleForTesting
  String debugHeaderLabel() => _chrome.headerLabel;
  @visibleForTesting
  int debugLineCount() => _bandStore.totalLineCount;
  @visibleForTesting
  double debugGutterWidth() => _chrome.gutterWidth;
  @visibleForTesting
  double debugMaxScrollExtentX() => _hScroll.maxScrollExtentX;
  @visibleForTesting
  double debugScrollOffsetX() => _hScroll.scrollOffsetX;
  @visibleForTesting
  bool debugHasSelectionRegistrar() => _selection.registrar != null;
  @visibleForTesting
  bool debugWrapped() => _config.wrap;
  @visibleForTesting
  bool debugFolded() => _config.folded;
  @visibleForTesting
  String debugPlainText() => _controller.resolveFullCode();

  @override
  bool get hasCodeContent => _bandStore.hasContent;
  @override
  int get totalSelectableChars => _bandStore.totalSelectableChars;
  @override
  double get headerHeight => _chrome.headerHeight;
  @override
  double get bodyTopY =>
      _chrome.headerHeight +
      StreamingCodeMetrics.dividerH +
      StreamingCodeMetrics.codeV;
  @override
  double get codeLeftX => _codeLeftX;
  @override
  double get scrollOffsetX => _hScroll.scrollOffsetX;
  @override
  int get bandCount => _bandStore.bands.length;

  @override
  ({TextPainter? painter, String text, double y, double height}) bandAt(
    int index,
  ) {
    final b = _bandStore.bands[index];
    return (painter: b.painter, text: b.text, y: b.y, height: b.height);
  }

  @override
  ({TextPainter? painter, String text, double y, double height})?
  get activeLineBand => _bandStore.activeLineText.isEmpty
      ? null
      : (
          painter: _bandStore.activePainter,
          text: _bandStore.activeLineText,
          y: bodyTopY + _bandStore.bandsHeight,
          height: _bandStore.activeHeight,
        );

  @override
  void onSelectionChanged() {
    if (!_disposed && attached) markNeedsPaint();
  }

  CodeSurfaceEnv get _effectiveEnv => _controller.env ?? _config.env;

  TextStyle get _parentCodeStyle => _effectiveEnv.boldText
      ? _effectiveEnv.defaultStyle.merge(
          const TextStyle(fontWeight: FontWeight.bold),
        )
      : _effectiveEnv.defaultStyle;

  void updateConfig({
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
  }) {
    if (!identical(_controller, controller)) {
      if (attached) _controller.removeListener(_onControllerChanged);
      _controller = controller;
      if (attached) _controller.addListener(_onControllerChanged);
    }
    final d = _config.diff(
      config,
      oldEnv: _effectiveEnv,
      nextEnv: _controller.env ?? config.env,
      languageChanged: _bandStore.lastLanguage != _controller.language,
    );
    _config = config;
    if (d.layoutChanged) {
      _chrome.labelDirty = true;
      _bandStore.gutterDirty = true;
    }
    _syncIconPictures();
    if (d.styleReset) {
      _bandStore.reset();
      _selection.clearSelection();
    } else if (d.layoutChanged) {
      _bandStore.bandsNeedRelayout = true;
    }
    final effect = _syncContent(initial: false);
    _syncRegistrar();
    _applySyncEffect(effect, d.layoutChanged, d.paintOnlyChanged);
    if (d.layoutChanged || d.copiedChanged) markNeedsSemanticsUpdate();
  }

  void _applySyncEffect(CodeSyncEffect effect, bool layout, bool paint) {
    if (effect == CodeSyncEffect.layout || layout) {
      markNeedsLayout();
    } else if (effect == CodeSyncEffect.paint || paint) {
      markNeedsPaint();
    }
  }

  void _onControllerChanged() {
    if (_disposed) return;
    final nextEnv = _effectiveEnv;
    final styleReset = _bandStore.lastLanguage != _controller.language;
    if (styleReset) {
      _bandStore.reset();
      _selection.clearSelection();
    }
    final wasOpen = _bandStore.lastIsOpen;
    final effect = _syncContent(initial: false);
    final openChanged = wasOpen != _controller.isOpen;
    if (openChanged || styleReset) {
      _chrome.labelDirty = true;
      _syncIconPictures();
      _syncRegistrar();
      markNeedsSemanticsUpdate();
    }
    if (nextEnv.theme != _config.env.theme) {
      _config = _config.withEnv(nextEnv);
      _bandStore.reset();
      _selection.clearSelection();
      markNeedsLayout();
      return;
    }
    _applySyncEffect(effect, styleReset || openChanged, false);
  }

  CodeSyncEffect _syncContent({required bool initial}) =>
      _bandStore.syncFromController(
        _controller,
        _effectiveEnv,
        _parentCodeStyle,
        initial: initial,
        wrap: _config.wrap,
        folded: _config.folded,
        hasBoundedWidth: _hasBoundedWidth,
        highlight: _config.highlight,
      );

  void _syncRegistrar() {
    _selection
      ..registrar =
          (!attached ||
              _controller.isOpen ||
              _config.folded ||
              _config.hasExternalBody)
          ? null
          : _effectiveEnv.selectionRegistrar
      ..syncContentPresence();
  }

  void _syncIconPictures() => _icons.syncForSurface(
    language: _controller.language,
    isOpen: _controller.isOpen,
    env: _effectiveEnv,
    config: _config,
    isAlive: () => !_disposed && attached,
    onLoaded: markNeedsPaint,
  );

  double _layoutHeaderActions(double outerMaxW) => _chrome.layoutHeaderActions(
    env: _effectiveEnv,
    config: _config,
    isOpen: _controller.isOpen,
    outerMaxW: outerMaxW,
    hasBoundedWidth: _hasBoundedWidth,
  );

  double _layoutHeader(CodeSurfaceEnv env, double outerMaxW) {
    final iconSize = StreamingCodeMetrics.iconBase * env.iconScale;
    final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
    final cachedLabelH = _chrome.labelPainter?.height ?? 0.0;
    _chrome.headerHeight =
        StreamingCodeMetrics.padV * 2.0 +
        math.max(actionDim, math.max(iconSize, cachedLabelH));
    final actionsW = _layoutHeaderActions(outerMaxW);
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
    final lp = _chrome.labelPainter;
    if (_chrome.labelDirty ||
        lp == null ||
        _bandStore.bandsNeedRelayout ||
        (_lastLabelMaxW != labelMaxW &&
            (lp.didExceedMaxLines || labelMaxW < lp.width)) ||
        _lastLabelIsOpen != _controller.isOpen ||
        (!_controller.isOpen && _bandStore.gutterDirty)) {
      _chrome.layoutHeaderLabel(
        env: env,
        language: _controller.language,
        totalLineCount: _bandStore.totalLineCount,
        isOpen: _controller.isOpen,
        maxLabelWidth: labelMaxW,
      );
      _lastLabelMaxW = labelMaxW;
      _lastLabelIsOpen = _controller.isOpen;
      if (actionsW > 0) _layoutHeaderActions(outerMaxW);
    }
    return actionsW;
  }

  @override
  void performLayout() {
    debugPerformLayoutCount++;
    final env = _effectiveEnv;
    _hasBoundedWidth = constraints.hasBoundedWidth;
    final outerMaxW = _hasBoundedWidth ? constraints.maxWidth : double.infinity;
    final actionsW = _layoutHeader(env, outerMaxW);

    if (_config.hasExternalBody ||
        (_config.folded && _config.foldProgress <= 0.001)) {
      final w = _hasBoundedWidth
          ? outerMaxW
          : StreamingCodeMetrics.padStart +
                StreamingCodeMetrics.iconBase * env.iconScale +
                StreamingCodeMetrics.iconGap +
                (_chrome.labelPainter?.width ?? 0.0) +
                actionsW +
                StreamingCodeMetrics.padEnd;
      _hScroll.resetExtent();
      _notifyOverflow(false);
      size = constraints.constrain(Size(w, _chrome.headerHeight));
      return;
    }

    final wrap = _config.wrap;
    _chrome.layoutGutter(
      env: env,
      codeBands: _bandStore.bands,
      totalLineCount: _bandStore.totalLineCount,
      visible: !wrap && !_config.folded && !_config.hasExternalBody,
      forceRelayout: _bandStore.bandsNeedRelayout,
    );
    _bandStore.gutterDirty = false;
    final padL = wrap
        ? StreamingCodeMetrics.codeLWrapped
        : StreamingCodeMetrics.codeLUnwrapped;
    final padR = wrap
        ? StreamingCodeMetrics.codeRWrapped
        : StreamingCodeMetrics.codeRUnwrapped;
    _codeLeftX = _chrome.gutterWidth + padL;
    final viewportCodeW = _hasBoundedWidth
        ? math.max(0.0, outerMaxW - _chrome.gutterWidth - padL - padR)
        : double.infinity;
    _bandStore.layoutBands(
      controller: _controller,
      env: env,
      parentStyle: _parentCodeStyle,
      viewportCodeW: viewportCodeW,
      baseY: bodyTopY,
      wrap: wrap,
      highlight: _config.highlight,
    );
    final contentMaxW = math.max(
      _bandStore.bandsMaxWidth,
      _bandStore.activeWidth,
    );
    _hScroll.maxScrollExtentX = (!wrap && _hasBoundedWidth)
        ? math.max(0.0, contentMaxW - viewportCodeW)
        : 0.0;
    _hScroll.clampOffset();
    _notifyOverflow(_hScroll.maxScrollExtentX > 0.5);
    final fullBodyH =
        StreamingCodeMetrics.dividerH +
        StreamingCodeMetrics.codeV * 2.0 +
        _bandStore.bandsHeight +
        _bandStore.activeHeight;
    final totalW = _hasBoundedWidth
        ? outerMaxW
        : _chrome.gutterWidth + padL + contentMaxW + padR;
    size = constraints.constrain(
      Size(totalW, _chrome.headerHeight + fullBodyH * _config.foldProgress),
    );
  }

  void _notifyOverflow(bool overflowing) {
    if (_lastOverflow == overflowing) return;
    _lastOverflow = overflowing;
    _config.onOverflowChanged(overflowing);
  }

  void scrollBy(double dx) {
    if (_hScroll.scrollBy(dx)) markNeedsPaint();
  }

  void scrollToEdge({required bool start}) {
    if (_hScroll.scrollToEdge(start: start)) markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final painted = paintCodeBlockSurface(
      context.canvas,
      offset,
      size,
      fillPaint: _fillPaint,
      env: _effectiveEnv,
      config: _config,
      chrome: _chrome,
      bandStore: _bandStore,
      icon: codeLanguageIcon(_controller.language),
      pictures: _icons.pictures,
      hoveredAction: _hScroll.hoveredAction,
      codeLeftX: _codeLeftX,
      scrollOffsetX: _hScroll.scrollOffsetX,
      maxScrollExtentX: _hScroll.maxScrollExtentX,
      selectionRects: _selection.computeSelectionRects(),
    );
    debugLastPaintedCodeBands = painted.codeBands;
    debugLastPaintedGutterBands = painted.gutterBands;
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) =>
      _hScroll.handleEvent(
        event,
        chrome: _chrome,
        onAction: _config.onAction,
        onNeedsPaint: markNeedsPaint,
      );

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..isSemanticBoundary = true
      ..textDirection = _effectiveEnv.textDirection;
  }

  @override
  void assembleSemanticsNode(
    SemanticsNode node,
    SemanticsConfiguration config,
    Iterable<SemanticsNode> children,
  ) => _chrome.assembleSemantics(
    parentNode: node,
    parentConfig: config,
    existingChildren: children,
    env: _effectiveEnv,
    surfaceSize: size,
    showBody: !_config.folded && !_config.hasExternalBody,
  );

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.addListener(_onControllerChanged);
    _syncIconPictures();
    _syncRegistrar();
  }

  @override
  void detach() {
    _controller.removeListener(_onControllerChanged);
    _selection.registrar = null;
    super.detach();
  }

  @override
  void dispose() {
    _disposed = true;
    _selection.dispose();
    _chrome.dispose();
    _bandStore.disposePainters();
    _bandStore.bands.clear();
    super.dispose();
  }
}
