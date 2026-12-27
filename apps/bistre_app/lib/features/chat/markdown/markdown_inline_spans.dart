import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../feed/search_highlight_spans.dart';
import 'math_folio_view.dart';

/// Builds a [Text.rich] widget for a sequence of inline [DisplayRun]s with
/// bidi isolation, inline math rendering, links, and search-highlight spans.
Widget buildMarkdownRunRichText(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n,
  List<DisplayRun> runs,
  TextStyle baseStyle, {
  required bool renderMath,
  required ValueChanged<String> onOpenLink,
  TextDirection? dir,
  TextAlign textAlign = TextAlign.start,
}) {
  final highlightCursor = SearchHighlightScope.maybeOf(context);
  final spans = buildMarkdownRunSpans(
    theme,
    l10n,
    runs,
    baseStyle,
    highlightCursor,
    renderMath: renderMath,
    onOpenLink: onOpenLink,
  );
  return Text.rich(
    TextSpan(style: baseStyle, children: spans),
    textAlign: textAlign,
    textDirection: dir ?? Directionality.of(context),
    locale: l10n == null ? null : Locale(l10n.activeLocale),
  );
}

/// Converts inline [DisplayRun]s into styled [InlineSpan]s.
List<InlineSpan> buildMarkdownRunSpans(
  BistreThemeData theme,
  BistreLocalizationController? l10n,
  List<DisplayRun> runs,
  TextStyle baseStyle,
  SearchHighlightCursor? highlightCursor, {
  required bool renderMath,
  required ValueChanged<String> onOpenLink,
}) {
  final spans = <InlineSpan>[];
  final isRtl = l10n?.textDirection == TextDirection.rtl;
  for (final run in runs) {
    _appendRunSpan(
      spans,
      run,
      theme: theme,
      l10n: l10n,
      baseStyle: baseStyle,
      highlightCursor: highlightCursor,
      isRtl: isRtl,
      renderMath: renderMath,
      onOpenLink: onOpenLink,
    );
  }
  return spans;
}

void _appendRunSpan(
  List<InlineSpan> spans,
  DisplayRun run, {
  required BistreThemeData theme,
  required BistreLocalizationController? l10n,
  required TextStyle baseStyle,
  required SearchHighlightCursor? highlightCursor,
  required bool isRtl,
  required bool renderMath,
  required ValueChanged<String> onOpenLink,
}) {
  final style = _applyRunStyle(baseStyle, run);
  switch (run.kind) {
    case 'text':
      _appendTextOrHighlight(spans, run.text, style, theme, highlightCursor);
    case 'code':
      final baseSize = baseStyle.fontSize ?? theme.typography.baseFontSizePx;
      final codeStyle =
          BistreTypography.codeBlock(
            theme.inkPrimary,
            config: theme.typography,
          ).copyWith(
            fontSize: (baseSize * 0.90).clamp(10.0, 26.0),
            backgroundColor: theme.reducedEffects
                ? theme.bgSurface
                : BistreHsv.blendOver(
                    theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.72 : 0.80,
                    ),
                    theme.bgCanvas,
                  ),
          );
      spans.add(
        TextSpan(text: ' ${_isolateLtr(l10n, run.text)} ', style: codeStyle),
      );
    case 'latex':
      spans.add(_buildLatexSpan(run, style, l10n, renderMath: renderMath));
    case 'link':
      spans.add(
        _buildLinkRunSpan(
          run,
          style: style,
          theme: theme,
          l10n: l10n,
          highlightCursor: highlightCursor,
          isRtl: isRtl,
          onOpenLink: onOpenLink,
        ),
      );
    case 'image':
      spans.add(
        _buildImageRunSpan(
          run,
          style: style,
          theme: theme,
          l10n: l10n,
          onOpenLink: onOpenLink,
        ),
      );
    case 'soft_break':
      spans.add(TextSpan(text: ' ', style: style));
    case 'hard_break':
      spans.add(TextSpan(text: '\n', style: style));
  }
}

