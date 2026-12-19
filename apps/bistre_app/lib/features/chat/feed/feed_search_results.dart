import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_message_cards.dart';

/// Scrollable list of FTS5 search hits rendered inside `FolioMessageFeed` while a search
/// query is active.
class FeedSearchResultsList extends StatelessWidget {
  const FeedSearchResultsList({
    super.key,
    required this.scrollController,
    required this.hits,
    required this.onSelectHit,
  });

  final ScrollController scrollController;
  final List<EngineSearchHit> hits;
  final ValueChanged<EngineSearchHit> onSelectHit;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return CustomScrollView(
      controller: scrollController,
      scrollCacheExtent: const ScrollCacheExtent.pixels(640),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s12)),
        SliverList.builder(
          itemCount: hits.length,
          itemBuilder: (context, index) {
            final hit = hits[index];
            final roleLabel = hit.role == 'assistant'
                ? l10n.t(L10nKey.shellRoleAssistant)
                : l10n.t(L10nKey.shellRoleUser);
            return ReadingColumn(
              child: Padding(
                padding: const EdgeInsetsDirectional.only(
                  bottom: BistreSpacing.s8,
                ),
                child: PressFeedback(
                  pressScale: kRowPressScale,
                  hoverScale: 1,
                  child: PressableArea(
                    label: '$roleLabel: ${hit.snippet}',
                    onPressed: () => onSelectHit(hit),
                    child: FolioSurface(
                      tone: FolioTone.elevated,
                      boxShadow: theme.cardShadow,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              BistreIcon(
                                BistreUiIcon.search,
                                size: 13,
                                color: theme.accentBrass,
                              ),
                              const SizedBox(width: 6),
                              InkText(
                                roleLabel,
                                role: InkTextRole.captionMeta,
                                color: theme.accentBrass,
                              ),
                            ],
                          ),
                          const SizedBox(height: BistreSpacing.s4),
                          InkText(hit.snippet, role: InkTextRole.bodyCompact),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}
