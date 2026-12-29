import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/rendering.dart';

import '../../../design/primitives/bistre_icons.dart' show BistreUiIcon;
import 'code_block_bands.dart';
import 'code_block_controller.dart';
import 'code_block_header_layout.dart';
import 'code_block_interaction.dart';
import 'code_block_selection.dart';
import 'code_block_surface_layout.dart';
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
  final CodeSurfaceLayout _layout = CodeSurfaceLayout();
  final Paint _fillPaint = Paint();
  final Paint _strokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.0;

  bool _disposed = false;
  TextStyle? _cachedParentDefaultStyle, _cachedParentCodeStyle;
  bool _cachedParentBold = false;
  String? _cachedIconLang;
  BistreUiIcon _cachedLangIcon = BistreUiIcon.code;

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
  double get codeLeftX => _layout.codeLeftX;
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

  TextStyle get _parentCodeStyle {
    final env = _effectiveEnv;
    final base = env.defaultStyle;
    final bold = env.boldText;
    if (!bold) return base;
    if (_cachedParentCodeStyle != null &&
        _cachedParentBold == bold &&
        _cachedParentDefaultStyle == base) {
      return _cachedParentCodeStyle!;
    }
    _cachedParentDefaultStyle = base;
    _cachedParentBold = bold;
    return _cachedParentCodeStyle = base.merge(
      const TextStyle(fontWeight: FontWeight.bold),
    );
  }

  BistreUiIcon _resolveLangIcon(String language) {
    if (_cachedIconLang == language) return _cachedLangIcon;
    _cachedIconLang = language;
    return _cachedLangIcon = codeLanguageIcon(language);
  }

  bool _isAlive() => !_disposed && attached;

  void updateConfig({
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
  }) {
    if (!identical(_controller, controller)) {
      if (attached) _controller.removeListener(_onControllerChanged);
      _controller = controller;
      if (attached) _controller.addListener(_onControllerChanged);
    }
    final prev = _config;
    final oldEnv = _effectiveEnv;
    final nextEnv = _controller.env ?? config.env;
    final d = prev.diff(
      config,
      oldEnv: oldEnv,
      nextEnv: nextEnv,
      languageChanged: _bandStore.lastLanguage != _controller.language,
    );
    _config = config;
    final textLayoutChanged =
        d.styleReset ||
        prev.wrap != config.wrap ||
        oldEnv.textScaler != nextEnv.textScaler;
    final headerChanged =
        textLayoutChanged ||
        prev.folded != config.folded ||
        prev.isSvg != config.isSvg ||
        prev.previewSvg != config.previewSvg ||
        prev.hasSaveAction != config.hasSaveAction ||
        oldEnv.iconScale != nextEnv.iconScale ||
        oldEnv.l10n?.currentCatalog != nextEnv.l10n?.currentCatalog ||
        oldEnv.textDirection != nextEnv.textDirection;
    final iconsChanged =
        d.styleReset ||
        d.copiedChanged ||
        prev.isSvg != config.isSvg ||
        prev.previewSvg != config.previewSvg ||
        prev.hasSaveAction != config.hasSaveAction ||
        oldEnv.wrapOverrides != nextEnv.wrapOverrides;
    if (headerChanged) _chrome.labelDirty = true;
    if (textLayoutChanged ||
        prev.folded != config.folded ||
        prev.hasExternalBody != config.hasExternalBody) {
      _bandStore.gutterDirty = true;
    }
    if (iconsChanged) _syncIconPictures();
    if (d.styleReset) {
      _bandStore.reset();
      _selection.clearSelection();
      _layout.invalidateBody();
    } else if (textLayoutChanged) {
      _bandStore.bandsNeedRelayout = true;
      _layout.invalidateBody();
    } else if (headerChanged ||
        prev.hasExternalBody != config.hasExternalBody) {
      _layout.invalidateBody();
    }
    final effect = _syncContent(initial: false);
    if (effect == CodeSyncEffect.layout) _layout.invalidateBody();
    _syncRegistrar();
    _applySyncEffect(effect, d.layoutChanged, d.paintOnlyChanged);
    if (headerChanged ||
        d.copiedChanged ||
        prev.hasExternalBody != config.hasExternalBody) {
      markNeedsSemanticsUpdate();
    }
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
    if (effect == CodeSyncEffect.layout || styleReset || openChanged) {
      _layout.invalidateBody();
    }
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
      _layout.invalidateBody();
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
        hasBoundedWidth: _layout.hasBoundedWidth,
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
    isAlive: _isAlive,
    onLoaded: markNeedsPaint,
  );

  @override
  void performLayout() {
    debugPerformLayoutCount++;
    size = _layout.layout(
      constraints: constraints,
      controller: _controller,
      config: _config,
      env: _effectiveEnv,
      parentCodeStyle: _parentCodeStyle,
      chrome: _chrome,
      bandStore: _bandStore,
      hScroll: _hScroll,
    );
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
      strokePaint: _strokePaint,
      env: _effectiveEnv,
      config: _config,
      chrome: _chrome,
      bandStore: _bandStore,
      icon: _resolveLangIcon(_controller.language),
      pictures: _icons.pictures,
      hoveredAction: _hScroll.hoveredAction,
      codeLeftX: _layout.codeLeftX,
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
