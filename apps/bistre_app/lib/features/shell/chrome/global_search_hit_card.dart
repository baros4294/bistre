import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../chat/feed/search_highlight_spans.dart';
import '../controller/folio_controller.dart';
import 'palette_modal_frame.dart';

export 'palette_modal_frame.dart';

/// Editorial hairline-separated result row rendered inside `GlobalSearchModal`
/// displaying the chat title, quiet speaker role, relative timestamp, and
/// typographically highlighted snippet.
class GlobalSearchHitCard extends StatelessWidget {
  const GlobalSearchHitCard({
    super.key,
    required this.controller,
    required this.hit,
    required this.isSelected,
    required this.use24Hour,
    required this.onHoverEnter,
    required this.onTap,
    this.tileKey,
    this.externalSelectionHighlight = false,
  });

  final FolioController controller;
  final EngineSearchHit hit;
  final bool isSelected, use24Hour, externalSelectionHighlight;
  final VoidCallback onHoverEnter, onTap;
  final Key? tileKey;

  static List<SearchMatchRange> _safeRanges(
    String snippet,
    List<EngineSearchHighlightRange> raw,
  ) {
    if (raw.isEmpty || snippet.isEmpty) return const <SearchMatchRange>[];
    final len = snippet.length;
    final out = <SearchMatchRange>[];
    var pos = 0;
    for (final r in raw) {
      if (r.start >= pos && r.start < r.end && r.end <= len) {
        out.add((start: r.start, end: r.end));
        pos = r.end;
      }
    }
    return out;
  }

  /// Resolves the WCAG AA match highlight fill and ink color pair for [theme].
  static ({Color ink, Color wash}) matchHighlightColors(BistreThemeData theme) {
    final wash = theme.selectionFill;
    final effectiveBg = BistreHsv.blendOver(wash, theme.bgElevated);
    final brassContrast = BistreAccentOption.contrastRatio(
      theme.accentBrass,
      effectiveBg,
    );
    return (
      ink: brassContrast >= 4.5 ? theme.accentBrass : theme.inkPrimary,
      wash: wash,
    );
  }

  /// Formats [createdAtMs] relative to [now] for recent hits (`< 7d`),
  /// falling back to ISO date (`YYYY-MM-DD`) for archived hits.
  static String formatHitTimestamp(int createdAtMs, DateTime now) {
    if (createdAtMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs);
    final diff = now.difference(dt);
    if (!diff.isNegative && diff.inDays < 7) {
      if (diff.inMinutes < 1) return '<1m';
      if (diff.inHours < 1) return '${diff.inMinutes}m';
      if (diff.inDays < 1) return '${diff.inHours}h';
      return '${diff.inDays}d';
    }
    String pad2(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${pad2(dt.month)}-${pad2(dt.day)}';
  }

  Widget _buildSnippet(
    BuildContext context,
    BistreThemeData theme,
    String snippet,
  ) {
    final dir = contentDirection(snippet) ?? Directionality.of(context);
    final ranges = _safeRanges(snippet, hit.highlightRanges);
    if (ranges.isEmpty) {
      return InkText.compact(
        snippet,
        color: theme.inkSecondary,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        textDirection: dir,
      );
    }
    final base = BistreTypography.bodyCompact(
      theme.inkSecondary,
      config: theme.typography,
    );
    final hl = matchHighlightColors(theme);
    final matchStyle = base.copyWith(
      color: hl.ink,
      fontWeight: FontWeight.w600,
      backgroundColor: hl.wash,
      decoration: theme.reducedEffects ? TextDecoration.underline : null,
      decorationColor: theme.reducedEffects ? hl.ink : null,
      decorationThickness: theme.reducedEffects ? 1.75 : null,
    );
    return Text.rich(
      TextSpan(
        style: base,
        children: buildSearchMatchSpans(
          snippet,
          ranges: ranges,
          baseStyle: base,
          matchStyleFor: (_) => matchStyle,
        ),
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      textDirection: dir,
    );
  }

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    String title,
    String roleLabel,
    String timestamp,
  ) {
    final titleText = InkText(
      title,
      role: isSelected ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
      color: theme.inkPrimary,
      fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
      singleLine: true,
    ).exp;
    final meta = <Widget>[
      InkText.caption(
        roleLabel,
        color: theme.accentBrass,
        fontWeight: FontWeight.w600,
      ),
      if (timestamp.isNotEmpty) ...[
        InkText.caption('\u00B7', color: theme.inkMuted),
        InkText.caption(timestamp, color: theme.inkMuted, tabularFigures: true),
      ],
    ];
    final rawScale = MediaQuery.textScalerOf(context).scale(1.0);
    final scale = rawScale > 0 ? rawScale : 1.0;
    return LayoutBuilder(
      builder: (_, constraints) {
        if (constraints.maxWidth >= 380 * scale) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            spacing: 6,
            children: [titleText, ...meta],
          );
        }
        return bistreColumn(
          [
            Row(children: [titleText]),
            Wrap(
              spacing: 6,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: meta,
            ),
          ],
          spacing: 3,
          start: true,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    final title = hit.threadTitle.trim().isNotEmpty
        ? hit.threadTitle.trim()
        : controller.threads
                  .where(
                    (t) => t.id == hit.threadId && t.title.trim().isNotEmpty,
                  )
                  .firstOrNull
                  ?.title ??
              l10n.t(L10nKey.shellThreadDefaultTitle);
    final timestamp = formatHitTimestamp(hit.createdAtMs, controller.clock());
    final snippet = hit.snippet;
    return buildPaletteTile(
      tileKey: tileKey,
      theme: theme,
      semanticsLabel: '$title, $roleLabel, $timestamp: $snippet',
      isSelected: isSelected,
      externalSelectionHighlight: externalSelectionHighlight,
      flush: true,
      onHoverEnter: onHoverEnter,
      onTap: onTap,
      padding: BistreSpacing.xy(16, 12),
      child: bistreColumn(
        [
          _buildHeader(context, theme, title, roleLabel, timestamp),
          _buildSnippet(context, theme, snippet),
        ],
        spacing: 5,
        start: true,
      ),
    );
  }
}
