import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/rendering.dart';

import '../../../design/theme/bistre_theme.dart';
import 'code_block_bands.dart';
import 'code_block_controller.dart';
import 'code_block_gutter.dart';
import 'code_block_interaction.dart';
import 'code_block_selection.dart';
import 'code_block_surface_layout.dart';
import 'streaming_code_block_paint.dart';

/// Unified body `RenderBox` serving both open streaming and committed code
/// blocks. Keeps laid-out line bands alive across fence closure with zero swaps.
class RenderCodeBlockSurface extends RenderBox
    implements CodeBandSelectionHost {
  RenderCodeBlockSurface({
    required CodeBlockController controller,
    required CodeSurfaceConfig config,
  }) : _controller = controller,
       _config = config {
    _selection = CodeBlockSelectionDelegate(this);
    _syncContent(initial: true);
  }

  CodeBlockController _controller;
  CodeSurfaceConfig _config;
  late final CodeBlockSelectionDelegate _selection;
  final CodeBandStore _bandStore = CodeBandStore();
  final CodeGutterLayout _gutter = CodeGutterLayout();
  final CodeHorizontalScrollDelegate _hScroll = CodeHorizontalScrollDelegate();
  final CodeSurfaceLayout _layout = CodeSurfaceLayout();
  final Paint _fillPaint = Paint();

  bool _disposed = false;
  TextStyle? _cachedParentDefaultStyle, _cachedParentCodeStyle;
  bool _cachedParentBold = false;
  BistreThemeData? _colorsTheme;
  bool? _colorsReduced;
  late Color _gutterBg, _gutterInk;

  @visibleForTesting
  int debugPerformLayoutCount = 0;
  @visibleForTesting
  int debugLastPaintedCodeBands = 0;
  @visibleForTesting
  int debugLastPaintedGutterBands = 0;
  @visibleForTesting
  int get debugGutterBandLayoutCount => _gutter.layoutCount;
  @visibleForTesting
  int debugGutterBandCount() => _gutter.bands.length;
  @visibleForTesting
  int get debugPainterDisposeCount => _bandStore.painterDisposeCount;
  @visibleForTesting
  int debugBandCount() => _bandStore.bands.length;
  @visibleForTesting
  String debugActiveLineText() => _bandStore.activeLineText;
  @visibleForTesting
  int debugLineCount() => _bandStore.totalLineCount;
  @visibleForTesting
  double debugGutterWidth() => _gutter.width;
  @visibleForTesting
  double debugMaxScrollExtentX() => _hScroll.maxScrollExtentX;
  @visibleForTesting
  double debugScrollOffsetX() => _hScroll.scrollOffsetX;
  @visibleForTesting
  bool debugHasSelectionRegistrar() => _selection.registrar != null;
  @visibleForTesting
  bool debugWrapped() => _config.wrap;
  @visibleForTesting
  String debugPlainText() => _controller.resolveFullCode();

  @override
  bool get hasCodeContent => _bandStore.hasContent;
  @override
  int get totalSelectableChars => _bandStore.totalSelectableChars;
  @override
  double get headerHeight => 0.0;
  @override
  double get bodyTopY => StreamingCodeMetrics.codeV;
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

  void _ensureGutterColors(BistreThemeData theme) {
    if (_colorsTheme == theme && _colorsReduced == theme.reducedEffects) return;
    final codeSurface = theme.codeCardSurface;
    _gutterBg = theme.reducedEffects
        ? codeSurface
        : theme.recessedSurfaceOn(
            codeSurface,
            lightDepth: 0.04,
            darkDepth: 0.26,
          );
    _gutterInk = Color(
      BistreContrast.solveSyntaxToken(
        _gutterBg.toARGB32(),
        (theme.reducedEffects ? theme.inkSecondary : theme.inkMuted).toARGB32(),
        minRatio: theme.reducedEffects ? 7.0 : 4.5,
      ),
    );
    _colorsTheme = theme;
    _colorsReduced = theme.reducedEffects;
  }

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
    if (textLayoutChanged) _bandStore.gutterDirty = true;
    if (d.styleReset) {
      _bandStore.reset();
      _selection.clearSelection();
      _layout.invalidateBody();
    } else if (textLayoutChanged) {
      _bandStore.bandsNeedRelayout = true;
      _layout.invalidateBody();
    }
    final effect = _syncContent(initial: false);
    if (effect == CodeSyncEffect.layout) _layout.invalidateBody();
    _syncRegistrar();
    _applySyncEffect(effect, d.layoutChanged, d.paintOnlyChanged);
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
    if (openChanged || styleReset) _syncRegistrar();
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
        folded: false,
        hasBoundedWidth: _layout.hasBoundedWidth,
        highlight: _config.highlight,
      );

  void _syncRegistrar() {
    _selection
      ..registrar = (!attached || _controller.isOpen)
          ? null
          : _effectiveEnv.selectionRegistrar
      ..syncContentPresence();
  }

  @override
  void performLayout() {
    debugPerformLayoutCount++;
    final env = _effectiveEnv;
    _ensureGutterColors(env.theme);
    size = _layout.layout(
      constraints: constraints,
      controller: _controller,
      config: _config,
      env: env,
      parentCodeStyle: _parentCodeStyle,
      gutterInk: _gutterInk,
      gutter: _gutter,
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
    final env = _effectiveEnv;
    _ensureGutterColors(env.theme);
    final painted = paintCodeBlockBody(
      context.canvas,
      offset,
      size,
      fillPaint: _fillPaint,
      env: env,
      gutterBg: _gutterBg,
      gutter: _gutter,
      bandStore: _bandStore,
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
      _hScroll.handleEvent(event, onNeedsPaint: markNeedsPaint);

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.addListener(_onControllerChanged);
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
    _gutter.dispose();
    _bandStore.disposePainters();
    _bandStore.bands.clear();
    super.dispose();
  }
}
