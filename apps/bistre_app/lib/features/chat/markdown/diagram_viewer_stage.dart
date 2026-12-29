import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'diagram_lightbox_overlay.dart';
import 'markdown_code_card.dart'
    show
        artifactActionDimension,
        buildArtifactCopyButton,
        buildArtifactHeaderStrip,
        buildDiagramFloatingBar,
        buildDiagramZoomResetChip,
        buildHoverFocusRegion,
        buildMarkdownCardFrame,
        resolveArtifactActionInk;

export 'diagram_lightbox_overlay.dart'
    show kDiagramMaxScale, kDiagramMinScale, kDiagramZoomStep;

/// Imperative zoom/pan controller for [DiagramViewerStage].
class DiagramViewportController extends ChangeNotifier {
  double _scale = 1.0;
  Offset _pan = Offset.zero;
  VoidCallback? _onZoomIn, _onZoomOut, _onReset;

  double get scale => _scale;
  Offset get pan => _pan;
  int get percent => (_scale * 100).round();
  bool get isTransformed =>
      (_scale - 1.0).abs() > 0.01 || _pan.distanceSquared > 0.5;
  bool get canZoomOut => _scale > kDiagramMinScale + 0.01;
  bool get canZoomIn => _scale < kDiagramMaxScale - 0.01;

  void _sync(double scale, Offset pan) {
    final s = scale.clamp(kDiagramMinScale, kDiagramMaxScale);
    if ((s - _scale).abs() < 0.002 && (pan - _pan).distanceSquared < 0.25) {
      return;
    }
    _scale = s;
    _pan = pan;
    notifyListeners();
  }

  void _bind(
    VoidCallback onZoomIn,
    VoidCallback onZoomOut,
    VoidCallback onReset,
  ) {
    _onZoomIn = onZoomIn;
    _onZoomOut = onZoomOut;
    _onReset = onReset;
  }

  void _unbind() => _onZoomIn = _onZoomOut = _onReset = null;

  void zoomIn() => _onZoomIn?.call();
  void zoomOut() => _onZoomOut?.call();
  void reset() => _onReset?.call();
}

/// Interactive architectural folio stage for Mermaid and SVG vector diagrams.
/// Provides spring-animated zoom/pan/reset (`0 ms` under reduced motion),
/// keyboard controls (`+`, `-`, `0`, `Escape`), hover/focus-reveal utility bar,
/// and fullscreen [DiagramLightboxOverlay].
class DiagramViewerStage extends StatefulWidget {
  const DiagramViewerStage({
    super.key,
    required this.title,
    required this.canvasBg,
    required this.canvasBuilder,
    this.sheetBg,
    this.icon = BistreUiIcon.diagram,
    this.copySource,
    this.onCopySource,
    this.copySemanticsLabel,
    this.leadingHeaderActions = const <Widget>[],
    this.useHorizontalScroller = false,
    this.framed = true,
    this.showHeader = true,
    this.reduceMotionOverride = false,
    this.controller,
  });

  final String title;
  final Color canvasBg;
  final Color? sheetBg;
  final BistreUiIcon icon;
  final Widget Function(BuildContext context, bool fullscreen) canvasBuilder;
  final String? copySource;
  final ValueChanged<String>? onCopySource;
  final String? copySemanticsLabel;
  final List<Widget> leadingHeaderActions;
  final bool useHorizontalScroller, framed, showHeader, reduceMotionOverride;
  final DiagramViewportController? controller;

  @override
  State<DiagramViewerStage> createState() => _DiagramViewerStageState();
}

