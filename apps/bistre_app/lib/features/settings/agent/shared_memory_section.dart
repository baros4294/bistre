import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Shared memory add/edit/pin/delete list used by Settings > Agent > Memory.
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
  final TextEditingController _editCtrl = TextEditingController();
  final FocusNode _addBtnFocus = FocusNode();
  final FocusNode _editFocus = FocusNode();
  String? _editingId;

  @override
  void dispose() {
    _editCtrl.dispose();
    _addBtnFocus.dispose();
    _editFocus.dispose();
    super.dispose();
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

  Widget _buildHeader(BistreThemeData t, BistreLocalizationController l) =>
      BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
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
      );

  Widget _buildEmptyState(BistreThemeData t, BistreLocalizationController l) =>
      BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
        Center(
          heightFactor: 1,
          child: Column(
            key: const Key('memory_empty_state'),
            mainAxisSize: MainAxisSize.min,
            children: [
              bistrePanel(
                t.bgSurface,
                radius: BistreRadius.full,
                border: t.borderHairline,
                padding: const EdgeInsetsDirectional.all(10),
                child: const BistreIcon.accent(BistreUiIcon.memory, size: 18),
              ),
              const SizedBox(height: BistreSpacing.s12),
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
    return bistreColumn([
      _buildHeader(t, l),
      if (widget.divideInput || widget.withDividers) const FolioDivider(),
      if (widget.entries.isEmpty)
        _buildEmptyState(t, l)
      else
        for (var i = 0; i < widget.entries.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          _buildRow(t, l, widget.entries[i]),
        ],
    ]);
  }

  Widget _buildRow(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineMemoryEntry mem,
  ) {
    if (_editingId == mem.id) {
      return widget.rowPadding.pad(
        bistreColumn([
          QuillInput(
            controller: _editCtrl,
            focusNode: _editFocus,
            placeholder: widget.placeholder,
            semanticsLabel: l.t(L10nKey.memoryEdit, {'content': mem.content}),
            maxLines: 3,
            compact: true,
            onSubmitted: () => unawaited(_commitEdit(mem)),
          ),
          bistreWrap(
            [
              EngravedButton(
                label: l.t(L10nKey.threadCancel),
                compact: true,
                onPressed: () => setState(() => _editingId = null),
              ),
              EngravedButton(
                label: l.t(L10nKey.threadSave),
                primary: true,
                compact: true,
                onPressed: () => unawaited(_commitEdit(mem)),
              ),
            ],
            spacing: BistreSpacing.s8,
            alignment: WrapAlignment.end,
          ),
        ], spacing: BistreSpacing.s8),
      );
    }
    final pinnedTint = mem.pinned && !t.reducedEffects
        ? BistreHsv.blendOver(
            t.accentBrass.withValues(alpha: t.isDark ? 0.08 : 0.045),
            t.bgElevated,
          )
        : null;
    final rowContent = widget.rowPadding.pad(
      bistreRow([
        if (mem.pinned) ...[
          SizedBox(
            width: 3,
            height: 22,
            child: DecoratedBox(
              decoration: bistreBox(
                color: t.accentBrass,
                radius: BistreRadius.full,
              ),
            ),
          ),
          const SizedBox(width: 10),
        ],
        bistreColumn(
          [
            InkText.compact(mem.content, color: t.inkPrimary),
            if (mem.pinned)
              bistrePanel(
                t.bgSurface,
                radius: BistreRadius.full,
                border: t.borderHairline,
                padding: BistreSpacing.xy(7, 2),
                child: InkText.caption(
                  l.t(L10nKey.memoryPinnedBadge),
                  color: t.accentBrass,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
          spacing: 4,
          start: true,
        ).exp,
        const SizedBox(width: 6),
        BistreIconButton(
          icon: mem.pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
          size: 14,
          dimension: 28,
          color: mem.pinned ? t.accentBrass : t.inkMuted,
          semanticsLabel: l.t(
            mem.pinned ? L10nKey.memoryUnpin : L10nKey.memoryPin,
            {'content': mem.content},
          ),
          onPressed: () => unawaited(
            widget.controller.memoryCronController.toggleMemoryPinned(mem),
          ),
        ),
        BistreIconButton(
          key: ValueKey('memory_edit_${mem.id}'),
          icon: BistreUiIcon.edit,
          size: 14,
          dimension: 28,
          color: t.inkMuted,
          semanticsLabel: l.t(L10nKey.memoryEdit, {'content': mem.content}),
          onPressed: () => _beginEdit(mem),
        ),
        BistreTwoPressConfirmButton.icon(
          key: ValueKey('memory_delete_${mem.id}'),
          semanticsLabel: l.t(L10nKey.memoryDelete, {'content': mem.content}),
          confirmLabel: l.t(L10nKey.memoryDeleteConfirm),
          onConfirmed: () => unawaited(
            widget.controller.memoryCronController.deleteMemoryEntry(mem.id),
          ),
        ),
      ], max: true),
    );
    return pinnedTint == null
        ? rowContent
        : ColoredBox(
            key: ValueKey<String>('memory_pinned_row_${mem.id}'),
            color: pinnedTint,
            child: rowContent,
          );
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
