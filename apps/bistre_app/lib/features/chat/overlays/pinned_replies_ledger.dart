import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show folioBorderColor, folioIconPlaque, folioRecessedWellDecoration;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/agent/memory_ledger_facets.dart';
import '../../shell/controller/folio_controller.dart';
import 'pinned_replies_row.dart';

/// Hairline-separated ledger listing all pinned messages in the active
/// conversation with fuzzy filtering, vertical role/tag filtering, and
/// jump-to-message navigation.
class PinnedRepliesModal extends StatefulWidget {
  const PinnedRepliesModal({
    super.key,
    required this.controller,
    required this.onClose,
    this.visible = true,
    this.onExitComplete,
  });

  final FolioController controller;
  final VoidCallback onClose;
  final bool visible;
  final VoidCallback? onExitComplete;

  @override
  State<PinnedRepliesModal> createState() => _PinnedRepliesModalState();
}

class _PinnedRepliesModalState extends State<PinnedRepliesModal> {
  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  String _query = '';
  String _filterValue = kLedgerFilterAll;
  List<EngineNode> _indexedSource = const <EngineNode>[];
  String _indexedLocale = '';
  FuzzySearchIndex<EngineNode> _index = FuzzySearchIndex<EngineNode>(
    const <EngineNode>[],
    fieldsOf: (_) => const <String>[],
  );

  @override
  void dispose() {
    _queryFocus.dispose();
    _queryCtrl.dispose();
    super.dispose();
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

  void _clearAllFilters() {
    _queryCtrl.clear();
    setState(() {
      _query = '';
      _filterValue = kLedgerFilterAll;
    });
  }

  void _jumpToNode(EngineNode node) {
    widget.onClose();
    unawaited(
      widget.controller.threadBranchController.revealNode(
        node.threadId,
        node.id,
      ),
    );
  }

  Widget _buildSearchBar(
    BistreLocalizationController l10n, {
    required List<BistreDropdownOption<String>> filterOptions,
    required String activeFilter,
    required int shown,
    required int total,
  }) {
    final isFiltering =
        _query.trim().isNotEmpty || activeFilter != kLedgerFilterAll;
    final searchBox = BistreSearchField(
      controller: _queryCtrl,
      focusNode: _queryFocus,
      inputKey: const ValueKey<String>('pinned_ledger_search'),
      counterKey: const Key('pinned_match_count'),
      placeholder: l10n.t(L10nKey.chatNavFilterPlaceholder),
      counterText: isFiltering ? '$shown / $total' : null,
      compact: true,
      canvasBase: false,
      onChanged: (v) => setState(() => _query = v),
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

  Widget _buildRow(List<EngineNode> pinned, EngineNode node, int index) {
    final originalIdx = pinned.indexOf(node) + 1;
    return PinnedLedgerRow(
      key: ValueKey<String>('pinned_item_${node.id}'),
      node: node,
      indexNumber: originalIdx > 0 ? originalIdx : index + 1,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      onJump: () => _jumpToNode(node),
      onCopy: () => unawaited(widget.controller.copyText(node.content)),
      onUnpin: () => unawaited(
        widget.controller.threadBranchController.togglePinNode(node.id),
      ),
    );
  }

  Widget _buildListBody(
    BistreThemeData t,
    List<EngineNode> pinned,
    List<EngineNode> filtered,
  ) => filtered.length <= 6
      ? ScrollEdgeFade.singleChild(
          fadeColor: t.bgElevated,
          child: bistreColumn([
            for (var i = 0; i < filtered.length; i++) ...[
              if (i > 0) const FolioDivider(),
              _buildRow(pinned, filtered[i], i),
            ],
          ]),
        )
      : ScrollEdgeFade(
          fadeColor: t.bgElevated,
          child: ListView.separated(
            itemCount: filtered.length,
            separatorBuilder: (_, _) => const FolioDivider(),
            itemBuilder: (_, i) => _buildRow(pinned, filtered[i], i),
          ),
        );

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
        final pinned = widget.controller.threadStore.pinnedNodes;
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
          visible: widget.visible,
          onExitComplete: widget.onExitComplete,
          recessedHeader: true,
          showDivider: true,
          debugLabel: 'pinned_replies',
          maxWidth: (media.width * 0.92).clamp(280.0, 820.0),
          maxHeight: media.height * 0.78,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          child: pinned.isEmpty
              ? DecoratedBox(
                  key: const Key('pinned_replies_empty_state'),
                  decoration: folioRecessedWellDecoration(
                    t,
                    radius: BistreRadius.card,
                    fill: t.reducedEffects
                        ? t.bgSurface
                        : t.recessedSurfaceOn(
                            t.bgElevated,
                            lightDepth: 0.035,
                            darkDepth: 0.24,
                          ),
                    borderColor: folioBorderColor(t),
                  ),
                  child: SingleChildScrollView(
                    padding: BistreSpacing.xy(20, 22),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 10,
                        children: [
                          folioIconPlaque(
                            t,
                            size: 52,
                            accented: true,
                            radius: BistreRadius.card,
                            child: BistreUiIcon.pin.glyph(26, t.accentBrass),
                          ),
                          InkText(
                            l10n.t(L10nKey.chatPinnedEmpty),
                            role: InkTextRole.labelStrong,
                            color: t.inkPrimary,
                            textAlign: TextAlign.center,
                          ),
                          InkText.caption(
                            l10n.t(L10nKey.chatPinnedEmptyHint),
                            color: t.inkMuted,
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : bistreColumn([
                  _buildSearchBar(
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
