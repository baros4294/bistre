import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../chat/feed/search_highlight_spans.dart';
import '../controller/folio_controller.dart';
import 'global_search_hit_card.dart';

/// Live match preview pane rendered alongside the results list in
/// `GlobalSearchModal` on desktop viewports.
class GlobalSearchPreviewPane extends StatelessWidget {
  const GlobalSearchPreviewPane({
    super.key,
    required this.controller,
    required this.hit,
    required this.use24Hour,
    required this.reduceMotionOverride,
    required this.onActivate,
    this.query = '',
  });

  final FolioController controller;
  final EngineSearchHit hit;
  final String query;
  final bool use24Hour;
  final bool reduceMotionOverride;
  final VoidCallback onActivate;

  Widget _buildFullSnippet(
    BuildContext context,
    BistreThemeData theme,
    String snippet, {
    required Color surfaceBg,
  }) {
    final dir = contentDirection(snippet) ?? Directionality.of(context);
    final engineRanges = GlobalSearchHitCard.safeRanges(
      snippet,
      hit.highlightRanges,
    );
    final ranges = engineRanges.isNotEmpty || query.isEmpty
        ? engineRanges
        : findSearchMatchRanges(snippet, query);
    final base = BistreTypography.bodyProse(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: dir == TextDirection.rtl,
    ).copyWith(height: 1.62);
    final Widget body;
    if (ranges.isEmpty) {
      body = RichText(
        text: TextSpan(text: snippet, style: base),
        textDirection: dir,
        textScaler: MediaQuery.textScalerOf(context),
      );
    } else {
      final hl = GlobalSearchHitCard.matchHighlightColors(
        theme,
        surfaceBg: surfaceBg,
      );
      final matchStyle = base.copyWith(
        color: hl.ink,
        fontWeight: FontWeight.w600,
        backgroundColor: hl.wash,
        decoration: theme.reducedEffects ? TextDecoration.underline : null,
        decorationColor: theme.reducedEffects ? hl.ink : null,
        decorationThickness: theme.reducedEffects ? 1.75 : null,
      );
      body = Text.rich(
        TextSpan(
          style: base,
          children: buildSearchMatchSpans(
            snippet,
            ranges: ranges,
            baseStyle: base,
            matchStyleFor: (_) => matchStyle,
          ),
        ),
        textDirection: dir,
      );
    }
    return DirectionalBlock(
      text: snippet,
      child: Padding(
        key: const ValueKey<String>('global_search_preview_rail'),
        padding: const EdgeInsetsDirectional.fromSTEB(15, 2, 15, 2),
        child: body,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = GlobalSearchHitCard.resolveHitTitle(controller, hit, l10n);
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    final colophonTime = GlobalSearchHitCard.formatColophonTimestamp(
      hit.createdAtMs,
      now: controller.clock(),
      use24Hour: use24Hour,
      includeDateAlways: true,
      l10n: l10n,
    );
    final paneBg = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.44 : 0.56),
            theme.bgElevated,
          );
    final roleTone = BistreAccentOption.readableInk(
      theme.accentBrass,
      <Color>[paneBg],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return ColoredBox(
      key: const ValueKey<String>('global_search_preview_pane'),
      color: paneBg,
      child: RepaintBoundary(
        child: FolioSwitchTransition(
          transitionKey: hit.nodeId,
          beginOffset: const Offset(0, 0.015),
          reduceMotionOverride: reduceMotionOverride,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(18, 14, 18, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    InkText(
                      title,
                      role: InkTextRole.labelStrong,
                      color: theme.inkPrimary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Row(
                      spacing: 6,
                      children: [
                        Flexible(
                          child: InkText.caption(
                            roleLabel,
                            color: roleTone,
                            fontWeight: FontWeight.w600,
                            singleLine: true,
                          ),
                        ),
                        if (colophonTime.isNotEmpty) ...[
                          InkText.caption('\u00B7', color: theme.inkMuted),
                          Flexible(
                            child: InkText.caption(
                              colophonTime,
                              key: const ValueKey<String>(
                                'global_search_preview_colophon',
                              ),
                              color: theme.inkSecondary,
                              tabularFigures: true,
                              textDirection: TextDirection.ltr,
                              singleLine: true,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              const FolioDivider(),
              Expanded(
                child: ScrollEdgeFade.singleChild(
                  fadeColor: paneBg,
                  padding: const EdgeInsetsDirectional.fromSTEB(3, 14, 3, 14),
                  child: _buildFullSnippet(
                    context,
                    theme,
                    hit.snippet,
                    surfaceBg: paneBg,
                  ),
                ),
              ),
              const FolioDivider(),
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 14, 8),
                child: Row(
                  children: [
                    const Spacer(),
                    AdaptiveTapTarget(
                      compact: true,
                      child: BistreInteractive(
                        key: const ValueKey<String>(
                          'global_search_preview_open',
                        ),
                        semanticsLabel: '$title, $roleLabel',
                        focusBorderRadius: BistreRadius.r6,
                        onTap: onActivate,
                        builder: (_, hovered, _) => DecoratedBox(
                          decoration: BoxDecoration(
                            color: hovered ? theme.hoverTint : null,
                            borderRadius: BorderRadius.circular(
                              BistreRadius.r6,
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsetsDirectional.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 6,
                              children: [
                                BistreKeycapGroup(
                                  combo: 'Enter',
                                  reduceMotionOverride:
                                      reduceMotionOverride ||
                                      theme.reducedEffects,
                                ),
                                BistreUiIcon.chevronEnd.glyph(
                                  12,
                                  hovered ? roleTone : theme.inkSecondary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
