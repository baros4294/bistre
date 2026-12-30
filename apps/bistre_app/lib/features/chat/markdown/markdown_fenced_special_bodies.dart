import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart' show DiffLineKind;
import '../../../design/theme/bistre_theme.dart';
import '../timeline/tool_diff_blocks.dart' show DiffLinePalette;
import 'markdown_code_card.dart' show buildLtrHorizontalScroller;

export 'markdown_code_card.dart'
    show FencedTerminalBody, isFencedDiffLanguage, isFencedTerminalLanguage;

final RegExp _kHunkHeaderRe = RegExp(
  r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@',
);

/// Matches prompt-prefixed shell/terminal command lines (`$ `, `% `, `PS> `, `> `).
final RegExp kTerminalPromptLineRe = RegExp(
  r'^(?:[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+:[^\s]*\s*)?(PS>|\$|%|>)\s+(.*)$',
);

/// One parsed command or output band in a fenced terminal transcript.
final class TerminalTranscriptBand {
  const TerminalTranscriptBand({required this.isCommand, required this.lines});

  final bool isCommand;
  final List<String> lines;
}

/// Parses a shell/terminal block into alternating command and output bands when
/// it contains at least one prompt-prefixed command followed by non-prompt
/// output. Returns `null` for plain shell scripts.
List<TerminalTranscriptBand>? parseTerminalTranscript(String code) {
  final rawLines = code.split('\n');
  if (rawLines.length < 2) return null;
  final bands = <TerminalTranscriptBand>[];
  var hasCommand = false, hasOutput = false;
  for (final line in rawLines) {
    final isCmd = kTerminalPromptLineRe.hasMatch(line);
    if (isCmd) {
      hasCommand = true;
    } else if (line.trim().isNotEmpty) {
      hasOutput = true;
    }
    if (bands.isEmpty || bands.last.isCommand != isCmd) {
      bands.add(
        TerminalTranscriptBand(isCommand: isCmd, lines: <String>[line]),
      );
    } else {
      bands.last.lines.add(line);
    }
  }
  return (hasCommand && hasOutput) ? bands : null;
}

Color _solveContrast(Color bg, Color fg, {double minRatio = 7.0}) => Color(
  BistreContrast.solveSyntaxToken(
    bg.toARGB32(),
    fg.toARGB32(),
    minRatio: minRatio,
  ),
);

/// Resolves AAA-legible (`>= 7.0:1`) colors and start-edge stripes for fenced
/// diff/patch lines inside chat messages.
DiffLinePalette resolveFencedDiffPalette(
  BistreThemeData theme,
  DiffLineKind kind,
  Color surface,
) {
  final divider = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  const stripeWidth = 1.5;

  Color recessed(double light, double dark, {Color? reduced}) =>
      theme.reducedEffects
      ? (reduced ?? surface)
      : theme.recessedSurfaceOn(surface, lightDepth: light, darkDepth: dark);

  DiffLinePalette deltaPalette(Color accent) {
    Color wash(double darkA, double lightA, Color reduced) =>
        theme.reducedEffects
        ? reduced
        : BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? darkA : lightA),
            surface,
          );
    final bg = wash(0.14, 0.09, surface);
    final gutterBg = wash(0.21, 0.15, theme.bgSurface);
    return DiffLinePalette(
      bg: bg,
      gutterBg: gutterBg,
      signColor: _solveContrast(gutterBg, accent),
      codeColor: _solveContrast(bg, theme.inkPrimary),
      dividerColor: divider,
      stripe: _solveContrast(bg, accent),
      stripeWidth: stripeWidth,
    );
  }

  switch (kind) {
    case DiffLineKind.added:
      return deltaPalette(theme.statusOk);
    case DiffLineKind.removed:
      return deltaPalette(theme.statusErr);
    case DiffLineKind.hunk:
      final bg = recessed(0.045, 0.28, reduced: theme.bgSurface);
      final accent = _solveContrast(bg, theme.accentBrass);
      return DiffLinePalette(
        bg: bg,
        gutterBg: bg,
        signColor: accent,
        codeColor: accent,
        dividerColor: divider,
        stripe: accent,
        stripeWidth: stripeWidth,
      );
    case DiffLineKind.header:
      final bg = recessed(0.025, 0.16);
      final ink = _solveContrast(bg, theme.inkSecondary);
      return DiffLinePalette(
        bg: bg,
        gutterBg: bg,
        signColor: ink,
        codeColor: ink,
        dividerColor: divider,
      );
    case DiffLineKind.context || DiffLineKind.unknown:
      final gutterBg = recessed(0.03, 0.22);
      final ratio = theme.reducedEffects ? 7.0 : 4.5;
      return DiffLinePalette(
        bg: surface,
        gutterBg: gutterBg,
        signColor: _solveContrast(gutterBg, theme.inkMuted, minRatio: ratio),
        codeColor: _solveContrast(surface, theme.inkSecondary, minRatio: ratio),
        dividerColor: divider,
      );
  }
}

