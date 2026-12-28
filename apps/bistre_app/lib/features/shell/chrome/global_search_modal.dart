import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/folio_loading_shimmer.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/folio_async_panel.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'global_search_hit_card.dart';
import 'global_search_preview_pane.dart';
import 'search_vector_glyphs.dart';

/// Keyboard-navigable cross-chat search modal (`Ctrl+Shift+F`) with
/// speaker role and date-range filters backed by pre-LIMIT SQLite FTS5 queries.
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

  static final _kCjkChar = RegExp(
    r'[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\uFF66-\uFF9F\u{20000}-\u{2CEAF}]',
    unicode: true,
  );
  static bool _canDispatch(String q) =>
      q.runes.length >= 2 || (q.runes.length == 1 && _kCjkChar.hasMatch(q));

  @override
  String get initialPaletteQuery => widget.initialQuery;
  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  String? _selectedRole, _selectedThreadId;
  int? _selectedDays;
  _SearchState _panelState = const _SearchState.empty();
  int _searchSeq = 0;
  Timer? _debounce;
  List<EngineSearchHit> _indexedSource = const [];
  FuzzySearchIndex<EngineSearchHit>? _hitsIndex;

  List<EngineSearchHit> get _rawHits => _panelState.dataOrNull ?? const [];

  FuzzySearchIndex<EngineSearchHit> _hitsIndexFor(List<EngineSearchHit> raw) {
    if (!identical(_indexedSource, raw) || _hitsIndex == null) {
      _indexedSource = raw;
      _hitsIndex = FuzzySearchIndex<EngineSearchHit>(
        raw,
        fieldsOf: (h) => <String>[h.threadTitle, h.snippet, h.role],
      );
    }
    return _hitsIndex!;
  }

  List<EngineSearchHit> get _hits {
    final raw = _rawHits;
    if (raw.isEmpty) return raw;
    final tid = _selectedThreadId;
    if (tid == null) return raw;
    return _hitsIndexFor(raw).search('', where: (h) => h.threadId == tid);
  }

  bool get _hasActiveFilters =>
      (_selectedRole ?? _selectedDays ?? _selectedThreadId) != null;

  @override
  void initState() {
    super.initState();
    if (_canDispatch(widget.initialQuery.trim())) {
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
    if (!_canDispatch(queryController.text.trim())) {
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
    if (!_canDispatch(q)) return _setPanel(const _SearchState.empty());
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
    if (_canDispatch(queryController.text.trim())) unawaited(_runSearch());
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
    final twoPane =
        canActivate &&
        media.width >= 740 &&
        MediaQuery.textScalerOf(context).scale(1.0) < 1.5;
    final modalMaxW = twoPane
        ? (media.width * 0.88).clamp(740.0, 1060.0)
        : (media.width * 0.92)
              .clamp(math.min(300.0, media.width), 640.0)
              .toDouble();
    final modalMaxH = twoPane
        ? (media.height * 0.82).clamp(500.0, 640.0)
        : (media.height * 0.80).clamp(440.0, 560.0);
    final resultsColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildFilterBar(theme, l10n, clampedIndex),
        const FolioDivider(),
        _buildResultsBody(
          context,
          theme,
          l10n,
          clampedIndex,
          use24Hour: use24Hour,
          compactPreview: !twoPane,
        ).flexible,
      ],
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
      topPadding: 56,
      maxWidth: modalMaxW,
      maxHeight: modalMaxH,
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
                Expanded(flex: 11, child: resultsColumn),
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
          _buildFilterBar(theme, l10n, clampedIndex),
          const FolioDivider(),
          _buildResultsBody(
            context,
            theme,
            l10n,
            clampedIndex,
            use24Hour: use24Hour,
            compactPreview: true,
          ).flexible,
        ],
      ],
    );
  }

  Widget _filterDropdown<T>(
    String key,
    T? selected,
    List<(T?, String)> options,
    ValueChanged<T?> onChanged, {
    bool searchable = false,
    String? searchPlaceholder,
  }) => BistreDropdown<T?>(
    key: ValueKey(key),
    alignStart: true,
    quiet: true,
    active: selected != null,
    searchable: searchable,
    searchPlaceholder: searchPlaceholder,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    semanticsLabel: options.first.$2,
    selected: selected,
    onSelected: (v) => _applyFilter(() => onChanged(v)),
    options: [
      for (final (v, label) in options)
        BistreDropdownOption(value: v, label: label),
    ],
  );

  List<(String?, String)> _threadFilterOptions(
    BistreLocalizationController l10n,
  ) {
    final seen = <String, String>{};
    for (final h in _rawHits) {
      seen.putIfAbsent(
        h.threadId,
        () => GlobalSearchHitCard.resolveHitTitle(widget.controller, h, l10n),
      );
    }
    for (final th in widget.controller.threads) {
      if (th.title.trim().isNotEmpty) {
        seen.putIfAbsent(th.id, th.title.trim);
      }
    }
    return <(String?, String)>[
      (null, l10n.t(L10nKey.sidebarScopeAll)),
      for (final e in seen.entries) (e.key, e.value),
    ];
  }

  Widget _buildFilterBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int clampedIndex,
  ) {
    final t = l10n.t;
    final hits = _hits;
    final showCount =
        _canDispatch(queryController.text.trim()) &&
        (_panelState is AsyncPanelReady || _panelState.isRefreshing);
    final announcement = _panelState.isRefreshing
        ? t(L10nKey.asyncPanelLoading)
        : t(L10nKey.shellSearchResults, {'count': hits.length});
    final counterLabel = _panelState.isRefreshing
        ? t(L10nKey.asyncPanelLoading)
        : hits.isEmpty
        ? '0 / 0'
        : '${clampedIndex + 1} / ${hits.length}';
    return BistreSpacing.steb(8, 6, 16, 6).pad(
      Row(
        key: const ValueKey('global_search_filter_bar'),
        spacing: BistreSpacing.s8,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: bistreRow([
              _filterDropdown<String>(
                'global_search_role_filter',
                _selectedRole,
                [
                  (null, t(L10nKey.searchFilterAllRoles)),
                  ('user', t(L10nKey.shellRoleUser)),
                  ('assistant', t(L10nKey.shellRoleAssistant)),
                ],
                (v) => _selectedRole = v,
              ),
              _filterDropdown<int>('global_search_date_filter', _selectedDays, [
                (null, t(L10nKey.searchFilterAnyTime)),
                (7, t(L10nKey.searchFilterLast7Days)),
                (30, t(L10nKey.searchFilterLast30Days)),
                (90, t(L10nKey.searchFilterLast90Days)),
              ], (v) => _selectedDays = v),
              if (_threadFilterOptions(l10n) case final threadOpts
                  when threadOpts.length > 2)
                _filterDropdown<String>(
                  'global_search_thread_filter',
                  _selectedThreadId,
                  threadOpts,
                  (v) => _selectedThreadId = v,
                  searchable: true,
                  searchPlaceholder: t(L10nKey.sidebarFilterPlaceholder),
                ),
              if (_hasActiveFilters)
                BistreInteractive(
                  key: const ValueKey('global_search_clear_filters'),
                  semanticsLabel: t(L10nKey.searchFilterClear),
                  focusBorderRadius: BistreRadius.r6,
                  onTap: _clearFilters,
                  builder: (_, hovered, _) => DecoratedBox(
                    decoration: BoxDecoration(
                      color: hovered ? theme.hoverTint : null,
                      borderRadius: BorderRadius.circular(BistreRadius.r6),
                    ),
                    child: BistreSpacing.xy(8, 4).pad(
                      InkText.caption(
                        t(L10nKey.searchFilterClear),
                        color: theme.accentBrass,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
            ], spacing: 4),
          ).exp,
          if (showCount)
            BistreLiveStatus(
              announcement: announcement,
              debounce: BistreLiveStatus.defaultDebounce,
              child: InkText.caption(
                counterLabel,
                color: theme.inkMuted,
                tabularFigures: true,
                textDirection: _panelState.isRefreshing
                    ? null
                    : TextDirection.ltr,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildResultsBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int clampedIndex, {
    required bool use24Hour,
    required bool compactPreview,
  }) {
    Widget emptyState(String text, {bool offerClearFilters = false}) =>
        FolioEmptyState(
          icon: BistreUiIcon.search,
          title: text,
          actionLabel: offerClearFilters && _hasActiveFilters
              ? l10n.t(L10nKey.searchFilterClear)
              : null,
          actionKey: offerClearFilters && _hasActiveFilters
              ? const ValueKey<String>('global_search_empty_clear_filters')
              : null,
          onAction: offerClearFilters && _hasActiveFilters
              ? _clearFilters
              : null,
          padding: BistreSpacing.xy(20, BistreSpacing.s24),
        );
    final trimmed = queryController.text.trim();
    if (!_canDispatch(trimmed)) {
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
    final effectivePanel = _panelState is AsyncPanelReady && _hits.isEmpty
        ? const _SearchState.empty()
        : _panelState;
    return FolioAsyncPanel<List<EngineSearchHit>>(
      state: effectivePanel,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      skeletonVariant: FolioSkeletonVariant.searchHits,
      onRetry: () => unawaited(_runSearch()),
      emptyAnnouncement: emptyLabel,
      emptyBuilder: (_) => emptyState(emptyLabel, offerClearFilters: true),
      builder: (_, _) {
        final visibleHits = _hits;
        return ScrollEdgeFade.singleChild(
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
        );
      },
    );
  }
}
