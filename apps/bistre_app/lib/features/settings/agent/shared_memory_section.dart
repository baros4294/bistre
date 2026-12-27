import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/fuzzy_search.dart';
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

  final TextEditingController _editCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _addBtnFocus = FocusNode();
  final FocusNode _editFocus = FocusNode();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'memory_search');
  String? _editingId;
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
    setState(() => _editingId = null);
    await widget.controller.memoryCronController.updateMemoryEntry(mem, next);
  }

  Widget _buildHeader(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool showSearch,
  }) => BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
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
        bistrePanel(
          t.bgSurface,
          radius: BistreRadius.control,
          border: _searchFocused
              ? t.accentBrass
              : (t.reducedEffects ? t.borderControl : t.borderHairline),
          padding: BistreSpacing.xy(10, 6),
          child: bistreRow([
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
          ], max: true),
        ),
    ], spacing: 10),
  );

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
      _buildHeader(t, l, showSearch: showSearch),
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
      else
        for (var i = 0; i < visible.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          MemoryLedgerRow(
            entry: visible[i],
            rowPadding: widget.rowPadding,
            isEditing: _editingId == visible[i].id,
            editController: _editCtrl,
            editFocus: _editFocus,
            placeholder: widget.placeholder,
            timestampLabel: formatMemoryTimestamp(
              visible[i].updatedAtMs,
              now: now,
              l10n: l,
              use24Hour: use24Hour,
            ),
            onTogglePin: () => widget.controller.memoryCronController
                .toggleMemoryPinned(visible[i]),
            onBeginEdit: () => _beginEdit(visible[i]),
            onCancelEdit: () => setState(() => _editingId = null),
            onCommitEdit: () => _commitEdit(visible[i]),
            onDelete: () => widget.controller.memoryCronController
                .deleteMemoryEntry(visible[i].id),
          ),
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
