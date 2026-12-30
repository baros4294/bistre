import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import 'markdown_fenced_special_bodies.dart'
    show TerminalTranscriptBand, kTerminalPromptLineRe;

export 'code_wrap_scope.dart' show kCodeChunkLines;

/// Uniform header action button dimension (`30 dp` mobile, `26 dp` desktop).
double artifactActionDimension(bool phone) => phone ? 30.0 : 26.0;

/// Resolves APCA/WCAG-checked ink for artifact header actions at rest or hover.
Color resolveArtifactActionInk(
  BistreThemeData theme,
  Color surface, {
  required bool prominent,
}) => BistreAccentOption.readableInk(
  prominent
      ? (theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary)
      : theme.inkMuted,
  <Color>[surface],
  theme.inkPrimary,
);

/// Builds a standardized artifact header copy button with shared dimensions,
/// contrast-solved ink, and copied feedback handling.
Widget buildArtifactCopyButton({
  Key? key,
  required BistreThemeData theme,
  required Color ink,
  required bool phone,
  required String semanticsLabel,
  required String copiedSemanticsLabel,
  required ValueChanged<bool> onCopiedChanged,
  required VoidCallback onCopy,
  BistreUiIcon icon = BistreUiIcon.copy,
}) => BistreCopyIconButton(
  key: key,
  icon: icon,
  dimension: artifactActionDimension(phone),
  color: ink,
  copiedColor: theme.statusOk,
  deferChrome: true,
  semanticsLabel: semanticsLabel,
  copiedSemanticsLabel: copiedSemanticsLabel,
  onCopiedChanged: onCopiedChanged,
  onCopy: onCopy,
);

/// Tracks pointer hover and descendant keyboard focus without participating in
/// focus traversal, shared across code, table, math, and diagram artifacts.
Widget buildHoverFocusRegion({
  required ValueChanged<bool> onHoverChanged,
  required ValueChanged<bool> onFocusChanged,
  FocusOnKeyEventCallback? onKeyEvent,
  bool includeFocusSemantics = false,
  required Widget child,
}) => MouseRegion(
  onEnter: (_) => onHoverChanged(true),
  onExit: (_) => onHoverChanged(false),
  child: Focus(
    canRequestFocus: onKeyEvent != null,
    skipTraversal: onKeyEvent == null,
    includeSemantics: includeFocusSemantics,
    onKeyEvent: onKeyEvent,
    onFocusChange: onFocusChanged,
    child: child,
  ),
);

/// LTR-isolated code/transcript body that wraps in place or scrolls horizontally
/// while stretching to at least the available card width.
Widget buildLtrHorizontalScroller({
  Key? key,
  required bool wrap,
  required Color fadeColor,
  EdgeInsetsGeometry? padding,
  required Widget child,
}) => Directionality(
  key: key,
  textDirection: TextDirection.ltr,
  child: wrap
      ? (padding != null ? Padding(padding: padding, child: child) : child)
      : LayoutBuilder(
          builder: (_, constraints) {
            final minW = constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : 0.0;
            return FocusableHorizontalScroller(
              fadeColor: fadeColor,
              padding: padding,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: minW),
                child: child,
              ),
            );
          },
        ),
);

/// Mixin for stateful widgets that briefly show a copied confirmation after copying.
mixin CopiedFeedbackMixin<T extends StatefulWidget> on State<T> {
  String copiedTag = '';
  Timer? _copiedFeedbackTimer;

  bool get copiedFeedback => copiedTag.isNotEmpty;

  void flashCopied([String tag = '1']) {
    setState(() => copiedTag = tag);
    _copiedFeedbackTimer?.cancel();
    _copiedFeedbackTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => copiedTag = '');
    });
  }

  @override
  void dispose() {
    _copiedFeedbackTimer?.cancel();
    super.dispose();
  }
}

