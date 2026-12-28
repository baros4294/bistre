import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:vector_graphics/vector_graphics.dart' show PictureInfo;

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/engraved_icon.dart';
import 'code_block_bands.dart';
import 'code_block_controller.dart';
import 'code_block_header_layout.dart';
import 'code_block_selection.dart';
import 'markdown_code_card.dart' show codeLanguageIcon;
import 'streaming_code_block_paint.dart';

/// Unified `RenderBox` serving both open streaming and committed code blocks.
/// Keeps laid-out line bands alive across fence closure with zero widget swaps.
class RenderCodeBlockSurface extends RenderBox
    implements CodeBandSelectionHost {
  RenderCodeBlockSurface({
    required CodeBlockController controller,
    required CodeSurfaceEnv env,
    required bool wrap,
    required bool folded,
    required double foldProgress,
    required double foldTurns,
    required bool copied,
    required double copyProgress,
    required bool isSvg,
    required bool previewSvg,
    bool hasExternalBody = false,
    bool actionsProminent = true,
    bool highlight = true,
    required bool hasSaveAction,
    required ValueChanged<CodeActionKind> onAction,
    required ValueChanged<bool> onOverflowChanged,
  }) : _controller = controller,
       _env = env,
       _wrap = wrap,
       _folded = folded,
       _foldProgress = foldProgress,
       _foldTurns = foldTurns,
       _copied = copied,
       _copyProgress = copyProgress,
       _isSvg = isSvg,
       _previewSvg = previewSvg,
       _hasExternalBody = hasExternalBody,
       _actionsProminent = actionsProminent,
       _highlight = highlight,
       _hasSaveAction = hasSaveAction,
       _onAction = onAction,
       _onOverflowChanged = onOverflowChanged {
    _selection = CodeBlockSelectionDelegate(this);
    _syncIconPictures();
    _syncContent(initial: true);
  }

  CodeBlockController _controller;
  CodeSurfaceEnv _env;
  bool _wrap,
      _folded,
      _copied,
      _isSvg,
      _previewSvg,
      _hasExternalBody,
      _actionsProminent,
      _highlight,
      _hasSaveAction;
  double _foldProgress, _foldTurns, _copyProgress;
  ValueChanged<CodeActionKind> _onAction;
  ValueChanged<bool> _onOverflowChanged;

  late final CodeBlockSelectionDelegate _selection;
  final CodeBandStore _bandStore = CodeBandStore();
  final CodeSurfaceChromeState _chrome = CodeSurfaceChromeState();
  final Paint _fillPaint = Paint();
  final Map<String, PictureInfo?> _pictures = <String, PictureInfo?>{};
  final Set<String> _requestedPictures = <String>{};

  bool _lastOverflow = false, _hasBoundedWidth = true, _disposed = false;
  double _codeLeftX = 16.0, _scrollOffsetX = 0.0, _maxScrollExtentX = 0.0;
  double _lastLabelMaxW = double.nan;
  bool _lastLabelIsOpen = true;
  CodeActionKind? _hoveredAction;
  Offset? _dragStart;
  double _dragStartScrollX = 0.0;
  bool _draggingHorizontal = false;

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
  double debugMaxScrollExtentX() => _maxScrollExtentX;

  @visibleForTesting
  double debugScrollOffsetX() => _scrollOffsetX;

  @visibleForTesting
  bool debugHasSelectionRegistrar() => _selection.registrar != null;

  @visibleForTesting
  bool debugWrapped() => _wrap;

  @visibleForTesting
  bool debugFolded() => _folded;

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
  double get scrollOffsetX => _scrollOffsetX;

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

  CodeSurfaceEnv get _effectiveEnv => _controller.env ?? _env;

  TextStyle get _parentCodeStyle => _effectiveEnv.boldText
      ? _effectiveEnv.defaultStyle.merge(
          const TextStyle(fontWeight: FontWeight.bold),
        )
      : _effectiveEnv.defaultStyle;

  void updateConfig({
    required CodeBlockController controller,
    required CodeSurfaceEnv env,
    required bool wrap,
    required bool folded,
    required double foldProgress,
    required double foldTurns,
    required bool copied,
    required double copyProgress,
    required bool isSvg,
    required bool previewSvg,
    bool hasExternalBody = false,
    bool actionsProminent = true,
    bool highlight = true,
    required bool hasSaveAction,
    required ValueChanged<CodeActionKind> onAction,
    required ValueChanged<bool> onOverflowChanged,
  }) {
    if (!identical(_controller, controller)) {
      if (attached) _controller.removeListener(_onControllerChanged);
      _controller = controller;
      if (attached) _controller.addListener(_onControllerChanged);
    }
    final oldEnv = _effectiveEnv;
    final nextEnv = _controller.env ?? env;
    final copiedChanged = _copied != copied;
    final styleReset =
        oldEnv.theme != nextEnv.theme ||
        _bandStore.lastLanguage != _controller.language ||
        oldEnv.boldText != nextEnv.boldText ||
        oldEnv.defaultStyle != nextEnv.defaultStyle ||
        _highlight != highlight;
    final layoutChanged =
        styleReset ||
        _wrap != wrap ||
        _folded != folded ||
        (_foldProgress - foldProgress).abs() > 0.0001 ||
        _isSvg != isSvg ||
        _previewSvg != previewSvg ||
        _hasExternalBody != hasExternalBody ||
        _hasSaveAction != hasSaveAction ||
        oldEnv.textScaler != nextEnv.textScaler ||
        oldEnv.iconScale != nextEnv.iconScale ||
        oldEnv.l10n?.currentCatalog != nextEnv.l10n?.currentCatalog ||
        oldEnv.textDirection != nextEnv.textDirection;
    final paintOnlyChanged =
        (_foldTurns - foldTurns).abs() > 0.0001 ||
        copiedChanged ||
        _actionsProminent != actionsProminent ||
        (_copyProgress - copyProgress).abs() > 0.0001 ||
        oldEnv.dpr != nextEnv.dpr ||
        oldEnv.selectionColor != nextEnv.selectionColor;

    _env = env;
    _wrap = wrap;
    _folded = folded;
    _foldProgress = foldProgress;
    _foldTurns = foldTurns;
    _copied = copied;
    _copyProgress = copyProgress;
    _isSvg = isSvg;
    _previewSvg = previewSvg;
    _hasExternalBody = hasExternalBody;
    _actionsProminent = actionsProminent;
    _highlight = highlight;
    _hasSaveAction = hasSaveAction;
    _onAction = onAction;
    _onOverflowChanged = onOverflowChanged;

    if (layoutChanged) {
      _chrome.labelDirty = true;
      _bandStore.gutterDirty = true;
    }
    _syncIconPictures();
    if (styleReset) {
      _bandStore.reset();
      _selection.clearSelection();
    } else if (layoutChanged) {
      _bandStore.bandsNeedRelayout = true;
    }
    final effect = _syncContent(initial: false);
    _syncRegistrar();
    switch (effect) {
      case CodeSyncEffect.layout:
        markNeedsLayout();
      case CodeSyncEffect.paint:
        if (layoutChanged) {
          markNeedsLayout();
        } else {
          markNeedsPaint();
        }
      case CodeSyncEffect.none:
        if (layoutChanged) {
          markNeedsLayout();
        } else if (paintOnlyChanged) {
          markNeedsPaint();
        }
    }
    if (layoutChanged || copiedChanged) markNeedsSemanticsUpdate();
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
    if (nextEnv.theme != _env.theme) {
      _env = nextEnv;
      _bandStore.reset();
      _selection.clearSelection();
      markNeedsLayout();
      return;
    }
    switch (effect) {
      case CodeSyncEffect.layout:
        markNeedsLayout();
      case CodeSyncEffect.paint:
        if (styleReset || openChanged) {
          markNeedsLayout();
        } else {
          markNeedsPaint();
        }
      case CodeSyncEffect.none:
        if (styleReset || openChanged) markNeedsLayout();
    }
  }

  CodeSyncEffect _syncContent({required bool initial}) =>
      _bandStore.syncFromController(
        _controller,
        _effectiveEnv,
        _parentCodeStyle,
        initial: initial,
        wrap: _wrap,
        folded: _folded,
        hasBoundedWidth: _hasBoundedWidth,
        highlight: _highlight,
      );

  void _syncRegistrar() {
    final target =
        !attached || _controller.isOpen || _folded || _hasExternalBody
        ? null
        : _effectiveEnv.selectionRegistrar;
    _selection.registrar = target;
    _selection.syncContentPresence();
  }

  void _ensurePicture(BistreUiIcon icon) {
    final path = icon.assetPath;
    final cached = EngravedIcon.cachedPicture(path);
    if (cached != null) {
      _pictures[path] = cached;
      return;
    }
    if (!_requestedPictures.add(path)) return;
    unawaited(
      EngravedIcon.loadPicture(path).then((loaded) {
        if (_disposed || !attached || loaded == null) return;
        _pictures[path] = loaded;
        markNeedsPaint();
      }),
    );
  }

  void _syncIconPictures() {
    _ensurePicture(codeLanguageIcon(_controller.language));
    if (_controller.isOpen) return;
    _ensurePicture(BistreUiIcon.chevronUp);
    _ensurePicture(_copied ? BistreUiIcon.check : BistreUiIcon.copy);
    if (_effectiveEnv.wrapOverrides != null) _ensurePicture(BistreUiIcon.wrap);
    if (_hasSaveAction) _ensurePicture(BistreUiIcon.download);
    if (_isSvg) {
      _ensurePicture(_previewSvg ? BistreUiIcon.code : BistreUiIcon.diagram);
    }
  }

  double _layoutHeaderActions(double outerMaxW) => _chrome.layoutHeaderActions(
    env: _effectiveEnv,
    isOpen: _controller.isOpen,
    isSvg: _isSvg,
    previewSvg: _previewSvg,
    wrap: _wrap,
    folded: _folded,
    hasSaveAction: _hasSaveAction,
    copied: _copied,
    outerMaxW: outerMaxW,
    hasBoundedWidth: _hasBoundedWidth,
  );

  @override
  void performLayout() {
    debugPerformLayoutCount++;
    final env = _effectiveEnv;
    _hasBoundedWidth = constraints.hasBoundedWidth;
    final outerMaxW = _hasBoundedWidth ? constraints.maxWidth : double.infinity;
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
    final labelWidthChanged =
        lp != null &&
        _lastLabelMaxW != labelMaxW &&
        (lp.didExceedMaxLines || labelMaxW < lp.width);
    final labelNeedsLayout =
        _chrome.labelDirty ||
        lp == null ||
        _bandStore.bandsNeedRelayout ||
        labelWidthChanged ||
        _lastLabelIsOpen != _controller.isOpen ||
        (!_controller.isOpen && _bandStore.gutterDirty);
    if (labelNeedsLayout) {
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
    if (_hasExternalBody || (_folded && _foldProgress <= 0.001)) {
      final w = _hasBoundedWidth
          ? outerMaxW
          : StreamingCodeMetrics.padStart +
                iconSize +
                StreamingCodeMetrics.iconGap +
                (_chrome.labelPainter?.width ?? 0.0) +
                actionsW +
                StreamingCodeMetrics.padEnd;
      _maxScrollExtentX = _scrollOffsetX = 0.0;
      _notifyOverflow(false);
      size = constraints.constrain(Size(w, _chrome.headerHeight));
      return;
    }

    _chrome.layoutGutter(
      env: env,
      codeBands: _bandStore.bands,
      totalLineCount: _bandStore.totalLineCount,
      visible: !_wrap && !_folded && !_hasExternalBody,
      forceRelayout: _bandStore.bandsNeedRelayout,
    );
    _bandStore.gutterDirty = false;
    final padL = _wrap
        ? StreamingCodeMetrics.codeLWrapped
        : StreamingCodeMetrics.codeLUnwrapped;
    final padR = _wrap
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
      wrap: _wrap,
      highlight: _highlight,
    );
    final contentMaxW = math.max(
      _bandStore.bandsMaxWidth,
      _bandStore.activeWidth,
    );
    _maxScrollExtentX = (!_wrap && _hasBoundedWidth)
        ? math.max(0.0, contentMaxW - viewportCodeW)
        : 0.0;
    if (_scrollOffsetX > _maxScrollExtentX) _scrollOffsetX = _maxScrollExtentX;
    _notifyOverflow(_maxScrollExtentX > 0.5);

    final fullBodyH =
        StreamingCodeMetrics.dividerH +
        StreamingCodeMetrics.codeV * 2.0 +
        _bandStore.bandsHeight +
        _bandStore.activeHeight;
    final totalW = _hasBoundedWidth
        ? outerMaxW
        : _chrome.gutterWidth + padL + contentMaxW + padR;
    size = constraints.constrain(
      Size(totalW, _chrome.headerHeight + fullBodyH * _foldProgress),
    );
  }

  void _notifyOverflow(bool overflowing) {
    if (_lastOverflow == overflowing) return;
    _lastOverflow = overflowing;
    _onOverflowChanged(overflowing);
  }

  void scrollBy(double dx) {
    if (_maxScrollExtentX <= 0.5) return;
    final next = (_scrollOffsetX + dx).clamp(0.0, _maxScrollExtentX);
    if ((next - _scrollOffsetX).abs() < 0.5) return;
    _scrollOffsetX = next;
    markNeedsPaint();
  }

  void scrollToEdge({required bool start}) {
    if (_maxScrollExtentX <= 0.5) return;
    final next = start ? 0.0 : _maxScrollExtentX;
    if ((next - _scrollOffsetX).abs() < 0.5) return;
    _scrollOffsetX = next;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final env = _effectiveEnv;
    final icon = codeLanguageIcon(_controller.language);
    final painted = paintCodeBlockSurface(
      context.canvas,
      offset,
      size,
      fillPaint: _fillPaint,
      theme: env.theme,
      chromeColors: _chrome.resolveColors(env.theme),
      textDirection: env.textDirection,
      iconScale: env.iconScale,
      textScale: env.textScaler.scale(1.0),
      dpr: env.dpr,
      headerHeight: _chrome.headerHeight,
      foldProgress: _foldProgress,
      showBody: !_hasExternalBody,
      suppressOuterFrame: _hasExternalBody && !_folded,
      actionsProminent: _actionsProminent,
      icon: icon,
      iconPicture: _pictures[icon.assetPath],
      labelPainter: _chrome.labelPainter,
      actionSlots: _chrome.actionSlots,
      hoveredAction: _hoveredAction,
      foldTurns: _foldTurns,
      copyProgress: _copyProgress,
      copied: _copied,
      actionPictures: _pictures,
      svgTogglePainter: _chrome.svgTogglePainter,
      gutterWidth: _chrome.gutterWidth,
      gutterBands: _chrome.gutterBands,
      activeGutterPainter: _chrome.activeGutterPainter,
      hasActiveGutter: _chrome.hasActiveGutter,
      activeGutterHeight: _chrome.activeGutterHeight,
      codeLeftX: _codeLeftX,
      scrollOffsetX: _scrollOffsetX,
      maxScrollExtentX: _maxScrollExtentX,
      selectionRects: _selection.computeSelectionRects(),
      selectionColor: env.selectionColor,
      bands: _bandStore.bands,
      activePainter: _bandStore.activePainter,
      hasActiveLine: _bandStore.activeLineText.isNotEmpty,
      activeHeight: _bandStore.activeHeight,
    );
    debugLastPaintedCodeBands = painted.codeBands;
    debugLastPaintedGutterBands = painted.gutterBands;
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (event is PointerHoverEvent) {
      final hit = _chrome.hitAction(event.localPosition)?.kind;
      if (hit != _hoveredAction) {
        _hoveredAction = hit;
        markNeedsPaint();
      }
    } else if (event is PointerExitEvent && _hoveredAction != null) {
      _hoveredAction = null;
      markNeedsPaint();
    } else if (event is PointerScrollEvent && _maxScrollExtentX > 0.5) {
      if (event.scrollDelta.dx != 0.0) scrollBy(event.scrollDelta.dx);
    } else if (event is PointerDownEvent && event.buttons == kPrimaryButton) {
      _handlePrimaryDown(event.localPosition);
    } else if (event is PointerMoveEvent && _dragStart != null) {
      _handleDragMove(event.localPosition);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _dragStart = null;
      _draggingHorizontal = false;
    }
  }

  void _handlePrimaryDown(Offset localPosition) {
    final hit = _chrome.hitAction(localPosition);
    if (hit != null) {
      _onAction(hit.kind);
      return;
    }
    if (_maxScrollExtentX > 0.5 && localPosition.dy > _chrome.headerHeight) {
      _dragStart = localPosition;
      _dragStartScrollX = _scrollOffsetX;
      _draggingHorizontal = false;
    }
  }

  void _handleDragMove(Offset localPosition) {
    final delta = localPosition - _dragStart!;
    if (!_draggingHorizontal &&
        delta.dx.abs() > 8.0 &&
        delta.dx.abs() > delta.dy.abs() * 1.5) {
      _draggingHorizontal = true;
    }
    if (!_draggingHorizontal) return;
    final next = (_dragStartScrollX - delta.dx).clamp(0.0, _maxScrollExtentX);
    if ((next - _scrollOffsetX).abs() >= 0.5) {
      _scrollOffsetX = next;
      markNeedsPaint();
    }
  }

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
  ) {
    _chrome.assembleSemantics(
      parentNode: node,
      parentConfig: config,
      existingChildren: children,
      env: _effectiveEnv,
      surfaceSize: size,
      showBody: !_folded && !_hasExternalBody,
      onAction: _onAction,
    );
  }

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
