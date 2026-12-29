import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'diagram_viewer_stage.dart';
import 'markdown_code_card.dart'
    show
        artifactActionDimension,
        buildArtifactCopyButton,
        buildArtifactHeaderStrip,
        buildHoverFocusRegion,
        buildMarkdownCardFrame,
        resolveArtifactActionInk;
import 'mermaid_diagram_model.dart';
import 'mermaid_diagram_painter.dart';

export 'mermaid_diagram_model.dart' show MermaidLayoutMetrics;

/// Pure-Dart Mermaid vector diagram parser & `CustomPainter` renderer (zero WebView/JS).
/// Supports `flowchart`/`graph` (TD/LR), `sequenceDiagram`, `stateDiagram`, and `erDiagram`
/// rendered directly in Bistre's Sepia Day / Night theme palette.
class MermaidCanvasView extends StatefulWidget {
  const MermaidCanvasView({
    super.key,
    required this.source,
    required this.onCopySource,
    this.reduceMotionOverride = false,
  });

  static const double maxCanvasExtent = kMaxMermaidCanvasExtent;

  @visibleForTesting
  static int get debugActiveTextPainters => debugMermaidTextPainters;

  @visibleForTesting
  static Size debugComputeCanvasSize(String source) =>
      parseMermaidDiagram(source).computeCanvasSize();

  @visibleForTesting
  static ParsedMermaidDiagram debugParse(String source) =>
      parseMermaidDiagram(source);

  @visibleForTesting
  static MermaidLayoutMetrics debugMeasureLayout(
    String source, {
    double textScale = 1.0,
    BistreTypographyConfig typography = BistreTypographyConfig.defaults,
  }) => _measureLayout(
    parseMermaidDiagram(source),
    textScale: textScale,
    typography: typography,
  );

  static MermaidLayoutMetrics _measureLayout(
    ParsedMermaidDiagram diagram, {
    required double textScale,
    required BistreTypographyConfig typography,
  }) {
    final scale = textScale.isFinite ? textScale.clamp(1.0, 2.0) : 1.0;
    final scaler = TextScaler.linear(scale);
    final labelStyle = BistreTypography.captionMeta(
      BistreThemeData.warmSepia.inkPrimary,
      config: typography,
    );
    double measureH(String t, double w) =>
        measureMermaidTextHeight(t, w, labelStyle, textScaler: scaler);
    final maxW = diagram.kind == 'sequence'
        ? 112.0
        : (diagram.horizontal ? 118.0 : 138.0);
    final maxNodeH = diagram.nodes
        .take(64)
        .fold(0.0, (m, n) => math.max(m, measureH(n.label, maxW) + 16.0));
    final maxEdgeH = diagram.edges
        .take(64)
        .where((e) => e.label.isNotEmpty)
        .fold(0.0, (m, e) => math.max(m, measureH(e.label, 140.0)));
    final seqH = math.max(38.0, maxNodeH.ceilToDouble());
    final graphH = math.max(48.0, maxNodeH.ceilToDouble());
    final edgeH = math.max(20.0, maxEdgeH.ceilToDouble());
    return (
      seqBoxHeight: seqH,
      graphNodeHeight: graphH,
      edgeLabelHeight: edgeH,
      textScale: scale,
      canvasSize: diagram.computeCanvasSize(
        seqBoxHeight: seqH,
        graphNodeHeight: graphH,
        edgeLabelHeight: edgeH,
      ),
    );
  }

  final String source;
  final ValueChanged<String> onCopySource;
  final bool reduceMotionOverride;

  @override
  State<MermaidCanvasView> createState() => _MermaidCanvasViewState();
}

class _MermaidCanvasViewState extends State<MermaidCanvasView> {
  bool _showSource = false;
  bool _hovered = false;
  bool _hasFocusWithin = false;
  bool _sourceCopied = false;
  late ParsedMermaidDiagram _diagram;
  MermaidLayoutMetrics? _layout;
  Object? _layoutKey;

  @override
  void initState() {
    super.initState();
    _diagram = parseMermaidDiagram(widget.source);
  }

