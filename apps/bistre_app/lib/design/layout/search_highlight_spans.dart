import 'package:flutter/widgets.dart';

import '../primitives/ink_primitives.dart';
import '../primitives/ink_text_style.dart';
import '../theme/bistre_theme.dart';
import 'content_direction.dart';
import 'fuzzy_search.dart';
import 'search_match_engine.dart';

export 'search_match_engine.dart';

/// Per-message inline find highlight state passed into `MarkdownFolioView`.
@immutable
class SearchHighlightSpec {
  const SearchHighlightSpec({required this.query, this.focusedOccurrenceIndex});

  final String query;
  final int? focusedOccurrenceIndex;

  @override
  bool operator ==(Object other) =>
      other is SearchHighlightSpec &&
      other.query == query &&
      other.focusedOccurrenceIndex == focusedOccurrenceIndex;

  @override
  int get hashCode => Object.hash(query, focusedOccurrenceIndex);
}

/// Mutable document-order occurrence counter created once per `MarkdownFolioView` build
/// when a message has an active [SearchHighlightSpec].
final class SearchHighlightCursor {
  SearchHighlightCursor(this.spec);

  final SearchHighlightSpec spec;
  int _offset = 0;

  int claim(int matchCount) {
    final start = _offset;
    _offset += matchCount;
    return start;
  }
}

/// Splits [text] into plain and highlighted [TextSpan]s for precomputed [ranges].
List<InlineSpan> buildSearchMatchSpans(
  String text, {
  required List<SearchMatchRange> ranges,
  required TextStyle baseStyle,
  required TextStyle Function(int matchIndex) matchStyleFor,
}) {
  if (ranges.isEmpty) return [TextSpan(text: text, style: baseStyle)];
  final spans = <InlineSpan>[];
  void addSpan(int start, int end, TextStyle style) =>
      spans.add(TextSpan(text: text.substring(start, end), style: style));
  var pos = 0;
  for (var i = 0; i < ranges.length; i++) {
    final r = ranges[i];
    if (r.start > pos) addSpan(pos, r.start, baseStyle);
    addSpan(r.start, r.end, matchStyleFor(i));
    pos = r.end;
  }
  if (pos < text.length) addSpan(pos, text.length, baseStyle);
  return spans;
}

/// Splits [text] into plain and highlighted [InlineSpan]s using theme accent tokens.
({List<InlineSpan> spans, int matchCount}) splitHighlightedTextSpans(
  String text,
  TextStyle baseStyle,
  BistreThemeData theme,
  SearchHighlightSpec highlight, {
  int startOccurrence = 0,
  List<SearchMatchRange>? precomputedRanges,
}) {
  final ranges =
      precomputedRanges ?? findSearchMatchRanges(text, highlight.query);
  if (ranges.isEmpty) {
    return (spans: [TextSpan(text: text, style: baseStyle)], matchCount: 0);
  }
  final hc = theme.reducedEffects;
  final regular = baseStyle.copyWith(
    backgroundColor: theme.accentBrass.withValues(
      alpha: theme.isDark ? 0.30 : 0.24,
    ),
    color: theme.inkPrimary,
    decoration: hc ? TextDecoration.underline : null,
    decorationColor: hc ? theme.inkPrimary : null,
    decorationThickness: hc ? 1.75 : null,
  );
  final focused = baseStyle.copyWith(
    backgroundColor: theme.accentWax,
    color: theme.onAccentWax,
    fontWeight: FontWeight.w600,
    decoration: hc ? TextDecoration.underline : null,
    decorationColor: hc ? theme.onAccentWax : null,
    decorationThickness: hc ? 1.75 : null,
  );
  return (
    spans: buildSearchMatchSpans(
      text,
      ranges: ranges,
      baseStyle: baseStyle,
      matchStyleFor: (i) =>
          highlight.focusedOccurrenceIndex == startOccurrence + i
          ? focused
          : regular,
    ),
    matchCount: ranges.length,
  );
}

/// Inherited scope carrying the active [SearchHighlightCursor] for a single message.
class SearchHighlightScope extends InheritedWidget {
  const SearchHighlightScope({
    super.key,
    required this.cursor,
    required super.child,
  });

  final SearchHighlightCursor? cursor;

  static SearchHighlightCursor? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SearchHighlightScope>()
      ?.cursor;

