import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_streaming_body.dart' show MarkdownBlockBuilder;

/// Builds a Markdown blockquote or localized GFM callout block.
Widget buildMarkdownBlockQuote(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n, {
  required String? callout,
  required List<DisplayBlock> blocks,
  required TextStyle baseStyle,
  required double gap,
  required MarkdownBlockBuilder blockBuilder,
}) {
  final calloutKey = switch (callout) {
    'note' => L10nKey.chatCalloutNote,
    'tip' => L10nKey.chatCalloutTip,
    'important' => L10nKey.chatCalloutImportant,
    'warning' => L10nKey.chatCalloutWarning,
    'caution' => L10nKey.chatCalloutCaution,
    _ => null,
  };
  final quoteStyle = baseStyle.copyWith(color: theme.inkSecondary);
  final accent = switch (calloutKey) {
    L10nKey.chatCalloutWarning => theme.statusWarn,
    L10nKey.chatCalloutCaution => theme.statusErr,
    _ => theme.accentBrass,
  };
  final quoteFill = calloutKey != null
      ? accent.withValues(alpha: theme.isDark ? 0.11 : 0.065)
      : theme.bgSurface.withValues(alpha: theme.isDark ? 0.52 : 0.62);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: quoteFill,
      border: BorderDirectional(start: BorderSide(color: accent, width: 3)),
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          if (calloutKey != null)
            InkText.label(
              l10n?.t(calloutKey) ?? calloutKey.name,
              color: accent,
            ),
          for (final child in blocks)
            if (blockBuilder(context, theme, l10n, child, quoteStyle, gap: gap)
                case final w?)
              w,
        ],
      ),
    ),
  );
}

/// Builds an ordered, unordered, or GFM task list block.
Widget buildMarkdownList(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n, {
  required bool ordered,
  required int start,
  required List<DisplayListItem> items,
  required TextStyle baseStyle,
  required double gap,
  required MarkdownBlockBuilder blockBuilder,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  mainAxisSize: MainAxisSize.min,
  spacing: 5,
  children: [
    for (var i = 0; i < items.length; i++)
      _buildListItem(
        context,
        theme,
        l10n,
        items[i],
        baseStyle,
        marker: _listMarker(ordered, start + i, items[i].checked),
        gap: gap,
        blockBuilder: blockBuilder,
      ),
  ],
);

String _listMarker(bool ordered, int number, bool? checked) {
  if (checked != null) return checked ? '[x]' : '[ ]';
  return ordered ? '$number.' : '\u2022';
}

Widget _buildListItem(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n,
  DisplayListItem item,
  TextStyle baseStyle, {
  required String marker,
  required double gap,
  required MarkdownBlockBuilder blockBuilder,
}) {
  final markerWidget = Padding(
    padding: const EdgeInsetsDirectional.only(end: 8),
    child: Text(marker, style: baseStyle.copyWith(color: theme.inkMuted)),
  );
  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (item.checked case final checked?)
        Semantics(checked: checked, child: markerWidget)
      else
        markerWidget,
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 4,
          children: [
            for (final child in item.blocks)
              if (blockBuilder(context, theme, l10n, child, baseStyle, gap: gap)
                  case final w?)
                w,
          ],
        ),
      ),
    ],
  );
}

/// Collapsible `<details><summary>` disclosure block inside Markdown prose.
class MarkdownDetailsBlock extends StatefulWidget {
  const MarkdownDetailsBlock({
    super.key,
    required this.summary,
    required this.baseStyle,
    required this.bodyBuilder,
  });

  final String summary;
  final TextStyle baseStyle;
  final WidgetBuilder bodyBuilder;

  @override
  State<MarkdownDetailsBlock> createState() => _MarkdownDetailsBlockState();
}

class _MarkdownDetailsBlockState extends State<MarkdownDetailsBlock> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final summary = widget.summary.isEmpty
        ? (l10n?.t(L10nKey.chatDetailsDefaultSummary) ??
              L10nKey.chatDetailsDefaultSummary.name)
        : widget.summary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        PressableArea(
          label: summary,
          expanded: _open,
          onPressed: () => setState(() => _open = !_open),
          child: bistreRow(
            [
              (_open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd)
                  .glyph(12, theme.inkMuted),
              Text(
                summary,
                style: widget.baseStyle.copyWith(fontWeight: FontWeight.w600),
              ).exp,
            ],
            spacing: 6,
            max: true,
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 18),
            child: widget.bodyBuilder(context),
          ),
      ],
    );
  }
}