class _DiagramViewerStageState extends State<DiagramViewerStage>
    with SingleTickerProviderStateMixin {
  final FolioOverlayController _lightboxCtrl = FolioOverlayController();
  late final DiagramViewportController _ownCtrl = DiagramViewportController();
  late final AnimationController _spring = AnimationController.unbounded(
    vsync: this,
  );
  double _scale = 1.0, _fromScale = 1.0, _toScale = 1.0;
  Offset _pan = Offset.zero, _fromPan = Offset.zero, _toPan = Offset.zero;
  double _gestureStartScale = 1.0;
  Offset _gestureStartFocal = Offset.zero, _gestureStartPan = Offset.zero;
  bool _hovered = false, _hasFocusWithin = false, _copied = false;

  DiagramViewportController get _ctrl => widget.controller ?? _ownCtrl;

  @override
  void initState() {
    super.initState();
    _spring.addListener(_onSpringTick);
    _bindController(_ctrl);
  }

  @override
  void didUpdateWidget(covariant DiagramViewerStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _ownCtrl)._unbind();
      _bindController(_ctrl);
    }
  }

  @override
  void dispose() {
    _ctrl._unbind();
    _spring
      ..removeListener(_onSpringTick)
      ..dispose();
    _ownCtrl.dispose();
    super.dispose();
  }

  void _bindController(DiagramViewportController ctrl) => ctrl._bind(
    () => _animateTo(_scale + kDiagramZoomStep, _pan),
    () => _animateTo(_scale - kDiagramZoomStep, _pan),
    () => _animateTo(1.0, Offset.zero),
  );

  void _onSpringTick() {
    final t = _spring.value.clamp(0.0, 1.0);
    _applyTransform(
      _fromScale + (_toScale - _fromScale) * t,
      Offset.lerp(_fromPan, _toPan, t) ?? _toPan,
    );
  }

  void _applyTransform(double scale, Offset pan) {
    final s = scale.clamp(kDiagramMinScale, kDiagramMaxScale);
    final p = (s - 1.0).abs() <= 0.01 ? Offset.zero : pan;
    if ((s - _scale).abs() < 0.001 && (p - _pan).distanceSquared < 0.01) return;
    setState(() {
      _scale = s;
      _pan = p;
    });
    _ctrl._sync(s, p);
  }

  void _animateTo(double targetScale, Offset targetPan) {
    final s = targetScale.clamp(kDiagramMinScale, kDiagramMaxScale);
    final p = (s - 1.0).abs() <= 0.01 ? Offset.zero : targetPan;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _spring.stop();
      _applyTransform(s, p);
      return;
    }
    _fromScale = _scale;
    _toScale = s;
    _fromPan = _pan;
    _toPan = p;
    final sim = SpringSimulation(
      kDiagramSpring,
      0.0,
      1.0,
      0.0,
      tolerance: kDiagramTolerance,
    );
    _spring
      ..stop()
      ..animateWith(sim).ignore();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.equal ||
          LogicalKeyboardKey.add ||
          LogicalKeyboardKey.numpadAdd:
        _animateTo(_scale + kDiagramZoomStep, _pan);
      case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
        _animateTo(_scale - kDiagramZoomStep, _pan);
      case LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0:
        _animateTo(1.0, Offset.zero);
      case LogicalKeyboardKey.escape when _ctrl.isTransformed:
        _animateTo(1.0, Offset.zero);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  List<Widget> _buildZoomActionItems(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool phone,
    required bool showResetAtRest,
  }) {
    final dim = artifactActionDimension(phone);
    final zoomed = _ctrl.isTransformed;
    Widget zoomBtn(
      String key,
      L10nKey label,
      VoidCallback? onPressed, {
      BistreUiIcon? icon,
      DiagramGlyphKind? glyph,
    }) => BistreIconButton(
      key: Key(key),
      icon: icon,
      iconBuilder: glyph == null
          ? null
          : (c) => DiagramGlyph(color: c, kind: glyph, size: 13),
      size: 13,
      dimension: dim,
      deferChrome: true,
      semanticsLabel: l10n.t(label),
      onPressed: onPressed,
    );
    return <Widget>[
      zoomBtn(
        'diagram_zoom_out',
        L10nKey.viewerZoomOut,
        _scale > kDiagramMinScale + 0.01
            ? () => _animateTo(_scale - kDiagramZoomStep, _pan)
            : null,
        glyph: DiagramGlyphKind.minus,
      ),
      if (zoomed || showResetAtRest)
        buildDiagramZoomResetChip(
          theme: theme,
          phone: phone,
          zoomed: zoomed,
          scale: _scale,
          semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
          onReset: () => _animateTo(1.0, Offset.zero),
        ),
      zoomBtn(
        'diagram_zoom_in',
        L10nKey.viewerZoomIn,
        _scale < kDiagramMaxScale - 0.01
            ? () => _animateTo(_scale + kDiagramZoomStep, _pan)
            : null,
        icon: BistreUiIcon.plus,
      ),
      zoomBtn('diagram_expand_lightbox', L10nKey.chatMermaidExpand, () {
        if (!_lightboxCtrl.isShowing) _lightboxCtrl.show();
      }, glyph: DiagramGlyphKind.expand),
    ];
  }

  Widget _buildCanvasBody(BuildContext context) {
    final canvas = widget.canvasBuilder(context, false);
    final transformed =
        (_scale - 1.0).abs() > 0.005 || _pan.distanceSquared > 0.25
        ? ClipRect(
            child: GestureDetector(
              onScaleStart: (d) {
                _spring.stop();
                _gestureStartScale = _scale;
                _gestureStartFocal = d.localFocalPoint;
                _gestureStartPan = _pan;
              },
              onScaleUpdate: (d) => _applyTransform(
                (_gestureStartScale * d.scale).clamp(
                  kDiagramMinScale,
                  kDiagramMaxScale,
                ),
                _gestureStartPan + (d.localFocalPoint - _gestureStartFocal),
              ),
              onDoubleTap: () => _animateTo(1.0, Offset.zero),
              child: Transform(
                alignment: Alignment.center,
                transform: Matrix4.identity()
                  ..translateByDouble(_pan.dx, _pan.dy, 0.0, 1.0)
                  ..scaleByDouble(_scale, _scale, 1.0, 1.0),
                child: canvas,
              ),
            ),
          )
        : GestureDetector(
            onDoubleTap: () => _animateTo(1.5, Offset.zero),
            child: canvas,
          );
    return ColoredBox(
      color: widget.canvasBg,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: widget.useHorizontalScroller
            ? FocusableHorizontalScroller(
                fadeColor: widget.canvasBg,
                padding: BistreSpacing.xy(12, 10),
                child: transformed,
              )
            : transformed,
      ),
    );
  }

  Widget _buildHeaderBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Widget body, {
    required bool phone,
    required bool revealTools,
    required Color sheetBg,
  }) {
    final header = buildArtifactHeaderStrip(
      theme,
      sheetSurface: sheetBg,
      icon: widget.icon,
      label: InkText(
        widget.title,
        role: InkTextRole.sectionEyebrow,
        color: theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
        singleLine: true,
        tabularFigures: true,
      ),
      actions: [
        ..._buildZoomActionItems(
          theme,
          l10n,
          phone: phone,
          showResetAtRest: false,
        ),
        ...widget.leadingHeaderActions,
        if (widget.onCopySource != null && widget.copySource != null)
          buildArtifactCopyButton(
            key: const Key('diagram_copy_source'),
            theme: theme,
            ink: resolveArtifactActionInk(
              theme,
              sheetBg,
              prominent: revealTools,
            ),
            phone: phone,
            semanticsLabel:
                widget.copySemanticsLabel ??
                l10n.t(L10nKey.chatMermaidCopySource),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            onCopiedChanged: (v) {
              if (_copied != v && mounted) setState(() => _copied = v);
            },
            onCopy: () => widget.onCopySource!(widget.copySource!),
          ),
      ],
    );
    final children = [header, const FolioDivider(), body];
    return widget.framed
        ? buildMarkdownCardFrame(
            theme,
            surfaceColor: sheetBg,
            children: children,
          )
        : bistreColumn(children, max: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context);
    final revealTools =
        phone || _hovered || _hasFocusWithin || _ctrl.isTransformed || _copied;
    final sheetBg =
        widget.sheetBg ?? (theme.isDark ? theme.bgCanvas : theme.bgElevated);
    final body = _buildCanvasBody(context);
    final content = widget.showHeader
        ? _buildHeaderBody(
            theme,
            l10n,
            body,
            phone: phone,
            revealTools: revealTools,
            sheetBg: sheetBg,
          )
        : buildDiagramFloatingBar(
            theme: theme,
            visible: revealTools,
            reduceMotionOverride: widget.reduceMotionOverride,
            actions: _buildZoomActionItems(
              theme,
              l10n,
              phone: phone,
              showResetAtRest: true,
            ),
            body: body,
          );

    return FolioOverlay(
      controller: _lightboxCtrl,
      reduceMotionOverride: widget.reduceMotionOverride,
      overlayBuilder: (_) => DiagramLightboxOverlay(
        title: widget.title,
        icon: widget.icon,
        canvasBg: widget.canvasBg,
        canvasBuilder: widget.canvasBuilder,
        copySource: widget.copySource,
        onCopySource: widget.onCopySource,
        copySemanticsLabel: widget.copySemanticsLabel,
        reduceMotionOverride: widget.reduceMotionOverride,
        onClose: _lightboxCtrl.hide,
      ),
      child: buildHoverFocusRegion(
        onKeyEvent: _handleKey,
        includeFocusSemantics: true,
        onHoverChanged: (v) {
          if (_hovered != v) setState(() => _hovered = v);
        },
        onFocusChanged: (v) {
          if (_hasFocusWithin != v) setState(() => _hasFocusWithin = v);
        },
        child: content,
      ),
    );
  }
}
