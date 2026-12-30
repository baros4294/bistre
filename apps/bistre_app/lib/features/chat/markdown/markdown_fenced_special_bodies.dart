import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';
import 'markdown_code_card.dart' show buildLtrHorizontalScroller;

export 'markdown_code_card.dart'
    show isFencedDiffLanguage, isFencedTerminalLanguage;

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
