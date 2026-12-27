import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_rows.dart';

/// Shared memory add/edit/pin/delete list used by Settings > Memory.
class SharedMemoryList extends StatefulWidget {
  const SharedMemoryList({
    super.key,
    required this.controller,
    required this.entries,
    this.scope = 'global',
    this.scopeId = 'default',
    required this.placeholder,
    required this.emptyMessage,
    this.inputPadding = const EdgeInsetsDirectional.all(BistreSpacing.s16),
    this.rowPadding = const EdgeInsetsDirectional.symmetric(
      horizontal: BistreSpacing.s16,
      vertical: BistreSpacing.s12,
    ),
    this.withDividers = false,
    this.divideInput = false,
  });

  final FolioController controller;
  final List<EngineMemoryEntry> entries;
  final String scope, scopeId, placeholder, emptyMessage;
  final EdgeInsetsGeometry inputPadding, rowPadding;
  final bool withDividers, divideInput;

  @override
  State<SharedMemoryList> createState() => _SharedMemoryListState();
}

class _SharedMemoryListState extends State<SharedMemoryList> {
  final TextEditingController _addCtrl = TextEditingController();
  final TextEditingController _editCtrl = TextEditingController();
  final FocusNode _addFocus = FocusNode();
  final FocusNode _editFocus = FocusNode();
  String? _editingId;

  @override
  void dispose() {
    _addCtrl.dispose();
    _editCtrl.dispose();
    _addFocus.dispose();
    _editFocus.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final text = _addCtrl.text.trim();
    if (text.isEmpty) return;
    _addCtrl.clear();
    await widget.controller.memoryCronController.addMemoryEntry(
      content: text,
      scope: widget.scope,
      scopeId: widget.scopeId,
    );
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

  Widget _buildCountHeader(BistreThemeData t, BistreLocalizationController l) =>
      BistreSpacing.steb(
        BistreSpacing.s16,
        BistreSpacing.s12,
        BistreSpacing.s16,
        BistreSpacing.s4,
      ).pad(
        InkText.caption(
          l.t(L10nKey.memorySavedCount, {'count': widget.entries.length}),
          key: const Key('memory_saved_count'),
          color: t.inkMuted,
          fontWeight: FontWeight.w600,
          tabularFigures: true,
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
      widget.inputPadding.pad(
        SettingsInputActionBar(
          controller: _addCtrl,
          focusNode: _addFocus,
          placeholder: widget.placeholder,
          actionLabel: l.t(L10nKey.memoryAddAction),
          primaryAction: true,
          submitOnEnter: true,
          responsive: true,
          narrowMaxLines: 3,
          onSubmit: () => unawaited(_add()),
        ),
      ),
      if (widget.divideInput) const FolioDivider(),
      if (widget.entries.isEmpty)
        _buildEmptyState(t, l)
      else ...[
        _buildCountHeader(t, l),
        for (var i = 0; i < widget.entries.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          _buildRow(t, l, widget.entries[i]),
        ],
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
