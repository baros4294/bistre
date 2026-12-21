import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_async_panel.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_message_cards.dart';

/// Scrollable list of FTS5 search hits rendered inside `FolioMessageFeed` while a search
/// query is active.
class FeedSearchResultsList extends StatelessWidget {
  const FeedSearchResultsList({
    super.key,
    required this.scrollController,
    required this.state,
    required this.onSelectHit,
    this.onRetry,
    this.reduceMotionOverride = false,
  });

  factory FeedSearchResultsList.forController({
    required FolioController controller,
    required ScrollController scrollController,
    required ValueChanged<EngineSearchHit> onSelectHit,
  }) => FeedSearchResultsList(
    scrollController: scrollController,
    state: stateFrom(
      hits: controller.searchHits,
      loading: controller.searchLoading,
      error: controller.searchError,
    ),
    onSelectHit: onSelectHit,
    onRetry: () => unawaited(controller.updateSearch(controller.searchQuery)),
    reduceMotionOverride: controller.reduceMotionOverride,
  );

  final ScrollController scrollController;
  final AsyncPanelState<List<EngineSearchHit>> state;
  final ValueChanged<EngineSearchHit> onSelectHit;
  final VoidCallback? onRetry;
  final bool reduceMotionOverride;

  static AsyncPanelState<List<EngineSearchHit>> stateFrom({
    required List<EngineSearchHit> hits,
    required bool loading,
    required Object? error,
  }) {
    if (loading) {
      return hits.isEmpty
          ? const AsyncPanelState<List<EngineSearchHit>>.loading()
          : AsyncPanelState<List<EngineSearchHit>>.refreshing(hits);
    }
    if (error != null)
      return AsyncPanelState<List<EngineSearchHit>>.error(error);
    if (hits.isEmpty)
      return const AsyncPanelState<List<EngineSearchHit>>.empty();
    return AsyncPanelState<List<EngineSearchHit>>.ready(hits);
  }

  Widget _buildHitCard(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineSearchHit hit,
  ) {
    final roleLabel = hit.role == 'assistant'
        ? l10n.t(L10nKey.shellRoleAssistant)
        : l10n.t(L10nKey.shellRoleUser);
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final noMatchesLabel = l10n.t(
      L10nKey.shellSearchResults,
      const <String, Object?>{'count': 0},
    );
    return CustomScrollView(
      controller: scrollController,
      scrollCacheExtent: const ScrollCacheExtent.pixels(640),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s12)),
        SliverToBoxAdapter(
          child: ReadingColumn(
            child: FolioAsyncPanel<List<EngineSearchHit>>(
              state: state,
              skeletonStyle: FolioSkeletonStyle.cards,
              reduceMotionOverride: reduceMotionOverride,
              wrapErrorInSurface: true,
              emptyAnnouncement: noMatchesLabel,
              onRetry: onRetry,
              emptyBuilder: (_) => FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.all(14),
                child: InkText(
                  noMatchesLabel,
                  role: InkTextRole.bodyCompact,
                  color: theme.inkSecondary,
                ),
              ),
              builder: (_, hits) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final hit in hits) _buildHitCard(theme, l10n, hit),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
