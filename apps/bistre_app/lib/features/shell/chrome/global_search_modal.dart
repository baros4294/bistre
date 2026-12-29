import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/folio_loading_shimmer.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_async_panel.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'global_search_filter_bar.dart';
import 'global_search_hit_card.dart';
import 'global_search_preview_pane.dart';
import 'search_vector_glyphs.dart';

/// Keyboard-navigable cross-chat search modal (`Ctrl+Shift+F`) with speaker
/// role, date-range, and thread filters backed by SQLite FTS5 queries.
class GlobalSearchModal extends StatefulWidget {
  const GlobalSearchModal({
    super.key,
    required this.controller,
    required this.onClose,
    required this.onSelectHit,
    this.initialQuery = '',
  });

  final FolioController controller;
  final VoidCallback onClose;
  final void Function(EngineSearchHit hit, String query) onSelectHit;
  final String initialQuery;

  @override
  State<GlobalSearchModal> createState() => _GlobalSearchModalState();
}

typedef _SearchState = AsyncPanelState<List<EngineSearchHit>>;

class _GlobalSearchModalState extends State<GlobalSearchModal>
    with PaletteModalStateMixin<GlobalSearchModal> {
  static const Duration _kDebounce = Duration(milliseconds: 120);

  @override
  String get initialPaletteQuery => widget.initialQuery;
  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  String? _selectedRole, _selectedThreadId;
  int? _selectedDays;
  _SearchState _panelState = const _SearchState.empty();
  int _searchSeq = 0;
  Timer? _debounce;

  List<EngineSearchHit> get _rawHits => _panelState.dataOrNull ?? const [];

  List<EngineSearchHit> get _hits {
    final raw = _rawHits;
    final tid = _selectedThreadId;
    if (raw.isEmpty || tid == null) return raw;
    return raw.where((h) => h.threadId == tid).toList(growable: false);
  }

  bool get _hasActiveFilters =>
      (_selectedRole ?? _selectedDays ?? _selectedThreadId) != null;

  @override
  void initState() {
    super.initState();
    if (canDispatchGlobalSearch(widget.initialQuery.trim())) {
      _panelState = const _SearchState.loading();
      unawaited(_runSearch());
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _setPanel(_SearchState next, {bool reset = true}) {
    if (!mounted || (_panelState == next && !reset)) return;
    setState(() {
      _panelState = next;
      if (reset) selectedIndex = 0;
    });
  }

  void _scheduleSearch() {
    _debounce?.cancel();
    if (!canDispatchGlobalSearch(queryController.text.trim())) {
      _searchSeq++;
      return _setPanel(const _SearchState.empty());
    }
    _setPanel(_panelState.busy, reset: false);
    _debounce = Timer(_kDebounce, () => unawaited(_runSearch()));
  }

  Future<void> _runSearch() async {
    _debounce?.cancel();
    final q = queryController.text.trim();
    final seq = ++_searchSeq;
    if (!canDispatchGlobalSearch(q))
      return _setPanel(const _SearchState.empty());
    _setPanel(_panelState.busy, reset: false);
    try {
      final hits = await widget.controller.threadSearchController
          .searchGlobalMessages(
            q,
            role: _selectedRole,
            createdAfterMs: _selectedDays == null
                ? null
                : DateTime.now().millisecondsSinceEpoch -
                      Duration(days: _selectedDays!).inMilliseconds,
          );
      if (seq != _searchSeq) return;
      _setPanel(
        hits.isEmpty ? const _SearchState.empty() : _SearchState.ready(hits),
      );
    } catch (e) {
      if (seq != _searchSeq) return;
      _setPanel(_SearchState.error(e));
    }
  }

  void _applyFilter(VoidCallback update) {
    setState(update);
    if (canDispatchGlobalSearch(queryController.text.trim())) {
      unawaited(_runSearch());
    }
  }

  void _activateHit(EngineSearchHit hit) {
    widget.onClose();
    widget.onSelectHit(hit, queryController.text.trim());
  }

  void _clearFilters() => _applyFilter(() {
    _selectedRole = null;
    _selectedDays = null;
    _selectedThreadId = null;
  });

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final media = MediaQuery.sizeOf(context);
    final hits = _hits;
    final clampedIndex = hits.isEmpty
        ? 0
        : selectedIndex.clamp(0, hits.length - 1);
    final canActivate = _panelState is AsyncPanelReady && hits.isNotEmpty;
    final use24Hour = l10n.use24HourClock;
    final highScale = MediaQuery.textScalerOf(context).scale(1.0) >= 1.5;
    final twoPane = canActivate && media.width >= 740 && !highScale;
    final topPad = media.height < 520 || highScale ? 16.0 : 56.0;
    final availH = math.max(240.0, media.height - topPad - 16.0);
    final targetH = twoPane
        ? (media.height * 0.82).clamp(500.0, 640.0)
        : (media.height * 0.80).clamp(440.0, 560.0);
    final showCount =
        canDispatchGlobalSearch(queryController.text.trim()) &&
        (_panelState is AsyncPanelReady || _panelState.isRefreshing);
    final filterBar = GlobalSearchFilterBar(
      controller: ctrl,
      rawHits: _rawHits,
      visibleHitCount: hits.length,
      clampedIndex: clampedIndex,
      showCount: showCount,
      isRefreshing: _panelState.isRefreshing,
      selectedRole: _selectedRole,
      selectedDays: _selectedDays,
      selectedThreadId: _selectedThreadId,
      hasActiveFilters: _hasActiveFilters,
      onRoleChanged: (v) => _applyFilter(() => _selectedRole = v),
      onDaysChanged: (v) => _applyFilter(() => _selectedDays = v),
      onThreadChanged: (v) => _applyFilter(() => _selectedThreadId = v),
      onClearFilters: _clearFilters,
    );
    final resultsBody = _buildResultsBody(
      theme,
      l10n,
      hits,
      clampedIndex,
      use24Hour: use24Hour,
      compactPreview: !twoPane,
    );
    return PaletteModalFrame(
      onDismiss: widget.onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      flushHeader: true,
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: queryController.value,
        itemCount: canActivate ? hits.length : 0,
        selectedIndex: clampedIndex,
        onSelect: selectAndReveal,
        onActivate: () => _activateHit(hits[clampedIndex]),
      ),
      topPadding: topPad,
      maxWidth: twoPane
          ? (media.width * 0.88).clamp(740.0, 1060.0)
          : (media.width * 0.92)
                .clamp(math.min(300.0, media.width), 640.0)
                .toDouble(),
      maxHeight: math.min(availH, targetH),
      queryController: queryController,
      queryFocus: queryFocus,
      placeholder: l10n.t(L10nKey.searchGlobalPlaceholder),
      semanticsLabel: l10n.t(L10nKey.searchGlobalTitle),
      onSubmitted: () {
        if (canActivate) _activateHit(hits[clampedIndex]);
      },
      onChanged: (_) => _scheduleSearch(),
      trailing: AdaptiveTapTarget(
        compact: true,
        child: BistreIconButton(
          iconBuilder: (c) => SearchCloseGlyph(color: c),
          dimension: 30,
          semanticsLabel: l10n.t(L10nKey.shellClose),
          onPressed: widget.onClose,
        ),
      ),
      children: [
        if (twoPane)
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 11,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      filterBar,
                      const FolioDivider(),
                      resultsBody.flexible,
                    ],
                  ),
                ),
                const FolioDivider(vertical: true),
                Expanded(
                  flex: 10,
                  child: GlobalSearchPreviewPane(
                    controller: ctrl,
                    hit: hits[clampedIndex],
                    query: queryController.text.trim(),
                    use24Hour: use24Hour,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onActivate: () => _activateHit(hits[clampedIndex]),
                  ),
                ),
              ],
            ),
          )
        else ...[
          filterBar,
          const FolioDivider(),
          resultsBody.flexible,
        ],
      ],
    );
  }

  Widget _buildResultsBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineSearchHit> visibleHits,
    int clampedIndex, {
    required bool use24Hour,
    required bool compactPreview,
  }) {
    final trimmed = queryController.text.trim();
    if (!canDispatchGlobalSearch(trimmed)) {
      if (trimmed.isEmpty) {
        return Semantics(
          label: l10n.t(L10nKey.searchEmptyPrompt),
          child: const SizedBox(height: 44, width: double.infinity),
        );
      }
      return FolioEmptyState.compact(
        key: const Key('global_search_min_chars_state'),
        icon: BistreUiIcon.search,
        title: l10n.t(L10nKey.searchMinCharsPrompt),
        padding: BistreSpacing.xy(20, 16),
      );
    }
    final emptyLabel = l10n.t(L10nKey.shellSearchResults, {'count': 0});
    final effectivePanel = _panelState is AsyncPanelReady && visibleHits.isEmpty
        ? const _SearchState.empty()
        : _panelState;
    return FolioAsyncPanel<List<EngineSearchHit>>(
      state: effectivePanel,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      skeletonVariant: FolioSkeletonVariant.searchHits,
      onRetry: () => unawaited(_runSearch()),
      emptyAnnouncement: emptyLabel,
      emptyBuilder: (_) => SingleChildScrollView(
        child: FolioEmptyState(
          icon: BistreUiIcon.search,
          title: emptyLabel,
          actionLabel: _hasActiveFilters
              ? l10n.t(L10nKey.searchFilterClear)
              : null,
          actionKey: _hasActiveFilters
              ? const ValueKey<String>('global_search_empty_clear_filters')
              : null,
          onAction: _hasActiveFilters ? _clearFilters : null,
          padding: BistreSpacing.xy(20, BistreSpacing.s24),
        ),
      ),
      builder: (_, _) => RepaintBoundary(
        child: ScrollEdgeFade.singleChild(
          fadeColor: theme.bgElevated,
          controller: scrollCtrl,
          padding: EdgeInsetsDirectional.zero,
          child: PaletteSelectionGlide(
            activeKey: tileKeys.putIfAbsent(clampedIndex, GlobalKey.new),
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            flush: true,
            railColor: theme.accentBrass,
            child: bistreColumn([
              for (var i = 0; i < visibleHits.length; i++) ...[
                if (i > 0) const FolioDivider(),
                GlobalSearchHitCard(
                  key: itemKeys.putIfAbsent(i, GlobalKey.new),
                  tileKey: tileKeys.putIfAbsent(i, GlobalKey.new),
                  controller: widget.controller,
                  hit: visibleHits[i],
                  query: trimmed,
                  isSelected: i == clampedIndex,
                  externalSelectionHighlight: true,
                  expandedSnippet: compactPreview && i == clampedIndex,
                  use24Hour: use24Hour,
                  onHoverEnter: () {
                    if (selectedIndex != i) setState(() => selectedIndex = i);
                  },
                  onTap: () => _activateHit(visibleHits[i]),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}
