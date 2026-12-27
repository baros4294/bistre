import 'dart:async' show unawaited;

import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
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
      LazyFontGate.ensureArabicForText(run.text);
      _appendTextOrHighlight(spans, run.text, style, theme, highlightCursor);
    case 'code':
      unawaited(LazyFontGate.mono.ensureLoaded());
      LazyFontGate.ensureArabicForText(run.text);
      final baseSize = baseStyle.fontSize ?? theme.typography.baseFontSizePx;
      final codeStyle =
          BistreTypography.codeBlock(
            theme.inkPrimary,
            config: theme.typography,
          ).copyWith(
            fontSize: (baseSize * 0.88).clamp(10.0, 26.0),
            letterSpacing: -0.15,
            backgroundColor: theme.reducedEffects
                ? theme.bgSurface
                : BistreHsv.blendOver(
                    theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.56 : 0.64,
                    ),
                    theme.bgCanvas,
                  ),
          );
      spans.add(
        TextSpan(
          text: '\u2009${_isolateLtr(l10n, run.text)}\u2009',
          style: codeStyle,
        ),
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
  unawaited(LazyFontGate.math.ensureLoaded());
  return TextSpan(
    text: MathFolioView.renderInlineUnicode(run.text),
    semanticsLabel: l10n == null
        ? null
        : MathFolioView.renderInlineSpoken(run.text, l10n),
    style: LazyFontGate.math.isLoaded
        ? style.copyWith(fontFamily: LazyFontGate.math.family)
        : style,
  );
}

final RegExp _kCitationLabelPattern = RegExp(r'^\[?\^?(\d{1,3})\]?$');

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
  final trimmed = run.text.trim();
  final citationMatch = _kCitationLabelPattern.firstMatch(trimmed);
  if (citationMatch != null && highlightCursor == null) {
    final badgeNumber = citationMatch.group(1)!;
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: _EditorialCitationChip(
        numberLabel: badgeNumber,
        url: url,
        semanticsLabel: trimmed,
        baseFontSize: style.fontSize ?? theme.typography.baseFontSizePx,
        onOpenLink: onOpenLink,
      ),
    );
  }
  final linkStyle = style.copyWith(color: theme.accentBrass);
  final isUrlLabel =
      run.text.startsWith('http://') || run.text.startsWith('https://');
  final label = isUrlLabel
      ? _isolateLtr(l10n, run.text)
      : (isRtl ? _isolate(l10n, run.text) : run.text);
  final childSpans = <InlineSpan>[];
  _appendTextOrHighlight(childSpans, label, linkStyle, theme, highlightCursor);
  return WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: _EditorialInlineLink(
      url: url,
      semanticsLabel: trimmed.isNotEmpty ? run.text : url,
      linkStyle: linkStyle,
      childSpans: childSpans,
      onOpenLink: onOpenLink,
    ),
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
  return WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: PressableArea(
      link: true,
      label: alt.isNotEmpty ? alt : url,
      excludeSemantics: true,
      borderRadius: BistreRadius.tiny,
      onPressed: () => onOpenLink(url),
      child: Text.rich(
        TextSpan(
          style: imgStyle,
          children: [TextSpan(text: '[$label]', style: imgStyle)],
        ),
      ),
    ),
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

class _EditorialInlineLink extends StatefulWidget {
  const _EditorialInlineLink({
    required this.url,
    required this.semanticsLabel,
    required this.linkStyle,
    required this.childSpans,
    required this.onOpenLink,
  });

  final String url, semanticsLabel;
  final TextStyle linkStyle;
  final List<InlineSpan> childSpans;
  final ValueChanged<String> onOpenLink;

  @override
  State<_EditorialInlineLink> createState() => _EditorialInlineLinkState();
}

class _EditorialInlineLinkState extends State<_EditorialInlineLink> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final active = _hovered || _focused;
    final underlineColor = active
        ? theme.accentWax
        : (theme.reducedEffects
              ? theme.accentBrass
              : theme.accentBrass.withValues(
                  alpha: theme.isDark ? 0.48 : 0.40,
                ));
    final textStyle = active
        ? widget.linkStyle.copyWith(color: theme.accentWax)
        : widget.linkStyle;
    final spans = active
        ? [
            for (final span in widget.childSpans)
              if (span is TextSpan)
                TextSpan(
                  text: span.text,
                  style: span.style?.copyWith(color: theme.accentWax),
                  children: span.children,
                )
              else
                span,
          ]
        : widget.childSpans;

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (value) {
          if (_focused != value) setState(() => _focused = value);
        },
        child: PressableArea(
          link: true,
          label: widget.semanticsLabel,
          excludeSemantics: true,
          borderRadius: BistreRadius.tiny,
          onPressed: () => widget.onOpenLink(widget.url),
          child: EaseDecoration(
            decoration: BoxDecoration(
              color: active ? theme.hoverTint : null,
              border: Border(
                bottom: BorderSide(
                  color: underlineColor,
                  width: active ? 1.4 : 1.0,
                ),
              ),
            ),
            child: Text.rich(TextSpan(style: textStyle, children: spans)),
          ),
        ),
      ),
    );
  }
}

class _EditorialCitationChip extends StatefulWidget {
  const _EditorialCitationChip({
    required this.numberLabel,
    required this.url,
    required this.semanticsLabel,
    required this.baseFontSize,
    required this.onOpenLink,
  });

  final String numberLabel, url, semanticsLabel;
  final double baseFontSize;
  final ValueChanged<String> onOpenLink;

  @override
  State<_EditorialCitationChip> createState() => _EditorialCitationChipState();
}

class _EditorialCitationChipState extends State<_EditorialCitationChip> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final active = _hovered || _focused;
    final chipFontSize = (widget.baseFontSize * 0.72).clamp(10.0, 17.0);
    final fill = theme.reducedEffects
        ? (active ? theme.bgElevated : theme.bgSurface)
        : theme.accentBrass.withValues(
            alpha: active
                ? (theme.isDark ? 0.24 : 0.16)
                : (theme.isDark ? 0.12 : 0.08),
          );
    return Transform.translate(
      offset: Offset(0, -widget.baseFontSize * 0.24),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 1.5),
        child: MouseRegion(
          onEnter: (_) {
            if (!_hovered) setState(() => _hovered = true);
          },
          onExit: (_) {
            if (_hovered) setState(() => _hovered = false);
          },
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onFocusChange: (value) {
              if (_focused != value) setState(() => _focused = value);
            },
            child: PressableArea(
              link: true,
              label: widget.semanticsLabel,
              excludeSemantics: true,
              borderRadius: BistreRadius.tiny,
              onPressed: () => widget.onOpenLink(widget.url),
              child: EaseDecoration(
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BistreRadius.tiny,
                  border: theme.reducedEffects
                      ? Border(bottom: BorderSide(color: theme.borderControl))
                      : null,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 4.0,
                    vertical: 0.5,
                  ),
                  child: Text(
                    widget.numberLabel,
                    textDirection: TextDirection.ltr,
                    style:
                        BistreTypography.bodyCompact(
                          active ? theme.accentWax : theme.accentBrass,
                          config: theme.typography,
                        ).copyWith(
                          fontSize: chipFontSize,
                          fontWeight: FontWeight.w600,
                          height: 1.15,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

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