DiffLineKind _classifyDiffLine(String line) {
  if (line.startsWith('@@')) return DiffLineKind.hunk;
  if (line.startsWith('--- ') ||
      line.startsWith('+++ ') ||
      line.startsWith('diff ') ||
      line.startsWith('index ')) {
    return DiffLineKind.header;
  }
  if (line.startsWith('+')) return DiffLineKind.added;
  if (line.startsWith('-')) return DiffLineKind.removed;
  return DiffLineKind.context;
}

typedef _ParsedDiffRow = ({
  DiffLineKind kind,
  String sign,
  String body,
  int? lineNumber,
});

List<_ParsedDiffRow> _parseDiffRows(String code) {
  final rows = <_ParsedDiffRow>[];
  var oldLine = 1, newLine = 1;
  for (final line in code.split('\n')) {
    final kind = _classifyDiffLine(line);
    switch (kind) {
      case DiffLineKind.hunk:
        final m = _kHunkHeaderRe.firstMatch(line);
        if (m != null) {
          oldLine = int.tryParse(m.group(1)!) ?? oldLine;
          newLine = int.tryParse(m.group(2)!) ?? newLine;
        }
        rows.add((kind: kind, sign: '@@', body: line, lineNumber: null));
      case DiffLineKind.header:
        rows.add((kind: kind, sign: '', body: line, lineNumber: null));
      case DiffLineKind.added:
        rows.add((
          kind: kind,
          sign: '+',
          body: line.length > 1 ? line.substring(1) : '',
          lineNumber: newLine++,
        ));
      case DiffLineKind.removed:
        rows.add((
          kind: kind,
          sign: '-',
          body: line.length > 1 ? line.substring(1) : '',
          lineNumber: oldLine++,
        ));
      case DiffLineKind.context || DiffLineKind.unknown:
        final trimmed = line.startsWith(' ') ? line.substring(1) : line;
        rows.add((kind: kind, sign: ' ', body: trimmed, lineNumber: newLine++));
        oldLine++;
    }
  }
  return rows;
}

/// Fenced `diff`/`patch` body with semantic start-edge stripes, AAA-legible
/// addition/deletion washes, and LTR-isolated `+`/`-` gutters.
class FencedDiffBody extends StatelessWidget {
  const FencedDiffBody({
    super.key,
    required this.code,
    required this.wrap,
    required this.surface,
  });

  final String code;
  final bool wrap;
  final Color surface;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rows = _parseDiffRows(code);
    final maxLine = rows.fold<int>(
      1,
      (acc, r) => math.max(acc, r.lineNumber ?? 1),
    );
    final numWidth = math.max(24.0, maxLine.toString().length * 8.5 + 8.0);
    Widget buildRows(double minW) => Column(
      crossAxisAlignment: wrap
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rows.length; i++)
          wrap
              ? _FencedDiffLineRow(
                  key: ValueKey<String>('fenced_diff_row_$i'),
                  row: rows[i],
                  theme: theme,
                  surface: surface,
                  wrap: wrap,
                  numWidth: numWidth,
                )
              : ConstrainedBox(
                  constraints: BoxConstraints(minWidth: minW),
                  child: _FencedDiffLineRow(
                    key: ValueKey<String>('fenced_diff_row_$i'),
                    row: rows[i],
                    theme: theme,
                    surface: surface,
                    wrap: wrap,
                    numWidth: numWidth,
                  ),
                ),
      ],
    );
    return buildLtrHorizontalScroller(
      key: const ValueKey<String>('fenced_diff_body'),
      wrap: wrap,
      fadeColor: surface,
      padding: const EdgeInsetsDirectional.symmetric(vertical: 6),
      child: wrap
          ? buildRows(0.0)
          : LayoutBuilder(
              builder: (_, constraints) => buildRows(constraints.minWidth),
            ),
    );
  }
}

