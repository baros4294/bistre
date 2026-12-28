import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../shell/controller/folio_controller.dart';
import 'memory_ledger_facets.dart';

/// Editorial master-detail inspector pane for wide desktop memory ledgers.
///
/// Renders the selected [EngineMemoryEntry] with a flush `2.5 px` directional
/// start-edge rubric rail, GPU-composited [FolioSwitchTransition] (`0 ms` snap
/// under reduced motion), borderless inline tabular metadata, and direct CRUD
/// actions without nested boxes or drop-shadow bloat.
class MemoryDetailPane extends StatelessWidget {
  const MemoryDetailPane({
    super.key,
    required this.entry,
    required this.timestampLabel,
    required this.reduceMotionOverride,
    required this.onCopy,
    required this.onTogglePin,
    required this.onBeginEdit,
    required this.onDelete,
  });

  final EngineMemoryEntry entry;
  final String? timestampLabel;
  final bool reduceMotionOverride;
  final VoidCallback onCopy;
  final Future<void> Function() onTogglePin;
  final VoidCallback onBeginEdit;
  final Future<void> Function() onDelete;

  static const double _kRailWidth = 2.5;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final tags = extractLedgerTags(entry.content, key: entry.key);
    final keyLabel = displayMemoryKey(entry.key);
    final railColor = t.reducedEffects
        ? t.borderControl
        : (entry.pinned ? t.accentBrass : t.borderHairline);

    return FolioSwitchTransition(
      transitionKey: entry.id,
      reduceMotionOverride: reduceMotionOverride,
      child: KeyedSubtree(
        key: const Key('memory_detail_pane'),
        child: Stack(
          children: [
            BistreSpacing.steb(16, 12, 12, 14).pad(
              bistreColumn(
                [
                  bistreWrap(
                    [
                      if (entry.pinned)
                        InkText(
                          l.t(L10nKey.memoryPinnedBadge),
                          role: InkTextRole.sectionEyebrow,
                          color: t.reducedEffects
                              ? t.inkPrimary
                              : t.accentBrass,
                          singleLine: true,
                        ),
                      if (entry.scope.trim().isNotEmpty)
                        InkText(
                          entry.scope.trim().toUpperCase(),
                          role: InkTextRole.sectionEyebrow,
                          color: t.inkMuted,
                          singleLine: true,
                        ),
                      if (timestampLabel != null && timestampLabel!.isNotEmpty)
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: InkText.caption(
                            timestampLabel!,
                            key: const Key('memory_detail_timestamp'),
                            color: t.inkMuted,
                            tabularFigures: true,
                            textDirection: TextDirection.ltr,
                          ),
                        ),
                    ],
                    spacing: BistreSpacing.s8,
                    runSpacing: 4,
                    center: true,
                  ),
                  OwnDirection(
                    text: entry.content,
                    child: InkText(entry.content, color: t.inkPrimary),
                  ),
                  if (keyLabel != null || tags.isNotEmpty) ...[
                    const FolioDivider(),
                    bistreWrap(
                      [
                        if (keyLabel != null)
                          Directionality(
                            textDirection: TextDirection.ltr,
                            child: InkText.caption(
                              keyLabel,
                              color: t.inkSecondary,
                              tabularFigures: true,
                              singleLine: true,
                            ),
                          ),
                        for (final tag in tags)
                          InkText.caption(
                            tag,
                            color: t.inkMuted,
                            tabularFigures: true,
                            singleLine: true,
                          ),
                      ],
                      spacing: BistreSpacing.s8,
                      runSpacing: 4,
                      center: true,
                    ),
                  ],
                  const FolioDivider(),
                  bistreWrap(
                    [
                      AdaptiveTapTarget(
                        compact: true,
                        child: BistreCopyIconButton(
                          key: const Key('memory_detail_copy'),
                          onCopy: onCopy,
                          size: 14,
                          dimension: 30,
                          color: t.inkSecondary,
                          semanticsLabel: l.t(L10nKey.chatActionCopy),
                          copiedSemanticsLabel: l.t(L10nKey.chatActionCopied),
                        ),
                      ),
                      AdaptiveTapTarget(
                        compact: true,
                        child: BistreIconButton(
                          key: const Key('memory_detail_pin'),
                          icon: entry.pinned
                              ? BistreUiIcon.pinFilled
                              : BistreUiIcon.pin,
                          size: 14,
                          dimension: 30,
                          color: entry.pinned ? t.accentBrass : t.inkSecondary,
                          semanticsLabel: l.t(
                            entry.pinned
                                ? L10nKey.memoryUnpin
                                : L10nKey.memoryPin,
                            {'content': entry.content},
                          ),
                          onPressed: () => unawaited(onTogglePin()),
                        ),
                      ),
                      AdaptiveTapTarget(
                        compact: true,
                        child: BistreIconButton(
                          key: const Key('memory_detail_edit'),
                          icon: BistreUiIcon.edit,
                          size: 14,
                          dimension: 30,
                          color: t.inkSecondary,
                          semanticsLabel: l.t(L10nKey.memoryEdit, {
                            'content': entry.content,
                          }),
                          onPressed: onBeginEdit,
                        ),
                      ),
                      AdaptiveTapTarget(
                        compact: true,
                        child: BistreTwoPressConfirmButton.icon(
                          key: const Key('memory_detail_delete'),
                          dimension: 30,
                          semanticsLabel: l.t(L10nKey.memoryDelete, {
                            'content': entry.content,
                          }),
                          confirmLabel: l.t(L10nKey.memoryDeleteConfirm),
                          onConfirmed: () => unawaited(onDelete()),
                        ),
                      ),
                    ],
                    spacing: 4,
                    runSpacing: 4,
                    center: true,
                  ),
                ],
                spacing: BistreSpacing.s12,
                start: true,
              ),
            ),
            PositionedDirectional(
              key: const Key('memory_detail_rail'),
              start: 0,
              top: 8,
              bottom: 8,
              width: _kRailWidth,
              child: ColoredBox(color: railColor),
            ),
          ],
        ),
      ),
    );
  }
}

/// Editorial modal dialog for creating a new saved memory entry.
class AddMemoryDialog extends StatefulWidget {
  const AddMemoryDialog({
    super.key,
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
  State<AddMemoryDialog> createState() => _AddMemoryDialogState();
}

class _AddMemoryDialogState extends State<AddMemoryDialog> {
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
      recessedHeader: true,
      showDivider: true,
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
        center: true,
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
