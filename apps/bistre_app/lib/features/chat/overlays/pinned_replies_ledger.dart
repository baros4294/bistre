import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/agent/memory_ledger_facets.dart';
import '../../shell/controller/folio_controller.dart';
import 'pinned_replies_row.dart';

/// Editorial hairline-separated ledger listing all pinned messages in the
/// active conversation with fuzzy filtering, unlimited vertical searchable
/// role/tag filtering, desktop master-detail reading pane, system-aware 24h/ISO
/// timestamps, instant jump-to-message, and inline copy confirmation motion.
class PinnedRepliesModal extends StatefulWidget {
  const PinnedRepliesModal({
    super.key,
    required this.controller,
    required this.onClose,
  });

  final FolioController controller;
  final VoidCallback onClose;

  @override
  State<PinnedRepliesModal> createState() => _PinnedRepliesModalState();
}

class _PinnedRepliesModalState extends State<PinnedRepliesModal> {
  static const double _kMasterDetailBreakpoint = 680.0;

  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  bool _searchFocused = false;
  String _query = '';
  String _filterValue = kLedgerFilterAll;
  String? _selectedId;
  List<EngineNode> _indexedSource = const <EngineNode>[];
  String _indexedLocale = '';
  FuzzySearchIndex<EngineNode> _index = FuzzySearchIndex<EngineNode>(
    const <EngineNode>[],
    fieldsOf: (_) => const <String>[],
  );

  @override
  void initState() {
    super.initState();
    _queryFocus.addListener(_onSearchFocus);
  }

  @override
  void dispose() {
    _queryFocus
      ..removeListener(_onSearchFocus)
      ..dispose();
    _queryCtrl.dispose();
    super.dispose();
  }

  void _onSearchFocus() {
    if (_searchFocused != _queryFocus.hasFocus && mounted) {
      setState(() => _searchFocused = _queryFocus.hasFocus);
    }
  }

  void _syncIndex(List<EngineNode> pinned, BistreLocalizationController l10n) {
    if (identical(_indexedSource, pinned) &&
        _indexedLocale == l10n.activeLocale) {
      return;
    }
    _indexedSource = pinned;
    _indexedLocale = l10n.activeLocale;
    _index = FuzzySearchIndex<EngineNode>(
      pinned,
      fieldsOf: (n) {
        final role = l10n.t(
          n.role == 'user' ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
        );
        return <String>[n.content, role, ...extractLedgerTags(n.content)];
      },
    );
  }

  void _clearSearch() {
    _queryCtrl.clear();
    setState(() => _query = '');
  }

  void _clearAllFilters() {
    _queryCtrl.clear();
    setState(() {
      _query = '';
      _filterValue = kLedgerFilterAll;
    });
  }

  void _jumpToNode(EngineNode node) {
    widget.onClose();
    unawaited(widget.controller.revealNode(node.threadId, node.id));
  }

