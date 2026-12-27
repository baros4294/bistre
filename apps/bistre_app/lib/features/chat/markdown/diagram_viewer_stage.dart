import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'diagram_lightbox_overlay.dart';
import 'markdown_code_card.dart'
    show buildArtifactHeaderStrip, buildMarkdownCardFrame;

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

  void _bind({
    required VoidCallback onZoomIn,
    required VoidCallback onZoomOut,
    required VoidCallback onReset,
  }) {
    _onZoomIn = onZoomIn;
    _onZoomOut = onZoomOut;
    _onReset = onReset;
  }

  void _unbind() {
    _onZoomIn = null;
    _onZoomOut = null;
    _onReset = null;
  }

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

  void _bindController(DiagramViewportController ctrl) {
    ctrl._bind(
      onZoomIn: () => _animateTo(_scale + kDiagramZoomStep, _pan),
      onZoomOut: () => _animateTo(_scale - kDiagramZoomStep, _pan),
      onReset: () => _animateTo(1.0, Offset.zero),
    );
  }

  void _onSpringTick() {
    final t = _spring.value.clamp(0.0, 1.0);
    final nextScale = _fromScale + (_toScale - _fromScale) * t;
    final nextPan = Offset.lerp(_fromPan, _toPan, t) ?? _toPan;
    _applyTransform(nextScale, nextPan);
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
    final clampedScale = targetScale.clamp(kDiagramMinScale, kDiagramMaxScale);
    final clampedPan = (clampedScale - 1.0).abs() <= 0.01
        ? Offset.zero
        : targetPan;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _spring.stop();
      _applyTransform(clampedScale, clampedPan);
      return;
    }
    _fromScale = _scale;
    _toScale = clampedScale;
    _fromPan = _pan;
    _toPan = clampedPan;
    _spring
      ..stop()
      ..animateWith(
        SpringSimulation(
          kDiagramSpring,
          0.0,
          1.0,
          0.0,
          tolerance: kDiagramTolerance,
        ),
      ).ignore();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.add ||
        key == LogicalKeyboardKey.numpadAdd) {
      _animateTo(_scale + kDiagramZoomStep, _pan);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.minus ||
        key == LogicalKeyboardKey.numpadSubtract) {
      _animateTo(_scale - kDiagramZoomStep, _pan);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
      _animateTo(1.0, Offset.zero);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && _ctrl.isTransformed) {
      _animateTo(1.0, Offset.zero);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _buildZoomControls(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool phone,
    required bool showResetAtRest,
  }) {
    final dim = phone ? 30.0 : 26.0;
    final pct = '${(_scale * 100).round()}%';
    final zoomed = _ctrl.isTransformed;
    return bistreRow([
      BistreIconButton(
        key: const Key('diagram_zoom_out'),
        iconBuilder: (c) =>
            DiagramGlyph(color: c, kind: DiagramGlyphKind.minus, size: 13),
        size: 13,
        dimension: dim,
        deferChrome: true,
        semanticsLabel: l10n.t(L10nKey.viewerZoomOut),
        onPressed: _scale > kDiagramMinScale + 0.01
            ? () => _animateTo(_scale - kDiagramZoomStep, _pan)
            : null,
      ),
      if (zoomed || showResetAtRest)
        TapTargetExpander(
          minSize: phone ? minTapTarget : 26,
          child: BistreInteractive(
            key: const Key('diagram_zoom_reset'),
            semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
            onTap: () => _animateTo(1.0, Offset.zero),
            builder: (_, hovered, focused) => DecoratedBox(
              decoration: BoxDecoration(
                color: (hovered || focused) ? theme.hoverTint : null,
                borderRadius: BistreRadius.tiny,
                border: theme.reducedEffects && (hovered || focused)
                    ? Border.all(color: theme.borderControl)
                    : null,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 6,
                  vertical: 3,
                ),
                child: InkText.caption(
                  pct,
                  color: zoomed ? theme.accentBrass : theme.inkSecondary,
                  fontWeight: FontWeight.w500,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                ),
              ),
            ),
          ),
        ),
      BistreIconButton(
        key: const Key('diagram_zoom_in'),
        icon: BistreUiIcon.plus,
        size: 13,
        dimension: dim,
        deferChrome: true,
        semanticsLabel: l10n.t(L10nKey.viewerZoomIn),
        onPressed: _scale < kDiagramMaxScale - 0.01
            ? () => _animateTo(_scale + kDiagramZoomStep, _pan)
            : null,
      ),
      BistreIconButton(
        key: const Key('diagram_expand_lightbox'),
        iconBuilder: (c) =>
            DiagramGlyph(color: c, kind: DiagramGlyphKind.expand, size: 13),
        size: 13,
        dimension: dim,
        deferChrome: true,
        semanticsLabel: l10n.t(L10nKey.chatMermaidExpand),
        onPressed: () {
          if (!_lightboxCtrl.isShowing) _lightboxCtrl.show();
        },
      ),
    ], spacing: 2);
  }

  Widget _buildCanvasBody(BuildContext context) {
    final canvas = widget.canvasBuilder(context, false);
    final transformed =
        (_scale - 1.0).abs() > 0.005 || _pan.distanceSquared > 0.25
        ? ClipRect(
            child: GestureDetector(
              onScaleStart: (details) {
                _spring.stop();
                _gestureStartScale = _scale;
                _gestureStartFocal = details.localFocalPoint;
                _gestureStartPan = _pan;
              },
              onScaleUpdate: (details) {
                final nextScale = (_gestureStartScale * details.scale).clamp(
                  kDiagramMinScale,
                  kDiagramMaxScale,
                );
                _applyTransform(
                  nextScale,
                  _gestureStartPan +
                      (details.localFocalPoint - _gestureStartFocal),
                );
              },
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
    final inner = widget.useHorizontalScroller
        ? FocusableHorizontalScroller(
            fadeColor: widget.canvasBg,
            padding: BistreSpacing.xy(12, 10),
            child: transformed,
          )
        : transformed;
    return ColoredBox(
      color: widget.canvasBg,
      child: Directionality(textDirection: TextDirection.ltr, child: inner),
    );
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

    final Widget content;
    if (widget.showHeader) {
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
          RestAccessibleActions(
            visible: revealTools,
            collapseWhenHidden: false,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: bistreRow([
              _buildZoomControls(
                theme,
                l10n,
                phone: phone,
                showResetAtRest: false,
              ),
              ...widget.leadingHeaderActions,
              if (widget.onCopySource != null && widget.copySource != null)
                BistreCopyIconButton(
                  key: const Key('diagram_copy_source'),
                  dimension: phone ? 30 : 26,
                  color: theme.inkSecondary,
                  copiedColor: theme.statusOk,
                  deferChrome: true,
                  semanticsLabel:
                      widget.copySemanticsLabel ??
                      l10n.t(L10nKey.chatMermaidCopySource),
                  copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                  onCopiedChanged: (v) {
                    if (_copied != v && mounted) setState(() => _copied = v);
                  },
                  onCopy: () => widget.onCopySource!(widget.copySource!),
                ),
            ], spacing: 2),
          ),
        ],
      );
      content = widget.framed
          ? buildMarkdownCardFrame(
              theme,
              surfaceColor: sheetBg,
              children: [header, const FolioDivider(), body],
            )
          : bistreColumn([header, const FolioDivider(), body], max: true);
    } else {
      content = Stack(
        children: [
          body,
          PositionedDirectional(
            top: 8,
            end: 8,
            child: RestAccessibleActions(
              visible: revealTools,
              collapseWhenHidden: false,
              reduceMotionOverride: widget.reduceMotionOverride,
              child: bistrePanel(
                theme.bgElevated,
                radius: BistreRadius.control,
                border: theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 4,
                  vertical: 2,
                ),
                child: _buildZoomControls(
                  theme,
                  l10n,
                  phone: phone,
                  showResetAtRest: true,
                ),
              ),
            ),
          ),
        ],
      );
    }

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
      child: MouseRegion(
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: Focus(
          onKeyEvent: _handleKey,
          onFocusChange: (focused) {
            if (_hasFocusWithin != focused) {
              setState(() => _hasFocusWithin = focused);
            }
          },
          child: content,
        ),
      ),
    );
  }
}
