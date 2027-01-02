import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/bistre_viewport_zoom_controller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'diagram_lightbox_overlay.dart';
import 'markdown_code_card.dart'
    show
        artifactActionDimension,
        buildArtifactCarvedBody,
        buildArtifactCopyButton,
        buildArtifactHeaderStrip,
        buildDiagramFloatingBar,
        buildDiagramZoomResetChip,
        buildHoverFocusRegion,
        buildMarkdownCardFrame,
        resolveArtifactActionInk;

export 'diagram_lightbox_overlay.dart'
    show kDiagramMaxScale, kDiagramMinScale, kDiagramZoomStep;

/// Interactive architectural folio stage for Mermaid and SVG vector diagrams
/// backed by [BistreViewportZoomController].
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

  @override
  State<DiagramViewerStage> createState() => _DiagramViewerStageState();
}

class _DiagramViewerStageState extends State<DiagramViewerStage>
    with SingleTickerProviderStateMixin {
  final FolioOverlayController _lightboxCtrl = FolioOverlayController();
  late final BistreViewportZoomController _zoom = BistreViewportZoomController(
    vsync: this,
    minScale: kDiagramMinScale,
    maxScale: kDiagramMaxScale,
    stiffness: 380.0,
  );
  bool _hovered = false, _hasFocusWithin = false, _copied = false;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _zoom.snapIfReduced(_reduced);
  }

  @override
  void dispose() {
    _lightboxCtrl.dispose();
    _zoom.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.equal ||
          LogicalKeyboardKey.add ||
          LogicalKeyboardKey.numpadAdd:
        _zoom.zoomIn(reduced: _reduced);
      case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
        _zoom.zoomOut(reduced: _reduced);
      case LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0:
        _zoom.reset(reduced: _reduced);
      case LogicalKeyboardKey.escape when _zoom.isZoomed:
        _zoom.reset(reduced: _reduced);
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
    final zoomed = _zoom.isZoomed;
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
      semanticsLabel: l10n.t(label),
      onPressed: onPressed,
    );
    return <Widget>[
      zoomBtn(
        'diagram_zoom_out',
        L10nKey.viewerZoomOut,
        _zoom.canZoomOut ? () => _zoom.zoomOut(reduced: _reduced) : null,
        glyph: DiagramGlyphKind.minus,
      ),
      if (zoomed || showResetAtRest)
        buildDiagramZoomResetChip(
          theme: theme,
          phone: phone,
          zoomed: zoomed,
          scale: _zoom.scale,
          semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
          onReset: () => _zoom.reset(reduced: _reduced),
        ),
      zoomBtn(
        'diagram_zoom_in',
        L10nKey.viewerZoomIn,
        _zoom.canZoomIn ? () => _zoom.zoomIn(reduced: _reduced) : null,
        icon: BistreUiIcon.plus,
      ),
      zoomBtn('diagram_expand_lightbox', L10nKey.chatMermaidExpand, () {
        if (!_lightboxCtrl.isShowing) _lightboxCtrl.show();
      }, glyph: DiagramGlyphKind.expand),
    ];
  }

  Widget _buildCanvasBody(BuildContext context) {
    final canvas = GestureDetector(
      onDoubleTap: () => _zoom.isZoomed
          ? _zoom.reset(reduced: _reduced)
          : _zoom.zoomTo(1.5, reduced: _reduced),
      child: InteractiveViewer(
        transformationController: _zoom.transform,
        minScale: kDiagramMinScale,
        maxScale: kDiagramMaxScale,
        panEnabled: _zoom.isZoomed,
        child: widget.canvasBuilder(context, false),
      ),
    );
    return ColoredBox(
      color: widget.canvasBg,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: widget.useHorizontalScroller
            ? LayoutBuilder(
                builder: (_, constraints) {
                  final minInnerWidth = constraints.maxWidth.isFinite
                      ? math.max(0.0, constraints.maxWidth - 24.0)
                      : 0.0;
                  return FocusableHorizontalScroller(
                    fadeColor: widget.canvasBg,
                    padding: BistreSpacing.xy(12, 10),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minWidth: minInnerWidth),
                      child: Center(child: canvas),
                    ),
                  );
                },
              )
            : canvas,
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
    final bodySection = bistreColumn([
      const FolioDivider(),
      buildArtifactCarvedBody(
        theme,
        surfaceColor: widget.canvasBg,
        child: body,
      ),
    ], max: true);
    return widget.framed
        ? buildMarkdownCardFrame(
            theme,
            surfaceColor: sheetBg,
            header: header,
            body: bodySection,
          )
        : bistreColumn([header, bodySection], max: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context);
    final sheetBg =
        widget.sheetBg ?? (theme.isDark ? theme.bgCanvas : theme.bgElevated);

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
        child: ListenableBuilder(
          listenable: _zoom,
          builder: (ctx, _) {
            final revealTools =
                phone ||
                _hovered ||
                _hasFocusWithin ||
                _zoom.isZoomed ||
                _copied;
            final body = _buildCanvasBody(ctx);
            return widget.showHeader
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
          },
        ),
      ),
    );
  }
}