  Widget _buildSearchBar(
    BistreThemeData t,
    BistreLocalizationController l10n, {
    required List<BistreDropdownOption<String>> filterOptions,
    required String activeFilter,
    required int shown,
    required int total,
  }) {
    final fill = _searchFocused || t.reducedEffects
        ? t.bgElevated
        : t.recessedSurfaceOn(t.bgElevated, lightDepth: 0.045);
    final border = _searchFocused
        ? t.accentBrass
        : (t.reducedEffects ? t.borderControl : t.borderHairline);
    final isFiltering =
        _query.trim().isNotEmpty || activeFilter != kLedgerFilterAll;
    final searchBox = EaseDecoration(
      decoration: bistreBox(
        color: fill,
        radius: BistreRadius.control,
        borderColor: border,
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
            key: const ValueKey<String>('pinned_ledger_search'),
            controller: _queryCtrl,
            focusNode: _queryFocus,
            placeholder: l10n.t(L10nKey.chatNavFilterPlaceholder),
            semanticsLabel: l10n.t(L10nKey.chatNavFilterPlaceholder),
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
                '$shown / $total',
                key: const Key('pinned_match_count'),
                color: t.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
          ],
          if (_query.isNotEmpty) ...[
            const SizedBox(width: 4),
            bistreCloseButton(
              l10n.t(L10nKey.settingsClearSearch),
              _clearSearch,
              size: 12,
              dimension: 24,
            ),
          ],
        ], max: true),
      ),
    );
    if (filterOptions.length <= 1) return searchBox;
    return bistreRow(
      [
        searchBox.exp,
        BistreDropdown<String>(
          key: const Key('pinned_filter_dropdown'),
          options: filterOptions,
          selected: activeFilter,
          onSelected: (v) => setState(() => _filterValue = v),
          semanticsLabel: l10n.t(L10nKey.chatNavFilterPlaceholder),
          searchPlaceholder: l10n.t(L10nKey.settingsSearchPlaceholder),
          searchFieldKey: const Key('pinned_filter_search_input'),
          searchable: true,
          quiet: true,
          active: activeFilter != kLedgerFilterAll,
          minMenuWidth: 184,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget _buildListBody(
    BistreThemeData t,
    List<EngineNode> pinned,
    List<EngineNode> filtered,
  ) {
    final selectedNode = filtered.firstWhere(
      (n) => n.id == _selectedId,
      orElse: () => filtered.first,
    );
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final textScale = MediaQuery.textScalerOf(ctx).scale(1.0);
        final effectiveW = constraints.maxWidth / textScale;
        final masterDetail =
            effectiveW >= _kMasterDetailBreakpoint &&
            constraints.maxHeight >= 220;
        final list = ScrollEdgeFade(
          fadeColor: t.bgElevated,
          child: ListView.separated(
            shrinkWrap: !masterDetail && filtered.length <= 6,
            itemCount: filtered.length,
            separatorBuilder: (_, _) => const FolioDivider(),
            itemBuilder: (_, i) {
              final node = filtered[i];
              final originalIdx = pinned.indexOf(node) + 1;
              return PinnedLedgerRow(
                key: ValueKey<String>('pinned_item_${node.id}'),
                node: node,
                indexNumber: originalIdx > 0 ? originalIdx : i + 1,
                selected: masterDetail && node.id == selectedNode.id,
                reduceMotionOverride: widget.controller.reduceMotionOverride,
                onSelect: masterDetail
                    ? () {
                        if (node.id == selectedNode.id) {
                          _jumpToNode(node);
                        } else {
                          setState(() => _selectedId = node.id);
                        }
                      }
                    : null,
                onJump: () => _jumpToNode(node),
                onCopy: () =>
                    unawaited(widget.controller.copyText(node.content)),
                onUnpin: () => unawaited(
                  widget.controller.threadBranchController.togglePinNode(
                    node.id,
                  ),
                ),
              );
            },
          ),
        );
        if (!masterDetail) return list;
        final selIdx = pinned.indexOf(selectedNode) + 1;
        return Row(
          key: const Key('pinned_master_detail_split'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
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
                  PinnedReplyDetailPane(
                    node: selectedNode,
                    indexNumber: selIdx > 0 ? selIdx : 1,
                    reduceMotionOverride:
                        widget.controller.reduceMotionOverride,
                    onJump: () => _jumpToNode(selectedNode),
                    onCopy: () => unawaited(
                      widget.controller.copyText(selectedNode.content),
                    ),
                    onUnpin: () => unawaited(
                      widget.controller.threadBranchController.togglePinNode(
                        selectedNode.id,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.controller.threadStore,
        widget.controller.prefs,
      ]),
      builder: (context, _) {
        final pinned = widget.controller.pinnedNodes;
        _syncIndex(pinned, l10n);
        final filterOptions = buildPinnedFilterOptions(
          pinned,
          allLabel: l10n.t(L10nKey.studioFilesAll),
          assistantLabel: l10n.t(L10nKey.shellRoleAssistant),
          userLabel: l10n.t(L10nKey.shellRoleUser),
        );
        final activeFilter = filterOptions.any((o) => o.value == _filterValue)
            ? _filterValue
            : kLedgerFilterAll;
        final q = _query.trim();
        final searched = q.isEmpty ? pinned : _index.search(q);
        final filtered = activeFilter == kLedgerFilterAll
            ? searched
            : searched
                  .where((n) => matchesPinnedFilter(n, activeFilter))
                  .toList(growable: false);
        return BistreModalDialog(
          key: const ValueKey<String>('pinned_replies_modal'),
          icon: BistreUiIcon.pin,
          title: l10n.t(L10nKey.chatPinnedTitle, {'count': pinned.length}),
          closeLabel: l10n.t(L10nKey.shellClose),
          onClose: widget.onClose,
          recessedHeader: true,
          showDivider: true,
          debugLabel: 'pinned_replies',
          maxWidth: (media.width * 0.92).clamp(280.0, 820.0),
          maxHeight: media.height * 0.78,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          child: pinned.isEmpty
              ? FolioEmptyState(
                  key: const Key('pinned_replies_empty_state'),
                  icon: BistreUiIcon.pin,
                  title: l10n.t(L10nKey.chatPinnedEmpty),
                  cue: l10n.t(L10nKey.chatPinnedEmptyHint),
                  padding: BistreSpacing.xy(BistreSpacing.s16, 20),
                )
              : bistreColumn([
                  _buildSearchBar(
                    t,
                    l10n,
                    filterOptions: filterOptions,
                    activeFilter: activeFilter,
                    shown: filtered.length,
                    total: pinned.length,
                  ),
                  const FolioDivider(),
                  if (filtered.isEmpty)
                    FolioEmptyState.compact(
                      key: const Key('pinned_ledger_no_matches'),
                      icon: BistreUiIcon.search,
                      title: l10n.t(L10nKey.commonNoMatches),
                      actionLabel: l10n.t(L10nKey.settingsClearSearch),
                      actionKey: const Key('pinned_ledger_clear_search'),
                      onAction: _clearAllFilters,
                      announce: true,
                      padding: BistreSpacing.xy(BistreSpacing.s12, 16),
                    )
                  else
                    _buildListBody(t, pinned, filtered).flexible,
                ], spacing: BistreSpacing.s8),
        );
      },
    );
  }
}