class _FencedDiffLineRow extends StatelessWidget {
  const _FencedDiffLineRow({
    super.key,
    required this.row,
    required this.theme,
    required this.surface,
    required this.wrap,
    required this.numWidth,
  });

  final _ParsedDiffRow row;
  final BistreThemeData theme;
  final Color surface;
  final bool wrap;
  final double numWidth;

  static const double _kWrappedGutterWidth = 30.0;

  Widget _buildGutterCells(DiffLinePalette pal, TextStyle codeStyle) {
    Widget cell(double width, String text, TextAlign align, TextStyle style) =>
        SizedBox(
          width: width,
          child: Text(
            text,
            textAlign: align,
            textDirection: TextDirection.ltr,
            softWrap: false,
            style: style,
          ),
        );
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(8, 2, 7, 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!wrap)
              cell(
                numWidth,
                row.lineNumber?.toString() ?? '',
                TextAlign.end,
                codeStyle.copyWith(
                  color: pal.signColor,
                  fontSize: (codeStyle.fontSize ?? 13.0) - 1.0,
                ),
              ),
            cell(
              14,
              row.sign,
              TextAlign.center,
              codeStyle.copyWith(
                color: pal.signColor,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGutter(DiffLinePalette pal, TextStyle codeStyle) => DecoratedBox(
    key: ValueKey<String>('fenced_diff_gutter_${row.kind.name}'),
    decoration: BoxDecoration(
      color: pal.gutterBg,
      border: BorderDirectional(end: BorderSide(color: pal.dividerColor)),
    ),
    child: _buildGutterCells(pal, codeStyle),
  );

  @override
  Widget build(BuildContext context) {
    final pal = resolveFencedDiffPalette(theme, row.kind, surface);
    final codeStyle = BistreTypography.codeBlock(
      pal.codeColor,
      config: theme.typography,
      tabularFigures: true,
    );
    final isHunk = row.kind == DiffLineKind.hunk;
    final showGutter = !isHunk && row.kind != DiffLineKind.header;
    final bodyPad = Padding(
      padding: EdgeInsetsDirectional.fromSTEB(
        showGutter ? 10 : 12,
        2,
        wrap ? 14 : 16,
        2,
      ),
      child: Text(
        row.body,
        textDirection: TextDirection.ltr,
        softWrap: wrap,
        style: isHunk
            ? codeStyle.copyWith(fontWeight: FontWeight.w600)
            : codeStyle,
      ),
    );
    final Widget rowContent;
    if (wrap && showGutter) {
      rowContent = Stack(
        children: [
          PositionedDirectional(
            start: 0,
            top: 0,
            bottom: 0,
            width: _kWrappedGutterWidth,
            child: DecoratedBox(
              key: ValueKey<String>('fenced_diff_gutter_${row.kind.name}'),
              decoration: BoxDecoration(
                color: pal.gutterBg,
                border: BorderDirectional(
                  end: BorderSide(color: pal.dividerColor),
                ),
              ),
            ),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: _kWrappedGutterWidth,
                child: _buildGutterCells(pal, codeStyle),
              ),
              Expanded(child: bodyPad),
            ],
          ),
        ],
      );
    } else {
      rowContent = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: wrap ? MainAxisSize.max : MainAxisSize.min,
        children: [
          if (showGutter) _buildGutter(pal, codeStyle),
          if (wrap) Expanded(child: bodyPad) else bodyPad,
        ],
      );
    }
    final stripeSide = pal.stripe != null
        ? BorderSide(color: pal.stripe!, width: pal.stripeWidth)
        : BorderSide.none;
    final border = isHunk
        ? BorderDirectional(
            top: BorderSide(color: pal.dividerColor),
            bottom: BorderSide(color: pal.dividerColor),
            start: stripeSide,
          )
        : (pal.stripe != null ? BorderDirectional(start: stripeSide) : null);
    final gutterInset = pal.stripe != null
        ? pal.stripeWidth
        : (showGutter ? (theme.reducedEffects ? 3.0 : 2.0) : 0.0);
    final content = gutterInset > 0
        ? Padding(
            padding: EdgeInsetsDirectional.only(start: gutterInset),
            child: rowContent,
          )
        : rowContent;
    return DecoratedBox(
      decoration: BoxDecoration(color: pal.bg, border: border),
      child: content,
    );
  }
}
