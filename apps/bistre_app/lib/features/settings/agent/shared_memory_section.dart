import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'memory_detail_pane.dart';
import 'memory_ledger_facets.dart';
import 'memory_ledger_row.dart';

export 'memory_ledger_row.dart' show MemoryLedgerRow, formatMemoryTimestamp;

/// Shared memory add/edit/pin/delete editorial ledger used by Settings > Agent > Memory.
///
/// Scales cleanly to unlimited memory entries with instant [FuzzySearchIndex] filtering,
/// an unlimited vertical searchable scope/tag/entity [BistreDropdown], directional
/// `2.5 px` start-edge rubric rails, responsive desktop master-detail inspection,
/// and system-aware 24-hour / ISO date timestamps.
class SharedMemoryList extends StatefulWidget {
  const SharedMemoryList({
    super.key,
    required this.controller,
    required this.entries,
    this.scope = 'global',
    this.scopeId = 'default',
    required this.placeholder,
    required this.emptyMessage,
    this.rowPadding = const EdgeInsetsDirectional.symmetric(
      horizontal: BistreSpacing.s4,
      vertical: BistreSpacing.s12,
    ),
    this.withDividers = false,
    this.divideInput = false,
  });

  final FolioController controller;
  final List<EngineMemoryEntry> entries;
  final String scope, scopeId, placeholder, emptyMessage;
  final EdgeInsetsGeometry rowPadding;
  final bool withDividers, divideInput;

  @override
  State<SharedMemoryList> createState() => _SharedMemoryListState();
}

class _SharedMemoryListState extends State<SharedMemoryList> {
  static const int _kSearchThreshold = 2;
  static const int _kVirtualizeThreshold = 12;
  static const double _kMasterDetailBreakpoint = 1040.0;

