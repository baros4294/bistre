import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/content_direction.dart';

/// Editorial hairline-separated ledger listing all pinned messages in the
/// active conversation with fuzzy filtering, system-aware ISO timestamps,
/// instant jump-to-message, and inline copy confirmation micro-motion.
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
  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  String _query = '';
  int _indexedSig = 0;
  FuzzySearchIndex<EngineNode>? _pinnedIndex;

  @override
  void dispose() {
    _queryCtrl.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  List<EngineNode> _filterNodes(
    List<EngineNode> pinned,
    BistreLocalizationController l10n,
  ) {
    final q = _query.trim();
    if (q.isEmpty) return pinned;
    final sig = Object.hash(
      pinned.length,
      pinned.isEmpty ? '' : pinned.first.id,
      pinned.isEmpty ? '' : pinned.last.id,
      l10n.t(L10nKey.shellRoleUser),
    );
    if (_pinnedIndex == null || _indexedSig != sig) {
      _indexedSig = sig;
      _pinnedIndex = FuzzySearchIndex<EngineNode>(
        pinned,
        fieldsOf: (n) => <String>[
          n.content,
          l10n.t(
            n.role == 'user'
                ? L10nKey.shellRoleUser
                : L10nKey.shellRoleAssistant,
          ),
        ],
      );
    }
    return _pinnedIndex!.search(q);
  }

  Widget _buildSearchBar(
    BistreThemeData t,
    BistreLocalizationController l10n,
    int shown,
    int total,
  ) => bistreRow(
    [
      QuillInput(
        key: const ValueKey<String>('pinned_ledger_search'),
        controller: _queryCtrl,
        focusNode: _queryFocus,
        inset: true,
        placeholder: l10n.t(L10nKey.chatNavFilterPlaceholder),
        semanticsLabel: l10n.t(L10nKey.chatNavFilterPlaceholder),
        leading: BistreUiIcon.search.glyph(14, t.inkMuted),
        trailing: _query.isEmpty
            ? null
            : AdaptiveTapTarget(
                compact: true,
                child: BistreIconButton(
                  icon: BistreUiIcon.close,
                  size: 12,
                  dimension: 26,
                  semanticsLabel: l10n.t(L10nKey.shellClose),
                  onPressed: () {
                    _queryCtrl.clear();
                    setState(() => _query = '');
                  },
                ),
              ),
        onChanged: (v) => setState(() => _query = v),
        onSubmitted: () {},
      ).exp,
      if (_query.trim().isNotEmpty)
        InkText.caption(
          '$shown/$total',
          color: t.inkMuted,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
        ),
    ],
    spacing: BistreSpacing.s8,
    max: true,
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final pinned = widget.controller.pinnedNodes;
        final filtered = _filterNodes(pinned, l10n);
        return BistreModalDialog(
          key: const ValueKey<String>('pinned_replies_modal'),
          icon: BistreUiIcon.pin,
          title: l10n.t(L10nKey.chatPinnedTitle, {'count': pinned.length}),
          closeLabel: l10n.t(L10nKey.shellClose),
          onClose: widget.onClose,
          showDivider: true,
          debugLabel: 'pinned_replies',
          maxWidth: (media.width * 0.92).clamp(280.0, 560.0),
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
                  _buildSearchBar(t, l10n, filtered.length, pinned.length),
                  const FolioDivider(),
                  if (filtered.isEmpty)
                    FolioEmptyState.compact(
                      key: const Key('pinned_ledger_no_matches'),
                      icon: BistreUiIcon.search,
                      title: l10n.t(L10nKey.commonNoMatches),
                      actionLabel: l10n.t(L10nKey.settingsClearSearch),
                      actionKey: const Key('pinned_ledger_clear_search'),
                      onAction: () {
                        _queryCtrl.clear();
                        setState(() => _query = '');
                      },
                      announce: true,
                      padding: BistreSpacing.xy(BistreSpacing.s12, 16),
                    )
                  else
                    ScrollEdgeFade(
                      fadeColor: t.bgElevated,
                      child: ListView.separated(
                        shrinkWrap: filtered.length <= 6,
                        itemCount: filtered.length,
                        separatorBuilder: (_, _) => const FolioDivider(),
                        itemBuilder: (_, i) {
                          final node = filtered[i];
                          final originalIdx = pinned.indexOf(node) + 1;
                          return _PinnedLedgerRow(
                            key: ValueKey<String>('pinned_item_${node.id}'),
                            node: node,
                            indexNumber: originalIdx > 0 ? originalIdx : i + 1,
                            onJump: () {
                              widget.onClose();
                              unawaited(
                                widget.controller.revealNode(
                                  node.threadId,
                                  node.id,
                                ),
                              );
                            },
                            onCopy: () => unawaited(
                              widget.controller.copyText(node.content),
                            ),
                            onUnpin: () => unawaited(
                              widget.controller.threadBranchController
                                  .togglePinNode(node.id),
                            ),
                          );
                        },
                      ),
                    ).flexible,
                ], spacing: BistreSpacing.s8),
        );
      },
    );
  }
}

class _PinnedLedgerRow extends StatefulWidget {
  const _PinnedLedgerRow({
    super.key,
    required this.node,
    required this.indexNumber,
    required this.onJump,
    required this.onCopy,
    required this.onUnpin,
  });

  final EngineNode node;
  final int indexNumber;
  final VoidCallback onJump, onCopy, onUnpin;

