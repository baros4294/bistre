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
    this.query = '',
    this.tileKey,
    this.externalSelectionHighlight = false,
    this.expandedSnippet = false,
  });

  final FolioController controller;
  final EngineSearchHit hit;
  final String query;
  final bool isSelected, use24Hour, externalSelectionHighlight, expandedSnippet;
  final VoidCallback onHoverEnter, onTap;
  final Key? tileKey;

  /// Filters raw FTS highlight ranges into monotonic, in-bounds snippet ranges.
  static List<SearchMatchRange> safeRanges(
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

  /// Resolves the display title for [hit] with fallback to the thread list.
  static String resolveHitTitle(
    FolioController controller,
    EngineSearchHit hit,
    BistreLocalizationController l10n,
  ) => hit.threadTitle.trim().isNotEmpty
      ? hit.threadTitle.trim()
      : controller.threads
                .where((t) => t.id == hit.threadId && t.title.trim().isNotEmpty)
                .firstOrNull
                ?.title ??
            l10n.t(L10nKey.shellThreadDefaultTitle);

  /// Resolves the WCAG AA (`>= 4.5:1`) / High Contrast AAA (`>= 7.0:1`) match
  /// highlight fill and ink color pair for [theme] against [surfaceBg].
  static ({Color ink, Color wash}) matchHighlightColors(
    BistreThemeData theme, {
    Color? surfaceBg,
  }) {
    final baseBg = surfaceBg ?? theme.bgElevated;
    final minRatio = theme.reducedEffects ? 7.0 : 4.5;
    final wash = theme.selectionFill;
    final effectiveBg = BistreHsv.blendOver(wash, baseBg);
    final brassContrast = BistreAccentOption.contrastRatio(
      theme.accentBrass,
      effectiveBg,
    );
    if (brassContrast >= minRatio) {
      return (ink: theme.accentBrass, wash: wash);
    }
    final primaryContrast = BistreAccentOption.contrastRatio(
      theme.inkPrimary,
      effectiveBg,
    );
    if (primaryContrast >= minRatio) {
      return (ink: theme.inkPrimary, wash: wash);
    }
    return (
      ink: theme.inkPrimary,
      wash: theme.bgSurface.withValues(alpha: 0.35),
    );
  }

  static String _pad2(int n) => n.toString().padLeft(2, '0');

  /// Formats [dt] as `HH:mm` (24-hour default) or `h:mm AM/PM` when 12-hour.
  static String formatClock(DateTime dt, {bool use24Hour = true}) {
    if (use24Hour) return '${_pad2(dt.hour)}:${_pad2(dt.minute)}';
    final h12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final period = dt.hour < 12 ? 'AM' : 'PM';
    return '$h12:${_pad2(dt.minute)} $period';
  }

  /// Formats [createdAtMs] using system-aware clock (`HH:mm` default) and ISO
  /// `YYYY-MM-DD` date colophon formatting.
  static String formatColophonTimestamp(
    int createdAtMs, {
    required DateTime now,
    bool use24Hour = true,
    bool includeDateAlways = false,
  }) {
    if (createdAtMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs);
    final iso = '${dt.year}-${_pad2(dt.month)}-${_pad2(dt.day)}';
    final clock = formatClock(dt, use24Hour: use24Hour);
    if (includeDateAlways) return '$iso \u00B7 $clock';
    final sameDay =
        dt.year == now.year && dt.month == now.month && dt.day == now.day;
    return sameDay ? clock : iso;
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
    return '${dt.year}-${_pad2(dt.month)}-${_pad2(dt.day)}';
  }

  Widget _buildSnippet(
    BuildContext context,
    BistreThemeData theme,
    String snippet,
  ) {
    final dir = contentDirection(snippet) ?? Directionality.of(context);
    final engineRanges = safeRanges(snippet, hit.highlightRanges);
    final ranges = engineRanges.isNotEmpty || query.isEmpty
        ? engineRanges
        : findSearchMatchRanges(snippet, query);
    final lines = expandedSnippet ? 4 : 2;
    if (ranges.isEmpty) {
      return InkText.compact(
        snippet,
        color: theme.inkSecondary,
        maxLines: lines,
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
      maxLines: lines,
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
        InkText.caption(
          timestamp,
          color: theme.inkMuted,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
        ),
      ],
    ];
    final rawScale = MediaQuery.textScalerOf(context).scale(1.0);
    final scale = rawScale > 0 ? rawScale : 1.0;
    return LayoutBuilder(
      builder: (_, constraints) {
        if (constraints.maxWidth >= 340 * scale) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            spacing: 6,
            children: [titleText, ...meta],
          );
        }
        if (constraints.maxWidth < 190 * scale) {
          return bistreColumn(
            [
              Row(children: [titleText]),
              InkText.caption(
                roleLabel,
                color: theme.accentBrass,
                fontWeight: FontWeight.w600,
                singleLine: true,
              ),
              if (timestamp.isNotEmpty)
                InkText.caption(
                  timestamp,
                  color: theme.inkMuted,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                  singleLine: true,
                ),
            ],
            spacing: 2,
            start: true,
          );
        }
        return bistreColumn(
          [
            Row(children: [titleText]),
            Row(
              spacing: 6,
              children: [
                Flexible(
                  child: InkText.caption(
                    roleLabel,
                    color: theme.accentBrass,
                    fontWeight: FontWeight.w600,
                    singleLine: true,
                  ),
                ),
                if (timestamp.isNotEmpty) ...[
                  InkText.caption('\u00B7', color: theme.inkMuted),
                  Flexible(
                    child: InkText.caption(
                      timestamp,
                      color: theme.inkMuted,
                      tabularFigures: true,
                      textDirection: TextDirection.ltr,
                      singleLine: true,
                    ),
                  ),
                ],
              ],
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
    final title = resolveHitTitle(controller, hit, l10n);
    final timestamp = formatColophonTimestamp(
      hit.createdAtMs,
      now: controller.clock(),
      use24Hour: use24Hour,
    );
    final snippet = hit.snippet;
    return buildPaletteTile(
      tileKey: tileKey,
      theme: theme,
      semanticsLabel: '$title, $roleLabel, $timestamp: $snippet',
      isSelected: isSelected,
      externalSelectionHighlight: externalSelectionHighlight,
      flush: true,
      railColor: theme.accentBrass,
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
