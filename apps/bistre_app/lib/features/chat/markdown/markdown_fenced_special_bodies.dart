import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart' show DiffLineKind;
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/theme/bistre_theme.dart';
import '../timeline/tool_diff_blocks.dart' show DiffLinePalette;

final RegExp _kHunkHeaderRe = RegExp(
  r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@',
);
final RegExp _kPromptLineRe = RegExp(
  r'^(?:[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+:[^\s]*\s*)?(PS>|\$|%|>)\s+(.*)$',
);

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

/// Resolves AAA-legible (`>= 7.0:1`) colors and `2 px` (`3 px` High Contrast)
/// start-edge stripes for fenced diff/patch lines inside chat messages.
DiffLinePalette resolveFencedDiffPalette(
  BistreThemeData theme,
  DiffLineKind kind,
  Color surface,
) {
  final divider = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final stripeWidth = theme.reducedEffects ? 3.0 : 2.0;

  Color solveAaa(Color bg, Color fg) => Color(
    BistreContrast.solveSyntaxToken(
      bg.toARGB32(),
      fg.toARGB32(),
      minRatio: 7.0,
    ),
  );

  return switch (kind) {
    DiffLineKind.added => () {
      final bg = theme.reducedEffects
          ? surface
          : BistreHsv.blendOver(
              theme.statusOk.withValues(alpha: theme.isDark ? 0.14 : 0.09),
              surface,
            );
      final gutterBg = theme.reducedEffects
          ? theme.bgSurface
          : BistreHsv.blendOver(
              theme.statusOk.withValues(alpha: theme.isDark ? 0.21 : 0.15),
              surface,
            );
      final sign = solveAaa(gutterBg, theme.statusOk);
      return DiffLinePalette(
        bg: bg,
        gutterBg: gutterBg,
        signColor: sign,
        codeColor: solveAaa(bg, theme.inkPrimary),
        dividerColor: divider,
        stripe: solveAaa(bg, theme.statusOk),
        stripeWidth: stripeWidth,
      );
    }(),
    DiffLineKind.removed => () {
      final bg = theme.reducedEffects
          ? surface
          : BistreHsv.blendOver(
              theme.statusErr.withValues(alpha: theme.isDark ? 0.14 : 0.09),
              surface,
            );
      final gutterBg = theme.reducedEffects
          ? theme.bgSurface
          : BistreHsv.blendOver(
              theme.statusErr.withValues(alpha: theme.isDark ? 0.21 : 0.15),
              surface,
            );
      final sign = solveAaa(gutterBg, theme.statusErr);
      return DiffLinePalette(
        bg: bg,
        gutterBg: gutterBg,
        signColor: sign,
        codeColor: solveAaa(bg, theme.inkPrimary),
        dividerColor: divider,
        stripe: solveAaa(bg, theme.statusErr),
        stripeWidth: stripeWidth,
      );
    }(),
    DiffLineKind.hunk => () {
      final bg = theme.reducedEffects
          ? theme.bgSurface
          : theme.recessedSurfaceOn(
              surface,
              lightDepth: 0.045,
              darkDepth: 0.28,
            );
      final accent = solveAaa(bg, theme.accentBrass);
      return DiffLinePalette(
        bg: bg,
        gutterBg: bg,
        signColor: accent,
        codeColor: accent,
        dividerColor: divider,
        stripe: accent,
        stripeWidth: stripeWidth,
      );
    }(),
    DiffLineKind.header => () {
      final bg = theme.reducedEffects
          ? surface
          : theme.recessedSurfaceOn(
              surface,
              lightDepth: 0.025,
              darkDepth: 0.16,
            );
      final ink = solveAaa(bg, theme.inkSecondary);
      return DiffLinePalette(
        bg: bg,
        gutterBg: bg,
        signColor: ink,
        codeColor: ink,
        dividerColor: divider,
      );
    }(),
    DiffLineKind.context || DiffLineKind.unknown => () {
      final gutterBg = theme.reducedEffects
          ? surface
          : theme.recessedSurfaceOn(surface, lightDepth: 0.03, darkDepth: 0.22);
      return DiffLinePalette(
        bg: surface,
        gutterBg: gutterBg,
        signColor: Color(
          BistreContrast.solveSyntaxToken(
            gutterBg.toARGB32(),
            theme.inkMuted.toARGB32(),
            minRatio: theme.reducedEffects ? 7.0 : 4.5,
          ),
        ),
        codeColor: Color(
          BistreContrast.solveSyntaxToken(
            surface.toARGB32(),
            theme.inkSecondary.toARGB32(),
            minRatio: theme.reducedEffects ? 7.0 : 4.5,
          ),
        ),
        dividerColor: divider,
      );
    }(),
  };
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
  final rawLines = code.split('\n');
  final rows = <_ParsedDiffRow>[];
  var oldLine = 1, newLine = 1;
  for (final line in rawLines) {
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

/// Fenced `diff`/`patch` body with `2 px` (`3 px` High Contrast)
/// semantic start-edge stripes, AAA-legible addition/deletion washes, and
/// LTR-isolated `+`/`-` gutters.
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

    Widget buildRows() => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rows.length; i++)
          _FencedDiffLineRow(
            key: ValueKey<String>('fenced_diff_row_$i'),
            row: rows[i],
            theme: theme,
            surface: surface,
            wrap: wrap,
            numWidth: numWidth,
          ),
      ],
    );

    return Directionality(
      key: const ValueKey<String>('fenced_diff_body'),
      textDirection: TextDirection.ltr,
      child: wrap
          ? Padding(
              padding: const EdgeInsetsDirectional.symmetric(vertical: 6),
              child: buildRows(),
            )
          : LayoutBuilder(
              builder: (_, constraints) {
                final minW = constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : 0.0;
                return FocusableHorizontalScroller(
                  fadeColor: surface,
                  padding: const EdgeInsetsDirectional.symmetric(vertical: 6),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minWidth: minW),
                    child: IntrinsicWidth(child: buildRows()),
                  ),
                );
              },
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

  @override
  Widget build(BuildContext context) {
    final pal = resolveFencedDiffPalette(theme, row.kind, surface);
    final codeStyle = BistreTypography.codeBlock(
      pal.codeColor,
      config: theme.typography,
      tabularFigures: true,
    );
    final isHunk = row.kind == DiffLineKind.hunk;
    final isHeader = row.kind == DiffLineKind.header;
    final showGutter = !isHunk && !isHeader;

    final bodyText = Text(
      row.body,
      textDirection: TextDirection.ltr,
      softWrap: wrap,
      style: isHunk
          ? codeStyle.copyWith(fontWeight: FontWeight.w600)
          : codeStyle,
    );

    final rowContent = Row(
      crossAxisAlignment: wrap && showGutter
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.start,
      mainAxisSize: wrap ? MainAxisSize.max : MainAxisSize.min,
      children: [
        if (showGutter)
          DecoratedBox(
            key: ValueKey<String>('fenced_diff_gutter_${row.kind.name}'),
            decoration: BoxDecoration(
              color: pal.gutterBg,
              border: BorderDirectional(
                end: BorderSide(color: pal.dividerColor),
              ),
            ),
            child: SelectionContainer.disabled(
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(8, 2, 7, 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!wrap)
                      SizedBox(
                        width: numWidth,
                        child: Text(
                          row.lineNumber?.toString() ?? '',
                          textAlign: TextAlign.end,
                          textDirection: TextDirection.ltr,
                          softWrap: false,
                          style: codeStyle.copyWith(
                            color: pal.signColor,
                            fontSize: (codeStyle.fontSize ?? 13.0) - 1.0,
                          ),
                        ),
                      ),
                    SizedBox(
                      width: 14,
                      child: Text(
                        row.sign,
                        textAlign: TextAlign.center,
                        textDirection: TextDirection.ltr,
                        softWrap: false,
                        style: codeStyle.copyWith(
                          color: pal.signColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (wrap)
          Expanded(
            child: Padding(
              padding: EdgeInsetsDirectional.fromSTEB(
                showGutter ? 10 : 12,
                2,
                14,
                2,
              ),
              child: bodyText,
            ),
          )
        else
          Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              showGutter ? 10 : 12,
              2,
              16,
              2,
            ),
            child: bodyText,
          ),
      ],
    );

    final border = isHunk
        ? BorderDirectional(
            top: BorderSide(color: pal.dividerColor),
            bottom: BorderSide(color: pal.dividerColor),
            start: pal.stripe != null
                ? BorderSide(color: pal.stripe!, width: pal.stripeWidth)
                : BorderSide.none,
          )
        : (pal.stripe != null
              ? BorderDirectional(
                  start: BorderSide(color: pal.stripe!, width: pal.stripeWidth),
                )
              : null);

    final gutterInset = pal.stripe != null
        ? pal.stripeWidth
        : (showGutter ? (theme.reducedEffects ? 3.0 : 2.0) : 0.0);
    final paddedContent = gutterInset > 0
        ? Padding(
            padding: EdgeInsetsDirectional.only(start: gutterInset),
            child: rowContent,
          )
        : rowContent;

    return DecoratedBox(
      decoration: BoxDecoration(color: pal.bg, border: border),
      child: wrap && showGutter
          ? IntrinsicHeight(child: paddedContent)
          : paddedContent,
    );
  }
}

/// One parsed command or output band in a fenced terminal transcript.
final class TerminalTranscriptBand {
  const TerminalTranscriptBand({required this.isCommand, required this.lines});

  final bool isCommand;
  final List<String> lines;
}

/// Parses a shell/terminal block into alternating command and output bands when
/// it contains at least one prompt-prefixed command (`$ `, `% `, `PS> `, `> `)
/// followed by non-prompt output. Returns `null` for plain shell scripts.
List<TerminalTranscriptBand>? parseTerminalTranscript(String code) {
  final rawLines = code.split('\n');
  if (rawLines.length < 2) return null;
  final bands = <TerminalTranscriptBand>[];
  var hasCommand = false, hasOutput = false;
  for (final line in rawLines) {
    final isCmd = _kPromptLineRe.hasMatch(line);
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

/// Terminal command + output body with recessed command band and hairline
/// `1 px` hairline separation between command and output, and clean horizontal
/// scroll or line-wrap toggle without nested cards or pill clutter.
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
    final promptColor = Color(
      BistreContrast.solveSyntaxToken(
        cmdBg.toARGB32(),
        theme.accentBrass.toARGB32(),
        minRatio: minRatio,
      ),
    );
    final cmdInk = Color(
      BistreContrast.solveSyntaxToken(
        cmdBg.toARGB32(),
        theme.inkPrimary.toARGB32(),
        minRatio: minRatio,
      ),
    );
    final outInk = Color(
      BistreContrast.solveSyntaxToken(
        surface.toARGB32(),
        theme.inkSecondary.toARGB32(),
        minRatio: minRatio,
      ),
    );

    Widget buildBands() => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < bands.length; i++) ...[
          if (i > 0)
            SizedBox(
              key: ValueKey<String>('terminal_band_divider_$i'),
              height: 1,
              child: ColoredBox(color: dividerColor),
            ),
          _buildBand(
            bands[i],
            index: i,
            theme: theme,
            cmdBg: cmdBg,
            promptColor: promptColor,
            cmdInk: cmdInk,
            outInk: outInk,
          ),
        ],
      ],
    );

    return Directionality(
      key: const ValueKey<String>('fenced_terminal_body'),
      textDirection: TextDirection.ltr,
      child: wrap
          ? buildBands()
          : LayoutBuilder(
              builder: (_, constraints) {
                final minW = constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : 0.0;
                return FocusableHorizontalScroller(
                  fadeColor: surface,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minWidth: minW),
                    child: IntrinsicWidth(child: buildBands()),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildBand(
    TerminalTranscriptBand band, {
    required int index,
    required BistreThemeData theme,
    required Color cmdBg,
    required Color promptColor,
    required Color cmdInk,
    required Color outInk,
  }) {
    final baseStyle = BistreTypography.codeBlock(
      band.isCommand ? cmdInk : outInk,
      config: theme.typography,
      tabularFigures: true,
    );
    if (!band.isCommand) {
      return Padding(
        key: ValueKey<String>('terminal_output_band_$index'),
        padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 16, 12),
        child: Text(
          band.lines.join('\n'),
          textDirection: TextDirection.ltr,
          softWrap: wrap,
          style: baseStyle,
        ),
      );
    }
    final promptStyle = baseStyle.copyWith(
      color: promptColor,
      fontWeight: FontWeight.w600,
    );
    final cmdStyle = baseStyle.copyWith(fontWeight: FontWeight.w500);
    final spans = <InlineSpan>[];
    for (var i = 0; i < band.lines.length; i++) {
      if (i > 0) spans.add(const TextSpan(text: '\n'));
      final line = band.lines[i];
      final m = _kPromptLineRe.firstMatch(line);
      if (m != null) {
        final sigilEnd = line.indexOf(m.group(1)!) + m.group(1)!.length;
        spans
          ..add(TextSpan(text: line.substring(0, sigilEnd), style: promptStyle))
          ..add(TextSpan(text: line.substring(sigilEnd), style: cmdStyle));
      } else {
        spans.add(TextSpan(text: line, style: cmdStyle));
      }
    }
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
}
