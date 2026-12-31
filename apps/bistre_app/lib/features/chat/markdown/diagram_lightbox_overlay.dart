import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_viewport_zoom_controller.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

const double kDiagramMinScale = 0.75;
const double kDiagramMaxScale = 3.0;
const double kDiagramZoomStep = 0.25;

/// Fullscreen architectural lightbox overlay for Mermaid and SVG vector diagrams
/// backed by [BistreViewportZoomController].
class DiagramLightboxOverlay extends StatefulWidget {
  const DiagramLightboxOverlay({
    super.key,
    required this.title,
    required this.icon,
    required this.canvasBg,
    required this.canvasBuilder,
    required this.onClose,
    this.copySource,
    this.onCopySource,
    this.copySemanticsLabel,
    this.reduceMotionOverride = false,
  });

  final String title;
  final BistreUiIcon icon;
  final Color canvasBg;
  final Widget Function(BuildContext context, bool fullscreen) canvasBuilder;
  final String? copySource;
  final ValueChanged<String>? onCopySource;
  final String? copySemanticsLabel;
  final bool reduceMotionOverride;
  final VoidCallback onClose;

  @override
  State<DiagramLightboxOverlay> createState() => _DiagramLightboxOverlayState();
}

class _DiagramLightboxOverlayState extends State<DiagramLightboxOverlay>
    with SingleTickerProviderStateMixin {
  final FocusScopeNode _scope = FocusScopeNode(debugLabel: 'diagram_lightbox');
  late final BistreViewportZoomController _zoom = BistreViewportZoomController(
    vsync: this,
    minScale: kDiagramMinScale,
    maxScale: kDiagramMaxScale,
    stiffness: 380.0,
  );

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
    _zoom.dispose();
    _scope.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        widget.onClose();
      case LogicalKeyboardKey.equal ||
          LogicalKeyboardKey.add ||
          LogicalKeyboardKey.numpadAdd:
        _zoom.zoomIn(reduced: _reduced);
      case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
        _zoom.zoomOut(reduced: _reduced);
      case LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0:
        _zoom.reset(reduced: _reduced);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget _buildZoomBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool phone,
  ) => ListenableBuilder(
    listenable: _zoom,
    builder: (_, _) => bistreRow([
      BistreIconButton(
        key: const Key('diagram_lightbox_zoom_out'),
        iconBuilder: (c) =>
            DiagramGlyph(color: c, kind: DiagramGlyphKind.minus, size: 14),
        size: 14,
        dimension: 32,
        semanticsLabel: l10n.t(L10nKey.viewerZoomOut),
        onPressed: _zoom.canZoomOut
            ? () => _zoom.zoomOut(reduced: _reduced)
            : null,
      ),
      AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: const Key('diagram_lightbox_zoom_reset'),
          semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
          onTap: () => _zoom.reset(reduced: _reduced),
          builder: (_, hovered, focused) => Center(
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: (hovered || focused) ? theme.hoverTint : null,
                borderRadius: BistreRadius.tiny,
              ),
              child: BistreSpacing.xy(8, 4).pad(
                InkText.caption(
                  '${_zoom.percent}%',
                  color: _zoom.isZoomed
                      ? theme.accentBrass
                      : theme.inkSecondary,
                  fontWeight: FontWeight.w600,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                ),
              ),
            ),
          ),
        ),
      ),
      BistreIconButton(
        key: const Key('diagram_lightbox_zoom_in'),
        icon: BistreUiIcon.plus,
        size: 14,
        dimension: 32,
        semanticsLabel: l10n.t(L10nKey.viewerZoomIn),
        onPressed: _zoom.canZoomIn
            ? () => _zoom.zoomIn(reduced: _reduced)
            : null,
      ),
    ], spacing: 2),
  );

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool phone, {
    required bool compactZoomBar,
  }) => BistreSpacing.steb(16, 10, 10, 10).pad(
    bistreRow(
      [
        widget.icon.glyph(15, theme.accentBrass),
        InkText.label(
          widget.title,
          color: theme.inkPrimary,
          singleLine: true,
          isHeader: true,
        ).exp,
        if (!compactZoomBar) _buildZoomBar(theme, l10n, phone),
        if (widget.onCopySource != null && widget.copySource != null)
          BistreCopyIconButton(
            dimension: 32,
            color: theme.inkSecondary,
            copiedColor: theme.statusOk,
            semanticsLabel:
                widget.copySemanticsLabel ??
                l10n.t(L10nKey.chatMermaidCopySource),
            copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
            onCopy: () => widget.onCopySource!(widget.copySource!),
          ),
        bistreCloseButton(
          l10n.t(L10nKey.shellClose),
          widget.onClose,
          size: 15,
          dimension: 32,
        ),
      ],
      spacing: 4,
      max: true,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    final phone = isPhoneWidth(context);
    final compactZoomBar = phone || media.width < 480.0;
    final maxW = (media.width * (phone ? 0.96 : 0.90)).clamp(288.0, 1180.0);
    final maxH = (media.height * (phone ? 0.88 : 0.86)).clamp(260.0, 860.0);

    return modalRouteSemantics(
      child: Stack(
        children: [
          Positioned.fill(
            child: overlayDismissBackdrop(
              context,
              onDismiss: widget.onClose,
              color: theme.scrim,
            ),
          ),
          Center(
            child: BistreOverlayFocusTrap(
              focusScopeNode: _scope,
              debugLabel: 'diagram_lightbox',
              onDismiss: widget.onClose,
              child: Focus(
                autofocus: true,
                onKeyEvent: _handleKey,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
                  child: FolioSurface(
                    key: const Key('diagram_lightbox_surface'),
                    tone: FolioTone.elevated,
                    borderRadius: BistreRadius.r14,
                    padding: EdgeInsetsDirectional.zero,
                    boxShadow: folioFloatingShadows(theme),
                    child: bistreColumn([
                      _buildHeader(
                        theme,
                        l10n,
                        phone,
                        compactZoomBar: compactZoomBar,
                      ),
                      const FolioDivider(),
                      Flexible(
                        child: ColoredBox(
                          color: widget.canvasBg,
                          child: Directionality(
                            textDirection: TextDirection.ltr,
                            child: InteractiveViewer(
                              transformationController: _zoom.transform,
                              minScale: kDiagramMinScale,
                              maxScale: kDiagramMaxScale,
                              boundaryMargin: const EdgeInsetsDirectional.all(
                                64,
                              ).resolve(TextDirection.ltr),
                              child: Center(
                                child: const EdgeInsetsDirectional.all(24).pad(
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: widget.canvasBuilder(context, true),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (compactZoomBar) ...[
                        const FolioDivider(),
                        BistreSpacing.xy(
                          12,
                          6,
                        ).pad(_buildZoomBar(theme, l10n, phone).centered),
                      ],
                    ]),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum DiagramGlyphKind { minus, expand }

class DiagramGlyph extends StatelessWidget {
  const DiagramGlyph({
    super.key,
    required this.color,
    required this.kind,
    required this.size,
  });

  final Color color;
  final DiagramGlyphKind kind;
  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size),
    painter: _DiagramGlyphPainter(color: color, kind: kind),
  );
}

final class _DiagramGlyphPainter extends CustomPainter {
  const _DiagramGlyphPainter({required this.color, required this.kind});

  final Color color;
  final DiagramGlyphKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.width <= 0 || size.height <= 0) return;
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width, h = size.height;
    if (kind == DiagramGlyphKind.minus) {
      canvas.drawLine(Offset(w * 0.2, h * 0.5), Offset(w * 0.8, h * 0.5), p);
      return;
    }
    const inset = 0.16, arm = 0.30;
    final l = w * inset, r = w * (1 - inset);
    final t = h * inset, b = h * (1 - inset);
    final ax = w * arm, ay = h * arm;
    canvas.drawPath(
      Path()
        ..moveTo(r - ax, t)
        ..lineTo(r, t)
        ..lineTo(r, t + ay)
        ..moveTo(l + ax, b)
        ..lineTo(l, b)
        ..lineTo(l, b - ay),
      p,
    );
  }

  @override
  bool shouldRepaint(_DiagramGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.kind != kind;
}