  final TextEditingController _editCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _addBtnFocus = FocusNode();
  final FocusNode _editFocus = FocusNode();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'memory_search');
  String? _editingId;
  String? _selectedId;
  String? _recentlySavedId;
  Timer? _savedPulseTimer;
  String _query = '';
  String _filterValue = kLedgerFilterAll;
  bool _searchFocused = false;
  late List<EngineMemoryEntry> _ordered;
  late FuzzySearchIndex<EngineMemoryEntry> _index;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocusChange);
    _rebuildIndex();
  }

  @override
  void didUpdateWidget(covariant SharedMemoryList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entries != widget.entries) _rebuildIndex();
  }

  @override
  void dispose() {
    _savedPulseTimer?.cancel();
    _searchFocus
      ..removeListener(_onSearchFocusChange)
      ..dispose();
    _editCtrl.dispose();
    _searchCtrl.dispose();
    _addBtnFocus.dispose();
    _editFocus.dispose();
    super.dispose();
  }

  void _onSearchFocusChange() {
    if (_searchFocused != _searchFocus.hasFocus && mounted) {
      setState(() => _searchFocused = _searchFocus.hasFocus);
    }
  }

  void _rebuildIndex() {
    _ordered = <EngineMemoryEntry>[
      for (final e in widget.entries)
        if (e.pinned) e,
      for (final e in widget.entries)
        if (!e.pinned) e,
    ];
    _index = FuzzySearchIndex<EngineMemoryEntry>(
      _ordered,
      fieldsOf: (e) => <String>[
        e.content,
        e.key,
        e.scope,
        ...extractLedgerTags(e.content, key: e.key),
      ],
    );
  }

  Future<void> _openAddModal() async {
    await pushBistreModal(
      context,
      (onClose) => AddMemoryDialog(
        controller: widget.controller,
        scope: widget.scope,
        scopeId: widget.scopeId,
        placeholder: widget.placeholder,
        onClose: onClose,
      ),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    if (mounted) restoreFocusNextFrame(_addBtnFocus);
  }

  void _beginEdit(EngineMemoryEntry mem) {
    setState(() {
      _editingId = mem.id;
      _selectedId = mem.id;
      _editCtrl.text = mem.content;
    });
    restoreFocusNextFrame(_editFocus);
  }

  Future<void> _commitEdit(EngineMemoryEntry mem) async {
    final next = _editCtrl.text.trim();
    if (next.isEmpty) return;
    _savedPulseTimer?.cancel();
    setState(() {
      _editingId = null;
      _recentlySavedId = mem.id;
    });
    await widget.controller.memoryCronController.updateMemoryEntry(mem, next);
    if (!mounted) return;
    _savedPulseTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _recentlySavedId = null);
    });
  }

  void _clearSearch() {
    _searchCtrl.clear();
    setState(() => _query = '');
  }

  void _clearAllFilters() {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _filterValue = kLedgerFilterAll;
    });
  }

  Widget _buildSearchField(
    BistreThemeData t,
    BistreLocalizationController l, {
    required int visibleCount,
    required int totalCount,
    required bool isFiltering,
  }) {
    final searchFill = _searchFocused || t.reducedEffects
        ? t.bgElevated
        : t.recessedSurfaceOn(t.bgCanvas, lightDepth: 0.045);
    final searchBorder = _searchFocused
        ? t.accentBrass
        : (t.reducedEffects ? t.borderControl : t.borderHairline);
    return EaseDecoration(
      decoration: bistreBox(
        color: searchFill,
        radius: BistreRadius.control,
        borderColor: searchBorder,
        borderWidth: 1,
      ),
      child: BistreSpacing.xy(10, 6).pad(
        bistreRow([
          BistreUiIcon.search.glyph(
            13,
            _searchFocused ? t.accentBrass : t.inkMuted,
          ),
          const SizedBox(width: 8),
          QuillInput(
            key: const Key('memory_search_input'),
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: l.t(L10nKey.memoryTitle),
            semanticsLabel: l.t(L10nKey.memoryTitle),
            maxLines: 1,
            submitOnEnter: false,
            frameless: true,
            compact: true,
            onChanged: (v) => setState(() => _query = v),
            onSubmitted: () {},
          ).exp,
          if (isFiltering) ...[
            const SizedBox(width: 8),
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                '$visibleCount / $totalCount',
                key: const Key('memory_match_count'),
                color: t.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
          ],
          if (_query.isNotEmpty) ...[
            const SizedBox(width: 4),
            bistreCloseButton(
              l.t(L10nKey.settingsClearSearch),
              _clearSearch,
              size: 12,
              dimension: 24,
            ),
          ],
        ], max: true),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool showSearch,
    required List<BistreDropdownOption<String>> filterOptions,
    required String activeFilter,
    required int visibleCount,
    required int totalCount,
  }) {
    final isFiltering =
        _query.trim().isNotEmpty || activeFilter != kLedgerFilterAll;
    final showFilter = filterOptions.length > 1;
    return BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
      bistreColumn([
        bistreWrap(
          [
            EngravedButton(
              key: const Key('memory_add_open_btn'),
              focusNode: _addBtnFocus,
              label: l.t(L10nKey.memoryAddAction),
              primary: true,
              compact: true,
              icon: BistreUiIcon.plus,
              iconColor: t.onAccentWax,
              onPressed: () => unawaited(_openAddModal()),
            ),
            if (widget.entries.isNotEmpty)
              bistreWrap(
                [
                  if (showFilter)
                    BistreDropdown<String>(
                      key: const Key('memory_filter_dropdown'),
                      options: filterOptions,
                      selected: activeFilter,
                      onSelected: (v) => setState(() => _filterValue = v),
                      semanticsLabel: l.t(L10nKey.memoryTitle),
                      searchPlaceholder: l.t(L10nKey.settingsSearchPlaceholder),
                      searchFieldKey: const Key('memory_filter_search_input'),
                      searchable: true,
                      quiet: true,
                      active: activeFilter != kLedgerFilterAll,
                      minMenuWidth: 196,
                      reduceMotionOverride:
                          widget.controller.reduceMotionOverride,
                    ),
                  InkText.caption(
                    l.t(L10nKey.memorySavedCount, {
                      'count': widget.entries.length,
                    }),
                    key: const Key('memory_saved_count'),
                    color: t.inkMuted,
                    fontWeight: FontWeight.w600,
                    tabularFigures: true,
                  ),
                ],
                spacing: BistreSpacing.s12,
                runSpacing: BistreSpacing.s8,
                center: true,
              ),
          ],
          spacing: BistreSpacing.s12,
          runSpacing: BistreSpacing.s8,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
        if (showSearch)
          _buildSearchField(
            t,
            l,
            visibleCount: visibleCount,
            totalCount: totalCount,
            isFiltering: isFiltering,
          ),
      ], spacing: 10),
    );
  }

  Widget _buildEmptyState(BistreLocalizationController l) => FolioEmptyState(
    key: const Key('memory_empty_state'),
    icon: BistreUiIcon.memory,
    title: widget.emptyMessage,
    cue: l.t(L10nKey.memoryEmptyHint),
    actionLabel: l.t(L10nKey.memoryAddAction),
    actionKey: const Key('memory_empty_add_action'),
    onAction: () => unawaited(_openAddModal()),
    padding: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24),
  );

  Widget _buildRow(
    EngineMemoryEntry entry,
    DateTime now,
    BistreLocalizationController l, {
    required bool selected,
    required bool masterDetail,
  }) => MemoryLedgerRow(
    entry: entry,
    rowPadding: widget.rowPadding,
    isEditing: _editingId == entry.id,
    selected: masterDetail && selected,
    recentlySaved: _recentlySavedId == entry.id,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    editController: _editCtrl,
    editFocus: _editFocus,
    placeholder: widget.placeholder,
    timestampLabel: formatMemoryTimestamp(entry.updatedAtMs, now: now, l10n: l),
    onSelect: masterDetail
        ? () => setState(() => _selectedId = entry.id)
        : null,
    onCopy: () => unawaited(widget.controller.copyText(entry.content)),
    onTogglePin: () =>
        widget.controller.memoryCronController.toggleMemoryPinned(entry),
    onBeginEdit: () => _beginEdit(entry),
    onCancelEdit: () => setState(() => _editingId = null),
    onCommitEdit: () => _commitEdit(entry),
    onDelete: () =>
        widget.controller.memoryCronController.deleteMemoryEntry(entry.id),
  );

  Widget _buildLedgerList(
    BistreThemeData t,
    BistreLocalizationController l,
    List<EngineMemoryEntry> visible,
    DateTime now, {
    required String? selectedId,
    required bool masterDetail,
  }) {
    if (visible.length > _kVirtualizeThreshold) {
      return SizedBox(
        height: 440,
        child: ScrollEdgeFade(
          fadeColor: t.bgCanvas,
          child: ListView.separated(
            key: const Key('memory_virtualized_list'),
            padding: EdgeInsetsDirectional.zero,
            itemCount: visible.length,
            separatorBuilder: (_, _) => widget.withDividers
                ? const FolioDivider()
                : const SizedBox.shrink(),
            itemBuilder: (_, i) => _buildRow(
              visible[i],
              now,
              l,
              selected: visible[i].id == selectedId,
              masterDetail: masterDetail,
            ),
          ),
        ),
      );
    }
    return bistreColumn([
      for (var i = 0; i < visible.length; i++) ...[
        if (widget.withDividers && i > 0) const FolioDivider(),
        _buildRow(
          visible[i],
          now,
          l,
          selected: visible[i].id == selectedId,
          masterDetail: masterDetail,
        ),
      ],
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final now = widget.controller.now();
    final filterOptions = buildMemoryFilterOptions(
      _ordered,
      allLabel: l.t(L10nKey.studioFilesAll),
      pinnedLabel: l.t(L10nKey.memoryPinnedBadge),
    );
    final activeFilter = filterOptions.any((o) => o.value == _filterValue)
        ? _filterValue
        : kLedgerFilterAll;
    final showSearch =
        _ordered.length >= _kSearchThreshold ||
        _query.isNotEmpty ||
        activeFilter != kLedgerFilterAll;
    final trimmed = _query.trim();
    final searched = trimmed.isEmpty ? _ordered : _index.search(trimmed);
    final visible = activeFilter == kLedgerFilterAll
        ? searched
        : searched
              .where((e) => matchesMemoryFilter(e, activeFilter))
              .toList(growable: false);

    final selectedEntry = visible.isEmpty
        ? null
        : visible.firstWhere(
            (e) => e.id == _selectedId,
            orElse: () => visible.first,
          );

    return bistreColumn([
      _buildHeader(
        t,
        l,
        showSearch: showSearch,
        filterOptions: filterOptions,
        activeFilter: activeFilter,
        visibleCount: visible.length,
        totalCount: _ordered.length,
      ),
      if (widget.divideInput || widget.withDividers) const FolioDivider(),
      if (_ordered.isEmpty)
        _buildEmptyState(l)
      else if (visible.isEmpty)
        FolioEmptyState.compact(
          key: const Key('memory_search_empty'),
          icon: BistreUiIcon.search,
          title: l.t(L10nKey.commonNoMatches),
          actionLabel: l.t(L10nKey.settingsClearSearch),
          actionKey: const Key('memory_clear_filters_action'),
          onAction: _clearAllFilters,
          announce: true,
          padding: BistreSpacing.xy(BistreSpacing.s16, 20),
        )
      else
        LayoutBuilder(
          builder: (ctx, constraints) {
            final textScale = MediaQuery.textScalerOf(ctx).scale(1.0);
            final effectiveW = constraints.maxWidth / textScale;
            final masterDetail =
                effectiveW >= _kMasterDetailBreakpoint &&
                _ordered.length >= 2 &&
                selectedEntry != null;
            final list = _buildLedgerList(
              t,
              l,
              visible,
              now,
              selectedId: selectedEntry?.id,
              masterDetail: masterDetail,
            );
            if (!masterDetail) return list;
            return Row(
              key: const Key('memory_master_detail_split'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: list),
                Expanded(
                  flex: 2,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: BorderDirectional(
                        start: BorderSide(
                          color: t.reducedEffects
                              ? t.borderControl
                              : t.borderHairline,
                        ),
                      ),
                    ),
                    child: BistreSpacing.only(s: 12).pad(
                      MemoryDetailPane(
                        entry: selectedEntry,
                        timestampLabel: formatMemoryTimestamp(
                          selectedEntry.updatedAtMs,
                          now: now,
                          l10n: l,
                        ),
                        reduceMotionOverride:
                            widget.controller.reduceMotionOverride,
                        onCopy: () => unawaited(
                          widget.controller.copyText(selectedEntry.content),
                        ),
                        onTogglePin: () => widget
                            .controller
                            .memoryCronController
                            .toggleMemoryPinned(selectedEntry),
                        onBeginEdit: () => _beginEdit(selectedEntry),
                        onDelete: () => widget.controller.memoryCronController
                            .deleteMemoryEntry(selectedEntry.id),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
    ]);
  }
}