InlineSpan _buildLatexSpan(
  DisplayRun run,
  TextStyle style,
  BistreLocalizationController? l10n, {
  required bool renderMath,
}) {
  if (!renderMath) {
    return TextSpan(text: '\$${run.text}\$', style: style);
  }
  unawaited(MathFontGate.ensureLoaded());
  return TextSpan(
    text: MathFolioView.renderInlineUnicode(run.text),
    semanticsLabel: l10n == null
        ? null
        : MathFolioView.renderInlineSpoken(run.text, l10n),
    style: style.copyWith(fontFamily: MathFontGate.family),
  );
}

InlineSpan _buildLinkRunSpan(
  DisplayRun run, {
  required TextStyle style,
  required BistreThemeData theme,
  required BistreLocalizationController? l10n,
  required SearchHighlightCursor? highlightCursor,
  required bool isRtl,
  required ValueChanged<String> onOpenLink,
}) {
  final url = run.url ?? run.text;
  final linkStyle = style.copyWith(
    color: theme.accentBrass,
    decoration: TextDecoration.underline,
    decorationColor: theme.accentBrass,
  );
  final isUrlLabel =
      run.text.startsWith('http://') || run.text.startsWith('https://');
  final label = isUrlLabel
      ? _isolateLtr(l10n, run.text)
      : (isRtl ? _isolate(l10n, run.text) : run.text);
  final childSpans = <InlineSpan>[];
  _appendTextOrHighlight(childSpans, label, linkStyle, theme, highlightCursor);
  return _buildLinkSpan(
    url: url,
    semanticsLabel: run.text.trim().isNotEmpty ? run.text : url,
    linkStyle: linkStyle,
    childSpans: childSpans,
    onOpenLink: onOpenLink,
  );
}

InlineSpan _buildImageRunSpan(
  DisplayRun run, {
  required TextStyle style,
  required BistreThemeData theme,
  required BistreLocalizationController? l10n,
  required ValueChanged<String> onOpenLink,
}) {
  final alt = run.text.trim();
  final url = (run.url ?? '').trim();
  final label = alt.isNotEmpty ? _isolate(l10n, alt) : _isolateLtr(l10n, url);
  final imgStyle = style.copyWith(color: theme.inkMuted);
  return _buildLinkSpan(
    url: url,
    semanticsLabel: alt.isNotEmpty ? alt : url,
    linkStyle: imgStyle,
    childSpans: [TextSpan(text: '[$label]', style: imgStyle)],
    onOpenLink: onOpenLink,
  );
}

String _isolate(BistreLocalizationController? l10n, String text) =>
    l10n?.isolate(text) ?? '\u2068$text\u2069';

String _isolateLtr(BistreLocalizationController? l10n, String text) =>
    l10n?.isolateLtr(text) ?? bidiIsolateLtr(text);

TextStyle _applyRunStyle(TextStyle base, DisplayRun run) {
  if (run.style == 0) return base;
  return base.copyWith(
    fontWeight: run.isBold ? FontWeight.w600 : base.fontWeight,
    fontStyle: run.isItalic ? FontStyle.italic : base.fontStyle,
    decoration: run.isStrike ? TextDecoration.lineThrough : base.decoration,
  );
}

InlineSpan _buildLinkSpan({
  required String url,
  required String semanticsLabel,
  required TextStyle linkStyle,
  required List<InlineSpan> childSpans,
  required ValueChanged<String> onOpenLink,
}) => WidgetSpan(
  alignment: PlaceholderAlignment.baseline,
  baseline: TextBaseline.alphabetic,
  child: PressableArea(
    link: true,
    label: semanticsLabel,
    excludeSemantics: true,
    borderRadius: BistreRadius.tiny,
    onPressed: () => onOpenLink(url),
    child: Text.rich(TextSpan(style: linkStyle, children: childSpans)),
  ),
);

void _appendTextOrHighlight(
  List<InlineSpan> spans,
  String text,
  TextStyle style,
  BistreThemeData theme,
  SearchHighlightCursor? highlightCursor,
) {
  if (highlightCursor != null) {
    final ranges = findSearchMatchRanges(text, highlightCursor.spec.query);
    final startOccurrence = highlightCursor.claim(ranges.length);
    final split = splitHighlightedTextSpans(
      text,
      style,
      theme,
      highlightCursor.spec,
      startOccurrence: startOccurrence,
      precomputedRanges: ranges,
    );
    spans.addAll(split.spans);
  } else {
    spans.add(TextSpan(text: text, style: style));
  }
}