/// Unified folio sheet shared by code, table, Mermaid, and Math artifacts.
Widget buildMarkdownCardFrame(
  BistreThemeData theme, {
  required List<Widget> children,
  Color? surfaceColor,
  Color? borderColor,
}) {
  final bg = surfaceColor ?? (theme.isDark ? theme.bgCanvas : theme.bgElevated);
  final stroke =
      borderColor ??
      (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
  return ClipRRect(
    borderRadius: BistreRadius.surface,
    child: DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BistreRadius.surface,
        border: Border.all(color: stroke),
      ),
      child: ColoredBox(color: bg, child: bistreColumn(children, max: true)),
    ),
  );
}

/// Calm blended tonal header strip shared across reading-stream artifact folio sheets.
Widget buildArtifactHeaderStrip(
  BistreThemeData theme, {
  required Color sheetSurface,
  required BistreUiIcon icon,
  required Widget label,
  required List<Widget> actions,
  bool fullRadius = false,
}) {
  final headerSurface = theme.reducedEffects
      ? theme.bgSurface
      : theme.recessedSurfaceOn(
          sheetSurface,
          lightDepth: 0.065,
          darkDepth: 0.34,
        );
  return SelectionContainer.disabled(
    child: bistrePanel(
      headerSurface,
      radius: fullRadius
          ? BistreRadius.surface
          : BorderRadius.vertical(top: BistreRadius.surface.topLeft),
      padding: const EdgeInsetsDirectional.fromSTEB(14, 6, 8, 6),
      child: bistreRow([
        BistreIcon.accent(icon, size: 13),
        const SizedBox(width: 7),
        label.exp,
        if (actions.isNotEmpty) bistreRow(actions, spacing: 2),
      ], max: true),
    ),
  );
}

/// True when a fenced code block language tag represents a unified diff or patch.
bool isFencedDiffLanguage(String language) =>
    switch (language.trim().toLowerCase()) {
      'diff' || 'patch' => true,
      _ => false,
    };

/// True when a fenced code block language tag represents a shell or terminal session.
bool isFencedTerminalLanguage(String language) =>
    switch (language.trim().toLowerCase()) {
      'sh' ||
      'bash' ||
      'zsh' ||
      'shell' ||
      'fish' ||
      'console' ||
      'terminal' ||
      'powershell' ||
      'ps1' ||
      'pwsh' ||
      'cmd' ||
      'bat' => true,
      _ => false,
    };

BistreUiIcon codeLanguageIcon(String language) {
  if (isFencedTerminalLanguage(language)) return BistreUiIcon.terminal;
  if (isFencedDiffLanguage(language)) return BistreUiIcon.edit;
  return switch (language.trim().toLowerCase()) {
    'sql' || 'csv' || 'tsv' => BistreUiIcon.tableGrid,
    'md' ||
    'markdown' ||
    'txt' ||
    'text' ||
    'plain' ||
    'yaml' ||
    'yml' ||
    'toml' ||
    'json' ||
    'xml' => BistreUiIcon.document,
    _ => BistreUiIcon.code,
  };
}

/// Terminal command + output body with recessed command band and hairline
/// `1 px` separation between command and output.
class FencedTerminalBody extends StatelessWidget {
  const FencedTerminalBody({
    super.key,
    required this.bands,
    required this.wrap,
    required this.surface,
  });

  final List<TerminalTranscriptBand> bands;
  final bool wrap;
  final Color surface;

  static Color _solve(Color bg, Color fg, double minRatio) => Color(
    BistreContrast.solveSyntaxToken(
      bg.toARGB32(),
      fg.toARGB32(),
      minRatio: minRatio,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dividerColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final cmdBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(surface, lightDepth: 0.038, darkDepth: 0.26);
    final minRatio = theme.reducedEffects ? 7.0 : 4.5;
    final promptColor = _solve(cmdBg, theme.accentBrass, minRatio);
    final cmdStyle = BistreTypography.codeBlock(
      _solve(cmdBg, theme.inkPrimary, minRatio),
      config: theme.typography,
      tabularFigures: true,
    );
    final outStyle = BistreTypography.codeBlock(
      _solve(surface, theme.inkSecondary, minRatio),
      config: theme.typography,
      tabularFigures: true,
    );
    Widget buildColumn(double minW) {
      Widget bound(Widget child) => wrap
          ? child
          : ConstrainedBox(
              constraints: BoxConstraints(minWidth: minW),
              child: child,
            );
      return Column(
        crossAxisAlignment: wrap
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < bands.length; i++) ...[
            if (i > 0)
              bound(
                SizedBox(
                  key: ValueKey<String>('terminal_band_divider_$i'),
                  height: 1,
                  child: ColoredBox(color: dividerColor),
                ),
              ),
            bound(
              _buildBand(
                bands[i],
                index: i,
                cmdBg: cmdBg,
                promptColor: promptColor,
                style: bands[i].isCommand ? cmdStyle : outStyle,
              ),
            ),
          ],
        ],
      );
    }

