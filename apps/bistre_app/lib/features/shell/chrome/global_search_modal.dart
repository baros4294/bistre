import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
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

/// Keyboard-navigable cross-chat search modal (`Ctrl+Shift+F`) with project,
/// speaker role, and date-range filters backed by pre-LIMIT SQLite FTS5 queries.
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

  String? _selectedProjectId, _selectedRole;
  int? _selectedDays;
  _SearchState _panelState = const _SearchState.empty();
  int _searchSeq = 0;
  Timer? _debounce;

  List<EngineSearchHit> get _hits => _panelState.dataOrNull ?? const [];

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
      final hits = await widget.controller.searchGlobalMessages(
        q,
        workspaceId: _selectedProjectId,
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final hits = _hits;
    final clampedIndex = hits.isEmpty
        ? 0
        : selectedIndex.clamp(0, hits.length - 1);
    final canActivate = _panelState is AsyncPanelReady && hits.isNotEmpty;
    return PaletteModalFrame(
      onDismiss: widget.onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: queryController.value,
        itemCount: canActivate ? hits.length : 0,
        selectedIndex: clampedIndex,
        onSelect: selectAndReveal,
        onActivate: () => _activateHit(hits[clampedIndex]),
      ),
      topPadding: 56,
      maxWidth: 640,
      maxHeight: 540,
      queryController: queryController,
      queryFocus: queryFocus,
      placeholder: l10n.t(L10nKey.searchGlobalPlaceholder),
      semanticsLabel: l10n.t(L10nKey.searchGlobalTitle),
      onSubmitted: () {
        if (canActivate) _activateHit(hits[clampedIndex]);
      },
      onChanged: (_) => _scheduleSearch(),
      trailing: bistreCloseButton(
        l10n.t(L10nKey.shellClose),
        widget.onClose,
        size: 14,
      ),
      children: [
        _buildFilterBar(l10n, ctrl),
        const FolioDivider(),
        _buildResultsBody(context, theme, l10n, clampedIndex).flexible,
      ],
    );
  }

  Widget _filterDropdown<T>(
    String key,
    T? selected,
    List<(T?, String)> options,
    ValueChanged<T?> onChanged,
  ) => BistreDropdown<T?>(
    key: ValueKey(key),
    alignStart: true,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    semanticsLabel: options.first.$2,
    selected: selected,
    onSelected: (v) => _applyFilter(() => onChanged(v)),
    options: [
      for (final (v, label) in options)
        BistreDropdownOption(value: v, label: label),
    ],
  );

  Widget _buildFilterBar(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final t = l10n.t;
    final hasFilters =
        (_selectedProjectId ?? _selectedRole ?? _selectedDays) != null;
    return BistreSpacing.xy(14, 8).pad(
      Row(
        key: const ValueKey('global_search_filter_bar'),
        spacing: BistreSpacing.s8,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: BistreSpacing.s8,
              children: [
                _filterDropdown<String>(
                  'global_search_project_filter',
                  _selectedProjectId,
                  [
                    (null, t(L10nKey.searchFilterAllProjects)),
                    for (final p in ctrl.projects) (p.id, p.name),
                  ],
                  (v) => _selectedProjectId = v,
                ).constrain(maxWidth: 220),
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
                _filterDropdown<int>(
                  'global_search_date_filter',
                  _selectedDays,
                  [
                    (null, t(L10nKey.searchFilterAnyTime)),
                    (7, t(L10nKey.searchFilterLast7Days)),
                    (30, t(L10nKey.searchFilterLast30Days)),
                    (90, t(L10nKey.searchFilterLast90Days)),
                  ],
                  (v) => _selectedDays = v,
                ),
              ],
            ),
          ).exp,
          if (hasFilters)
            EngravedButton(
              key: const ValueKey('global_search_clear_filters'),
              label: t(L10nKey.searchFilterClear),
              compact: true,
              onPressed: () => _applyFilter(() {
                _selectedProjectId = _selectedRole = null;
                _selectedDays = null;
              }),
            ),
        ],
      ),
    );
  }

  Widget _buildResultsBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int clampedIndex,
  ) {
    Widget note(String text) =>
        const EdgeInsetsDirectional.all(BistreSpacing.s24).pad(
          InkText.compact(
            text,
            color: theme.inkMuted,
            textAlign: TextAlign.center,
          ),
        );
    final trimmed = queryController.text.trim();
    if (!_canDispatch(trimmed)) {
      return note(
        l10n.t(
          trimmed.isEmpty
              ? L10nKey.searchEmptyPrompt
              : L10nKey.searchMinCharsPrompt,
        ),
      );
    }
    final emptyLabel = l10n.t(L10nKey.shellSearchResults, {'count': 0});
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false;
    return FolioAsyncPanel<List<EngineSearchHit>>(
      state: _panelState,
      skeletonStyle: FolioSkeletonStyle.cards,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      onRetry: () => unawaited(_runSearch()),
      emptyAnnouncement: emptyLabel,
      emptyBuilder: (_) => note(emptyLabel),
      builder: (_, hits) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BistreLiveStatus.text(
            _panelState.isRefreshing
                ? l10n.t(L10nKey.asyncPanelLoading)
                : l10n.t(L10nKey.shellSearchResults, {'count': hits.length}),
            color: theme.inkMuted,
            padding: BistreSpacing.steb(14, 6, 14, 2),
          ),
          ScrollEdgeFade.singleChild(
            fadeColor: theme.bgElevated,
            controller: scrollCtrl,
            padding: BistreSpacing.steb(8, 4, 8, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < hits.length; i++)
                  GlobalSearchHitCard(
                    key: itemKeys.putIfAbsent(i, GlobalKey.new),
                    controller: widget.controller,
                    hit: hits[i],
                    isSelected: i == clampedIndex,
                    use24Hour: use24Hour,
                    onHoverEnter: () {
                      if (selectedIndex != i) setState(() => selectedIndex = i);
                    },
                    onTap: () => _activateHit(hits[i]),
                  ),
              ],
            ),
          ).flexible,
        ],
      ),
    );
  }
}
