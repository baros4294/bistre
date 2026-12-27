import 'package:flutter/widgets.dart';

import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import 'code_syntax_highlighter.dart';

/// Multi-line editorial specimen exercising all 6 syntax token classes
/// (comment, keyword, function, type, string, number).
const String kEditorialSyntaxSpecimen =
    '// WAL checkpoint budget\n'
    'pub fn run_wal(limit: usize) -> Result<&str, Error> {\n'
    '    let retries = 3;\n'
    '    let mode = "TRUNCATE";\n'
    '    Ok(mode)\n'
    '}';

/// Right-aligned tabular-figure line-number gutter separated by a crisp 1 px hairline.
///
/// Wrapped in [SelectionContainer.disabled] so `Select All` and drag-copy never
/// include line numbers in the clipboard.
class CodeLineNumberGutter extends StatelessWidget {
  const CodeLineNumberGutter({
    super.key,
    required this.lineCount,
    this.verticalPadding = 12,
    this.surfaceColor,
  });

  final int lineCount;
  final double verticalPadding;
  final Color? surfaceColor;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final count = lineCount < 1 ? 1 : lineCount;
    final digits = count.toString().length;
    final minWidth = digits <= 2 ? 22.0 : (digits * 9.0 + 4.0);
    final baseStyle = BistreTypography.codeBlock(
      theme.inkMuted,
      config: theme.typography,
    );
    final dividerColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final baseSurface = surfaceColor ?? theme.codeCardSurface;
    final gutterBg = surfaceColor == null
        ? null
        : (theme.reducedEffects
              ? surfaceColor
              : theme.recessedSurfaceOn(
                  surfaceColor!,
                  lightDepth: 0.035,
                  darkDepth: 0.24,
                ));
    final effectiveBg = gutterBg ?? baseSurface;
    final gutterInk = Color(
      BistreContrast.solveSyntaxToken(
        effectiveBg.toARGB32(),
        (theme.reducedEffects ? theme.inkSecondary : theme.inkMuted).toARGB32(),
        minRatio: theme.reducedEffects ? 7.0 : 4.5,
      ),
    );
    final gutterStyle = baseStyle.copyWith(
      color: gutterInk,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    final buffer = StringBuffer();
    for (var i = 1; i <= count; i++) {
      if (i > 1) buffer.write('\n');
      buffer.write(i);
    }

    return SelectionContainer.disabled(
      child: DecoratedBox(
        key: const ValueKey<String>('code_line_number_gutter'),
        decoration: BoxDecoration(
          color: gutterBg,
          border: BorderDirectional(end: BorderSide(color: dividerColor)),
        ),
        child: Padding(
          padding: EdgeInsetsDirectional.fromSTEB(
            12,
            verticalPadding,
            10,
            verticalPadding,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: minWidth),
            child: Text(
              buffer.toString(),
              textAlign: TextAlign.end,
              textDirection: TextDirection.ltr,
              softWrap: false,
              style: gutterStyle,
            ),
          ),
        ),
      ),
    );
  }
}

/// Single-surface editorial syntax specimen shared by Settings Appearance and gallery sheets.
class BistreSyntaxSpecimen extends StatelessWidget {
  const BistreSyntaxSpecimen({
    super.key,
    this.code = kEditorialSyntaxSpecimen,
    this.language = 'rust',
    this.syntaxThemeIdOverride,
    this.metaLabel,
    this.showLineNumbers = true,
  });

  final String code, language;
  final String? syntaxThemeIdOverride, metaLabel;
  final bool showLineNumbers;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final override = syntaxThemeIdOverride ?? '';
    final surface = override.isNotEmpty
        ? BistreSyntaxPalette.forId(override, isDark: theme.isDark).background
        : theme.codeCardSurface;
    final divider = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final headerBg = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.50 : 0.56),
            surface,
          );
    final lines = code.isEmpty ? 1 : '\n'.allMatches(code).length + 1;
    final span = highlightCodeSpans(
      code,
      theme,
      syntaxThemeIdOverride: syntaxThemeIdOverride,
      language: language,
    );

    return ClipRRect(
      borderRadius: BistreRadius.surface,
      child: bistrePanel(
        surface,
        radius: BistreRadius.surface,
        border: divider,
        child: bistreColumn([
          SelectionContainer.disabled(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: headerBg,
                border: Border(bottom: BorderSide(color: divider)),
              ),
              child: const EdgeInsetsDirectional.fromSTEB(12, 6, 12, 6).pad(
                bistreRow([
                  const BistreIcon.accent(BistreUiIcon.code, size: 13),
                  const SizedBox(width: 7),
                  InkText.caption(
                    language,
                    color: theme.inkPrimary,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                  if (metaLabel != null && metaLabel!.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    InkText.caption(
                      metaLabel!,
                      color: theme.inkMuted,
                      singleLine: true,
                      tabularFigures: true,
                    ).exp,
                  ] else
                    const Spacer(),
                ], max: true),
              ),
            ),
          ),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (showLineNumbers)
                  CodeLineNumberGutter(
                    lineCount: lines,
                    verticalPadding: 10,
                    surfaceColor: surface,
                  ),
                Expanded(
                  child: FocusableHorizontalScroller(
                    fadeColor: surface,
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      12,
                      10,
                      14,
                      10,
                    ),
                    child: Text.rich(
                      span,
                      softWrap: false,
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
