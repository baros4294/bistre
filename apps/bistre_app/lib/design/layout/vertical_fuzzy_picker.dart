import 'package:flutter/widgets.dart';

import '../primitives/ink_primitives.dart';
import '../primitives/ink_text_style.dart';
import '../theme/bistre_theme.dart';
import 'bistre_searchable_ledger.dart';
import 'fuzzy_search.dart';

export 'bistre_searchable_ledger.dart' show BistreSearchableLedger;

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

/// Reusable vertical fuzzy-searchable list picker delegating to [BistreSearchableLedger].
class VerticalFuzzyPicker<T> extends StatelessWidget {
  const VerticalFuzzyPicker({
    super.key,
    required this.items,
    required this.labelOf,
    required this.searchFieldsOf,
    required this.isSelected,
    required this.onSelected,
    this.searchPlaceholder = '',
    this.showSearch = true,
    this.subtitleOf,
    this.leadingOf,
    this.trailingOf,
    this.labelDirection,
    this.maxHeight = 220,
    this.frameless = false,
    this.fillHeight = false,
    this.fadeColor,
    this.searchFieldKey,
    this.listKey,
    this.autofocus = false,
  });

  final List<T> items;
  final String Function(T item) labelOf;
  final String Function(T item)? subtitleOf;
  final Widget Function(T item, bool selected)? leadingOf;
  final Widget? Function(T item, bool selected)? trailingOf;
  final Iterable<String> Function(T item) searchFieldsOf;
  final bool Function(T item) isSelected;
  final ValueChanged<T> onSelected;
  final String searchPlaceholder;
  final bool showSearch, autofocus, frameless, fillHeight;
  final double maxHeight;
  final TextDirection? labelDirection;
  final Color? fadeColor;
  final Key? searchFieldKey, listKey;

  @override
  Widget build(BuildContext context) => BistreSearchableLedger<T>(
    items: items,
    labelOf: labelOf,
    subtitleOf: subtitleOf,
    leadingOf: leadingOf,
    trailingOf: trailingOf,
    searchFieldsOf: searchFieldsOf,
    isSelected: isSelected,
    onSelected: onSelected,
    searchPlaceholder: searchPlaceholder,
    showSearch: showSearch,
    labelDirection: labelDirection,
    maxHeight: maxHeight,
    frameless: frameless,
    fillHeight: fillHeight,
    fadeColor: fadeColor,
    searchFieldKey: searchFieldKey,
    listKey: listKey,
    autofocus: autofocus,
  );
}