  @override
  State<_PinnedLedgerRow> createState() => _PinnedLedgerRowState();
}

class _PinnedLedgerRowState extends State<_PinnedLedgerRow> {
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _handleCopy() {
    widget.onCopy();
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final node = widget.node;
    final excerpt = node.content.trim();
    final role = l10n.t(
      node.role == 'user' ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
    );
    final stamp = node.createdAtMs > 0
        ? l10n.formatIsoDateTime(
            DateTime.fromMillisecondsSinceEpoch(node.createdAtMs),
          )
        : '';
    final idxLabel = widget.indexNumber.toString().padLeft(2, '0');
    final touch = isTouchPlatform || isPhoneWidth(context);
    final btnDim = touch ? 36.0 : 28.0;

    return BistreActionRow(
      builder: (_, hov, focused) {
        final active = hov || focused;
        final iconTint = (active || touch || t.reducedEffects)
            ? t.inkSecondary
            : t.inkMuted;
        final railColor = active
            ? (t.reducedEffects ? t.borderControl : t.accentBrass)
            : t.borderHairline;
        return EaseDecoration(
          decoration: BoxDecoration(
            color: active ? t.hoverTint : t.hoverTint.withValues(alpha: 0),
          ),
          child: BistreSpacing.xy(6, touch ? 12 : 10).pad(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: BistreSpacing.s8,
              children: [
                SizedBox(
                  width: 2.5,
                  height: 36,
                  child: EaseDecoration(
                    decoration: BoxDecoration(
                      color: railColor,
                      borderRadius: const BorderRadius.all(
                        Radius.circular(1.5),
                      ),
                    ),
                    child: const SizedBox.shrink(),
                  ),
                ),
                bistreColumn(
                  [
                    bistreRow(
                      [
                        BistreInteractive(
                          key: ValueKey<String>('pinned_row_${node.id}'),
                          onTap: widget.onJump,
                          semanticsLabel: '$role, $stamp, $excerpt',
                          focusBorderRadius: BistreRadius.r6,
                          builder: (_, _, _) => bistreColumn(
                            [
                              bistreRow([
                                InkText.caption(
                                  idxLabel,
                                  color: t.inkMuted,
                                  tabularFigures: true,
                                  textDirection: TextDirection.ltr,
                                ),
                                Flexible(
                                  child: InkText.label(
                                    role,
                                    color: t.accentBrass,
                                    singleLine: true,
                                  ),
                                ),
                                if (!touch && stamp.isNotEmpty)
                                  Flexible(
                                    child: InkText.caption(
                                      stamp,
                                      color: t.inkMuted,
                                      tabularFigures: true,
                                      textDirection: TextDirection.ltr,
                                      singleLine: true,
                                    ),
                                  ),
                              ], spacing: BistreSpacing.s8),
                              if (touch && stamp.isNotEmpty)
                                InkText.caption(
                                  stamp,
                                  color: t.inkMuted,
                                  tabularFigures: true,
                                  textDirection: TextDirection.ltr,
                                  singleLine: true,
                                ),
                            ],
                            spacing: 2,
                            start: true,
                          ),
                        ).exp,
                        bistreRow([
                          AdaptiveTapTarget(
                            compact: true,
                            child: BistreIconButton(
                              key: ValueKey<String>('pinned_copy_${node.id}'),
                              icon: _copied
                                  ? BistreUiIcon.check
                                  : BistreUiIcon.copy,
                              size: 13,
                              dimension: btnDim,
                              color: _copied ? t.statusOk : iconTint,
                              semanticsLabel: l10n.t(
                                _copied
                                    ? L10nKey.chatActionCopied
                                    : L10nKey.chatActionCopy,
                              ),
                              tooltip: l10n.t(
                                _copied
                                    ? L10nKey.chatActionCopied
                                    : L10nKey.chatActionCopy,
                              ),
                              onPressed: _handleCopy,
                            ),
                          ),
                          AdaptiveTapTarget(
                            compact: true,
                            child: BistreIconButton(
                              key: ValueKey<String>('pinned_unpin_${node.id}'),
                              icon: BistreUiIcon.pinFilled,
                              size: 13,
                              dimension: btnDim,
                              color: iconTint,
                              semanticsLabel: l10n.t(L10nKey.chatUnpinReply),
                              tooltip: l10n.t(L10nKey.chatUnpinReply),
                              onPressed: widget.onUnpin,
                            ),
                          ),
                          AdaptiveTapTarget(
                            compact: true,
                            child: BistreIconButton(
                              key: ValueKey<String>('pinned_jump_${node.id}'),
                              icon: BistreUiIcon.chevronEnd,
                              size: 13,
                              dimension: btnDim,
                              color: active ? t.accentBrass : iconTint,
                              semanticsLabel: l10n.t(L10nKey.chatPinnedShow),
                              tooltip: l10n.t(L10nKey.chatPinnedShow),
                              onPressed: widget.onJump,
                            ),
                          ),
                        ], spacing: 2),
                      ],
                      spacing: BistreSpacing.s8,
                      max: true,
                    ),
                    BistreInteractive(
                      onTap: widget.onJump,
                      semanticsLabel: excerpt,
                      focusBorderRadius: BistreRadius.r6,
                      builder: (_, _, _) => OwnDirection(
                        text: excerpt,
                        child: InkText.compact(
                          excerpt,
                          color: t.inkPrimary,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                  spacing: 4,
                  start: true,
                ).exp,
              ],
            ),
          ),
        );
      },
    );
  }
}