  static Widget maybeWrap({
    required SearchHighlightSpec? spec,
    required Widget child,
  }) => SearchHighlightScope(
    cursor: spec == null ? null : SearchHighlightCursor(spec),
    child: child,
  );

  @override
  bool updateShouldNotify(SearchHighlightScope oldWidget) =>
      cursor?.spec != oldWidget.cursor?.spec;
}

/// Computes WCAG AA (`>= 4.5:1`) / High Contrast AAA (`>= 7.0:1`) highlight
/// foreground and background wash colors for fuzzy and search match spans.
({Color ink, Color wash}) fuzzyMatchHighlightColors(
  BistreThemeData theme, {
  Color? surfaceBg,
}) {
  final minRatio = theme.reducedEffects ? 7.0 : 4.5;
  final wash = theme.selectionFill;
  final effectiveBg = BistreHsv.blendOver(wash, surfaceBg ?? theme.bgElevated);
  if (BistreAccentOption.contrastRatio(theme.accentBrass, effectiveBg) >=
      minRatio) {
    return (ink: theme.accentBrass, wash: wash);
  }
  final okPrimary =
      BistreAccentOption.contrastRatio(theme.inkPrimary, effectiveBg) >=
      minRatio;
  return (
    ink: theme.inkPrimary,
    wash: okPrimary ? wash : theme.bgSurface.withValues(alpha: 0.35),
  );
}

/// Renders a row label with diacritic-tolerant fuzzy match highlight spans
/// (and underline emphasis under High Contrast).
Widget buildFuzzyHighlightedLabel({
  required BuildContext context,
  required BistreThemeData theme,
  required String text,
  required String query,
  required bool isSelected,
  bool singleLine = true,
  TextDirection? textDirection,
  Color? color,
  Color? surfaceBg,
}) {
  final ranges = query.trim().isEmpty
      ? const <({int start, int end})>[]
      : findFuzzyHighlightRanges(text, query);
  final weight = isSelected ? FontWeight.w600 : FontWeight.w400;
  final textColor = color ?? theme.inkPrimary;
  if (ranges.isEmpty) {
    return InkText.compact(
      text,
      color: textColor,
      fontWeight: weight,
      singleLine: singleLine,
      textDirection: textDirection,
    );
  }
  final base = resolveInkTextStyle(
    InkTextRole.bodyCompact,
    theme,
    color: textColor,
    boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
    fontWeight: weight,
    isRtl:
        (textDirection ?? Directionality.maybeOf(context)) == TextDirection.rtl,
  );
  final hl = fuzzyMatchHighlightColors(theme, surfaceBg: surfaceBg);
  final matchStyle = base.copyWith(
    color: hl.ink,
    fontWeight: FontWeight.w600,
    backgroundColor: hl.wash,
    decoration: theme.reducedEffects ? TextDecoration.underline : null,
    decorationColor: theme.reducedEffects ? hl.ink : null,
    decorationThickness: theme.reducedEffects ? 1.75 : null,
  );
  final spans = <InlineSpan>[];
  var pos = 0;
  for (final r in ranges) {
    if (r.start > pos) {
      spans.add(TextSpan(text: text.substring(pos, r.start), style: base));
    }
    spans.add(
      TextSpan(text: text.substring(r.start, r.end), style: matchStyle),
    );
    pos = r.end;
  }
  if (pos < text.length) {
    spans.add(TextSpan(text: text.substring(pos), style: base));
  }
  return Text.rich(
    TextSpan(style: base, children: spans),
    maxLines: singleLine ? 1 : null,
    overflow: singleLine ? TextOverflow.ellipsis : null,
    textDirection: textDirection,
  );
}

Widget buildHighlightedPlainText(BuildContext context, String text) {
  final theme = BistreTheme.of(context);
  final dir = contentDirection(text) ?? Directionality.of(context);
  final style = BistreTypography.bodyProse(
    theme.inkPrimary,
    config: theme.typography,
    isRtl: dir == TextDirection.rtl,
  );
  final spec = SearchHighlightScope.maybeOf(context)?.spec;
  return spec == null
      ? InkText(text, textDirection: dir)
      : Text.rich(
          TextSpan(
            children: splitHighlightedTextSpans(text, style, theme, spec).spans,
          ),
          textDirection: dir,
        );
}
