import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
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
import 'memory_ledger_row.dart';

export 'memory_ledger_row.dart' show MemoryLedgerRow, formatMemoryTimestamp;

/// Shared memory add/edit/pin/delete editorial ledger used by Settings > Agent > Memory.
///
/// Scales cleanly to unlimited memory entries with instant [FuzzySearchIndex] filtering,
/// directional `PositionedDirectional` start-edge rubric rails, quiet hover/focus row
/// actions, and system-aware 24-hour / ISO date timestamps.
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

  final TextEditingController _editCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _addBtnFocus = FocusNode();
  final FocusNode _editFocus = FocusNode();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'memory_search');
  String? _editingId;
  String? _recentlySavedId;
  Timer? _savedPulseTimer;
  String _query = '';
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
      fieldsOf: (e) => <String>[e.content, e.key, e.scope],
    );
  }

  Future<void> _openAddModal() async {
    await pushBistreModal(
      context,
      (onClose) => _AddMemoryDialog(
        controller: widget.controller,
        scope: widget.scope,
        scopeId: widget.scopeId,
        placeholder: widget.placeholder,
        onClose: onClose,
      ),
    );
    if (mounted) restoreFocusNextFrame(_addBtnFocus);
  }

  void _beginEdit(EngineMemoryEntry mem) {
    setState(() {
      _editingId = mem.id;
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

  Widget _buildHeader(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool showSearch,
    required int visibleCount,
    required int totalCount,
  }) {
    final searchFill = _searchFocused || t.reducedEffects
        ? t.bgElevated
        : t.recessedSurfaceOn(t.bgCanvas, lightDepth: 0.045);
    final searchBorder = _searchFocused
        ? t.accentBrass
        : (t.reducedEffects ? t.borderControl : t.borderHairline);
    final isFiltering = _query.trim().isNotEmpty;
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
              InkText.caption(
                l.t(L10nKey.memorySavedCount, {'count': widget.entries.length}),
                key: const Key('memory_saved_count'),
                color: t.inkMuted,
                fontWeight: FontWeight.w600,
                tabularFigures: true,
              ),
          ],
          spacing: BistreSpacing.s12,
          runSpacing: BistreSpacing.s8,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
        if (showSearch)
          EaseDecoration(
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
          ),
      ], spacing: 10),
    );
  }

  Widget _buildEmptyState(BistreThemeData t, BistreLocalizationController l) =>
      BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
        Center(
          heightFactor: 1,
          child: Column(
            key: const Key('memory_empty_state'),
            mainAxisSize: MainAxisSize.min,
            children: [
              const BistreIcon.accent(BistreUiIcon.memory, size: 20),
              const SizedBox(height: 10),
              InkText.label(widget.emptyMessage, color: t.inkPrimary),
              const SizedBox(height: BistreSpacing.s4),
              InkText.caption(
                l.t(L10nKey.memoryEmptyHint),
                color: t.inkMuted,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );

  Widget _buildRow(
    EngineMemoryEntry entry,
    DateTime now,
    BistreLocalizationController l,
    bool use24Hour,
  ) => MemoryLedgerRow(
    entry: entry,
    rowPadding: widget.rowPadding,
    isEditing: _editingId == entry.id,
    recentlySaved: _recentlySavedId == entry.id,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    editController: _editCtrl,
    editFocus: _editFocus,
    placeholder: widget.placeholder,
    timestampLabel: formatMemoryTimestamp(
      entry.updatedAtMs,
      now: now,
      l10n: l,
      use24Hour: use24Hour,
    ),
    onCopy: () => unawaited(widget.controller.copyText(entry.content)),
    onTogglePin: () =>
        widget.controller.memoryCronController.toggleMemoryPinned(entry),
    onBeginEdit: () => _beginEdit(entry),
    onCancelEdit: () => setState(() => _editingId = null),
    onCommitEdit: () => _commitEdit(entry),
    onDelete: () =>
        widget.controller.memoryCronController.deleteMemoryEntry(entry.id),
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
    final now = widget.controller.now();
    final showSearch =
        _ordered.length >= _kSearchThreshold || _query.isNotEmpty;
    final trimmed = _query.trim();
    final visible = trimmed.isEmpty ? _ordered : _index.search(trimmed);

    return bistreColumn([
      _buildHeader(
        t,
        l,
        showSearch: showSearch,
        visibleCount: visible.length,
        totalCount: _ordered.length,
      ),
      if (widget.divideInput || widget.withDividers) const FolioDivider(),
      if (_ordered.isEmpty)
        _buildEmptyState(t, l)
      else if (visible.isEmpty)
        BistreSpacing.xy(BistreSpacing.s16, 20).pad(
          Center(
            child: InkText.caption(
              l.t(L10nKey.commonNoMatches),
              key: const Key('memory_search_empty'),
              color: t.inkMuted,
            ),
          ),
        )
      else if (visible.length > _kVirtualizeThreshold)
        SizedBox(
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
              itemBuilder: (_, i) => _buildRow(visible[i], now, l, use24Hour),
            ),
          ),
        )
      else
        for (var i = 0; i < visible.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          _buildRow(visible[i], now, l, use24Hour),
        ],
    ]);
  }
}

class _AddMemoryDialog extends StatefulWidget {
  const _AddMemoryDialog({
    required this.controller,
    required this.scope,
    required this.scopeId,
    required this.placeholder,
    required this.onClose,
  });

  final FolioController controller;
  final String scope, scopeId, placeholder;
  final VoidCallback onClose;

  @override
  State<_AddMemoryDialog> createState() => _AddMemoryDialogState();
}

class _AddMemoryDialogState extends State<_AddMemoryDialog> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _emptyError = false;

  @override
  void initState() {
    super.initState();
    restoreFocusNextFrame(_focus);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() => _emptyError = true);
      _focus.requestFocus();
      return;
    }
    await widget.controller.memoryCronController.addMemoryEntry(
      content: text,
      scope: widget.scope,
      scopeId: widget.scopeId,
    );
    if (mounted) widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final l = BistreLocalizations.of(context);
    return BistreModalDialog(
      title: l.t(L10nKey.memoryAddAction),
      icon: BistreUiIcon.memory,
      closeLabel: l.t(L10nKey.threadCancel),
      onClose: widget.onClose,
      maxWidth: 480,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'add_memory',
      footer: bistreWrap(
        [
          EngravedButton(
            label: l.t(L10nKey.threadCancel),
            compact: true,
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const Key('memory_add_submit_btn'),
            label: l.t(L10nKey.memoryAddAction),
            primary: true,
            compact: true,
            onPressed: () => unawaited(_submit()),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
      ),
      child: QuillInput(
        key: const Key('memory_modal_input'),
        controller: _ctrl,
        focusNode: _focus,
        placeholder: widget.placeholder,
        semanticsLabel: l.t(L10nKey.memoryAddAction),
        errorText: _emptyError ? widget.placeholder : null,
        minLines: 2,
        inset: true,
        onChanged: (_) =>
            _emptyError ? setState(() => _emptyError = false) : null,
        onSubmitted: () => unawaited(_submit()),
      ),
    );
  }
}
