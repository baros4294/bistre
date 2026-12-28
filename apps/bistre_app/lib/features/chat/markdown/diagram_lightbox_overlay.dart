import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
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

const SpringDescription kDiagramSpring = SpringDescription(
  mass: 1.0,
  stiffness: 380.0,
  damping: 39.0,
);
const Tolerance kDiagramTolerance = Tolerance(distance: 0.002, velocity: 0.01);

/// Fullscreen architectural lightbox overlay for Mermaid and SVG vector diagrams.
/// Supports spring-animated zoom/pan/reset (`0 ms` under reduced motion) and
/// `+`, `-`, `0`, `Escape` keyboard navigation.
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
  final TransformationController _transform = TransformationController();
  late final AnimationController _spring = AnimationController.unbounded(
    vsync: this,
  );
  Matrix4 _fromMatrix = Matrix4.identity();
  Matrix4 _toMatrix = Matrix4.identity();
  double _scale = 1.0;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_onTransformChanged);
    _spring.addListener(_onSpringTick);
  }

  @override
  void dispose() {
    _spring
      ..removeListener(_onSpringTick)
      ..dispose();
    _transform
      ..removeListener(_onTransformChanged)
      ..dispose();
    _scope.dispose();
    super.dispose();
  }

  void _onTransformChanged() {
    final next = _transform.value.getMaxScaleOnAxis().clamp(
      kDiagramMinScale,
      kDiagramMaxScale,
    );
    if ((next - _scale).abs() >= 0.005) setState(() => _scale = next);
  }

  void _onSpringTick() {
    final t = _spring.value.clamp(0.0, 1.0);
    _transform.value = Matrix4Tween(begin: _fromMatrix, end: _toMatrix).lerp(t);
  }

  void _animateToScale(double nextScale) {
    final clamped = nextScale.clamp(kDiagramMinScale, kDiagramMaxScale);
    final target = (clamped - 1.0).abs() <= 0.01
        ? Matrix4.identity()
        : (Matrix4.identity()..scaleByDouble(clamped, clamped, 1.0, 1.0));
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _spring.stop();
      _transform.value = target;
      return;
    }
    _fromMatrix = _transform.value.clone();
    _toMatrix = target;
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
    if (key == LogicalKeyboardKey.escape) {
      widget.onClose();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.add ||
        key == LogicalKeyboardKey.numpadAdd) {
      _animateToScale(_scale + kDiagramZoomStep);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.minus ||
        key == LogicalKeyboardKey.numpadSubtract) {
      _animateToScale(_scale - kDiagramZoomStep);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
      _animateToScale(1.0);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  List<Widget> _buildZoomWidgets(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool phone,
  ) {
    final pct = '${(_scale * 100).round()}%';
    return <Widget>[
      BistreIconButton(
        key: const Key('diagram_lightbox_zoom_out'),
        iconBuilder: (c) =>
            DiagramGlyph(color: c, kind: DiagramGlyphKind.minus, size: 14),
        size: 14,
        dimension: 32,
        deferChrome: true,
        semanticsLabel: l10n.t(L10nKey.viewerZoomOut),
        onPressed: _scale > kDiagramMinScale + 0.01
            ? () => _animateToScale(_scale - kDiagramZoomStep)
            : null,
      ),
      TapTargetExpander(
        minSize: phone ? minTapTarget : 32,
        child: BistreInteractive(
          key: const Key('diagram_lightbox_zoom_reset'),
          semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
          onTap: () => _animateToScale(1.0),
          builder: (_, hovered, focused) => DecoratedBox(
            decoration: BoxDecoration(
              color: (hovered || focused) ? theme.hoverTint : null,
              borderRadius: BistreRadius.tiny,
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 8,
                vertical: 4,
              ),
              child: InkText.caption(
                pct,
                color: (_scale - 1.0).abs() > 0.01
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
      BistreIconButton(
        key: const Key('diagram_lightbox_zoom_in'),
        icon: BistreUiIcon.plus,
        size: 14,
        dimension: 32,
        deferChrome: true,
        semanticsLabel: l10n.t(L10nKey.viewerZoomIn),
        onPressed: _scale < kDiagramMaxScale - 0.01
            ? () => _animateToScale(_scale + kDiagramZoomStep)
            : null,
      ),
    ];
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool phone, {
    required bool compactZoomBar,
  }) {
    return Padding(
      padding: BistreSpacing.steb(16, 10, 10, 10),
      child: bistreRow(
        [
          widget.icon.glyph(15, theme.accentBrass),
          InkText.label(
            widget.title,
            color: theme.inkPrimary,
            singleLine: true,
            isHeader: true,
          ).exp,
          if (!compactZoomBar) ..._buildZoomWidgets(theme, l10n, phone),
          if (widget.onCopySource != null && widget.copySource != null)
            BistreCopyIconButton(
              dimension: 32,
              color: theme.inkSecondary,
              copiedColor: theme.statusOk,
              deferChrome: true,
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
  }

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
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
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
                                transformationController: _transform,
                                minScale: kDiagramMinScale,
                                maxScale: kDiagramMaxScale,
                                boundaryMargin: const EdgeInsetsDirectional.all(
                                  64,
                                ).resolve(TextDirection.ltr),
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsetsDirectional.all(
                                      24,
                                    ),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: widget.canvasBuilder(
                                        context,
                                        true,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (compactZoomBar) ...[
                          const FolioDivider(),
                          Padding(
                            padding: const EdgeInsetsDirectional.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: _buildZoomWidgets(theme, l10n, phone),
                            ),
                          ),
                        ],
                      ],
                    ),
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
    final w = size.width;
    final h = size.height;
    if (kind == DiagramGlyphKind.minus) {
      canvas.drawLine(Offset(w * 0.2, h * 0.5), Offset(w * 0.8, h * 0.5), p);
      return;
    }
    const inset = 0.16;
    const arm = 0.30;
    final l = w * inset, r = w * (1 - inset);
    final t = h * inset, b = h * (1 - inset);
    final ax = w * arm, ay = h * arm;
    final path = Path()
      ..moveTo(r - ax, t)
      ..lineTo(r, t)
      ..lineTo(r, t + ay)
      ..moveTo(l + ax, b)
      ..lineTo(l, b)
      ..lineTo(l, b - ay);
    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(_DiagramGlyphPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.kind != kind;
}