    return buildLtrHorizontalScroller(
      key: const ValueKey<String>('fenced_terminal_body'),
      wrap: wrap,
      fadeColor: surface,
      child: wrap
          ? buildColumn(0.0)
          : LayoutBuilder(
              builder: (_, constraints) => buildColumn(constraints.minWidth),
            ),
    );
  }

  Widget _buildBand(
    TerminalTranscriptBand band, {
    required int index,
    required Color cmdBg,
    required Color promptColor,
    required TextStyle style,
  }) {
    if (!band.isCommand) {
      return Padding(
        key: ValueKey<String>('terminal_output_band_$index'),
        padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 16, 12),
        child: Text(
          band.lines.join('\n'),
          textDirection: TextDirection.ltr,
          softWrap: wrap,
          style: style,
        ),
      );
    }
    final promptStyle = style.copyWith(
      color: promptColor,
      fontWeight: FontWeight.w600,
    );
    final cmdStyle = style.copyWith(fontWeight: FontWeight.w500);
    final spans = <InlineSpan>[
      for (var i = 0; i < band.lines.length; i++) ...[
        if (i > 0) const TextSpan(text: '\n'),
        ..._splitPromptSpans(band.lines[i], promptStyle, cmdStyle),
      ],
    ];
    return DecoratedBox(
      key: ValueKey<String>('terminal_command_band_$index'),
      decoration: BoxDecoration(color: cmdBg),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(14, 9, 16, 9),
        child: Text.rich(
          TextSpan(children: spans),
          textDirection: TextDirection.ltr,
          softWrap: wrap,
        ),
      ),
    );
  }

  List<InlineSpan> _splitPromptSpans(
    String line,
    TextStyle promptStyle,
    TextStyle cmdStyle,
  ) {
    final m = kTerminalPromptLineRe.firstMatch(line);
    if (m == null) return <InlineSpan>[TextSpan(text: line, style: cmdStyle)];
    final end = line.indexOf(m.group(1)!) + m.group(1)!.length;
    return <InlineSpan>[
      TextSpan(text: line.substring(0, end), style: promptStyle),
      TextSpan(text: line.substring(end), style: cmdStyle),
    ];
  }
}

/// Interactive zoom-percentage reset chip shared by [DiagramViewerStage].
Widget buildDiagramZoomResetChip({
  required BistreThemeData theme,
  required bool phone,
  required bool zoomed,
  required double scale,
  required String semanticsLabel,
  required VoidCallback onReset,
}) => TapTargetExpander(
  minSize: phone ? minTapTarget : 26,
  child: BistreInteractive(
    key: const Key('diagram_zoom_reset'),
    semanticsLabel: semanticsLabel,
    onTap: onReset,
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
          '${(scale * 100).round()}%',
          color: zoomed ? theme.accentBrass : theme.inkSecondary,
          fontWeight: FontWeight.w500,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
        ),
      ),
    ),
  ),
);

/// Floating top-end zoom bar used by [DiagramViewerStage] when header is hidden.
Widget buildDiagramFloatingBar({
  required BistreThemeData theme,
  required bool visible,
  required bool reduceMotionOverride,
  required List<Widget> actions,
  required Widget body,
}) => Stack(
  children: [
    body,
    PositionedDirectional(
      top: 8,
      end: 8,
      child: RestAccessibleActions(
        visible: visible,
        collapseWhenHidden: false,
        reduceMotionOverride: reduceMotionOverride,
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
          child: bistreRow(actions, spacing: 2),
        ),
      ),
    ),
  ],
);