  @override
  void didUpdateWidget(covariant MermaidCanvasView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _diagram = parseMermaidDiagram(widget.source);
      _layout = null;
      _layoutKey = null;
    }
  }

  Widget _buildSourceCard({
    required BistreThemeData theme,
    required BistreLocalizationController l10n,
    required Color sheetBg,
    required Color canvasBg,
    required Widget headerLabel,
    required Widget sourceToggle,
    required bool phone,
  }) {
    final prominent = phone || _hovered || _hasFocusWithin || _sourceCopied;
    return buildMarkdownCardFrame(
      theme,
      surfaceColor: sheetBg,
      children: [
        buildArtifactHeaderStrip(
          theme,
          sheetSurface: sheetBg,
          icon: BistreUiIcon.diagram,
          label: headerLabel,
          actions: [
            sourceToggle,
            buildArtifactCopyButton(
              key: const Key('mermaid_copy_source'),
              theme: theme,
              ink: resolveArtifactActionInk(
                theme,
                sheetBg,
                prominent: prominent,
              ),
              phone: phone,
              semanticsLabel: l10n.t(L10nKey.chatMermaidCopySource),
              copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
              onCopiedChanged: (v) {
                if (_sourceCopied != v && mounted) {
                  setState(() => _sourceCopied = v);
                }
              },
              onCopy: () => widget.onCopySource(widget.source),
            ),
          ],
        ),
        const FolioDivider(),
        ColoredBox(
          color: canvasBg,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: FocusableHorizontalScroller(
              fadeColor: canvasBg,
              padding: const EdgeInsetsDirectional.all(12),
              child: InkText(
                widget.source.trim(),
                role: InkTextRole.codeBlock,
                color: theme.reducedEffects
                    ? theme.inkPrimary
                    : theme.inkSecondary,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final diagram = _diagram;
    final scale = textScaleOf(context).clamp(1.0, 2.0);
    final lKey = (widget.source, theme.typography, scale);
    if (_layout == null || _layoutKey != lKey) {
      _layoutKey = lKey;
      _layout = MermaidCanvasView._measureLayout(
        diagram,
        textScale: scale,
        typography: theme.typography,
      );
    }
    final layout = _layout!;
    final canvasSize = layout.canvasSize;
    final headerText = l10n.joinMeta([
      l10n.t(L10nKey.chatMermaidDiagramTitle),
      l10n.t(diagram.kindLabelKey),
    ]);
    final sheetBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;
    final canvasBg = theme.reducedEffects
        ? theme.bgCanvas
        : theme.recessedSurfaceOn(sheetBg, lightDepth: 0.025, darkDepth: 0.24);
    final phone = isPhoneWidth(context);
    final headerLabel = InkText(
      headerText,
      role: InkTextRole.sectionEyebrow,
      color: theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
      singleLine: true,
      tabularFigures: true,
    );
    final sourceToggle = BistreIconButton(
      key: const Key('mermaid_toggle_source'),
      icon: BistreUiIcon.code,
      size: 13,
      dimension: artifactActionDimension(phone),
      active: _showSource,
      deferChrome: true,
      semanticsLabel: l10n.t(L10nKey.modeCode),
      onPressed: () => setState(() => _showSource = !_showSource),
    );
    final Widget stage = (_showSource || diagram.nodes.isEmpty)
        ? _buildSourceCard(
            theme: theme,
            l10n: l10n,
            sheetBg: sheetBg,
            canvasBg: canvasBg,
            headerLabel: headerLabel,
            sourceToggle: sourceToggle,
            phone: phone,
          )
        : DiagramViewerStage(
            title: headerText,
            sheetBg: sheetBg,
            canvasBg: canvasBg,
            copySource: widget.source,
            onCopySource: widget.onCopySource,
            copySemanticsLabel: l10n.t(L10nKey.chatMermaidCopySource),
            leadingHeaderActions: [sourceToggle],
            useHorizontalScroller: true,
            reduceMotionOverride: widget.reduceMotionOverride,
            canvasBuilder: (_, _) => Semantics(
              image: true,
              label: l10n.t(L10nKey.chatMermaidA11ySummary, {
                'kind': l10n.t(diagram.kindLabelKey),
                'nodes': diagram.nodes.length,
                'edges': diagram.edges.length,
              }),
              child: SizedBox(
                width: canvasSize.width,
                height: canvasSize.height,
                child: CustomPaint(
                  painter: MermaidDiagramPainter(
                    source: widget.source,
                    diagram: diagram,
                    theme: theme,
                    layout: layout,
                    canvasBg: canvasBg,
                  ),
                ),
              ),
            ),
          );

    return buildHoverFocusRegion(
      onHoverChanged: (v) {
        if (_hovered != v) setState(() => _hovered = v);
      },
      onFocusChanged: (v) {
        if (_hasFocusWithin != v) setState(() => _hasFocusWithin = v);
      },
      child: stage,
    );
  }
}
