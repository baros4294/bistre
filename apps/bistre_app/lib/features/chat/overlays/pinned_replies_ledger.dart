import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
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
  bool _searchFocused = false;
  String _query = '';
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
        return <String>[n.content, role];
      },
    );
  }

  void _clearSearch() {
    _queryCtrl.clear();
    setState(() => _query = '');
  }

  Widget _buildSearchBar(
    BistreThemeData t,
    BistreLocalizationController l10n,
    int shown,
    int total,
  ) {
    final fill = _searchFocused || t.reducedEffects
        ? t.bgElevated
        : t.recessedSurfaceOn(t.bgElevated, lightDepth: 0.045);
    final border = _searchFocused
        ? t.accentBrass
        : (t.reducedEffects ? t.borderControl : t.borderHairline);
    return EaseDecoration(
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
          if (_query.trim().isNotEmpty) ...[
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
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final pinned = widget.controller.pinnedNodes;
        _syncIndex(pinned, l10n);
        final q = _query.trim();
        final filtered = q.isEmpty ? pinned : _index.search(q);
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
                            use24Hour: use24Hour,
                            reduceMotionOverride:
                                widget.controller.reduceMotionOverride,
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
    required this.use24Hour,
    required this.reduceMotionOverride,
    required this.onJump,
    required this.onCopy,
    required this.onUnpin,
  });

  final EngineNode node;
  final int indexNumber;
  final bool use24Hour;
  final bool reduceMotionOverride;
  final VoidCallback onJump, onCopy, onUnpin;

  @override
  State<_PinnedLedgerRow> createState() => _PinnedLedgerRowState();
}

class _PinnedLedgerRowState extends State<_PinnedLedgerRow> {
  static const double _kRailWidth = 2.0;
  static const double _kRailStartInset = 12.0;

  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final node = widget.node;
    final excerpt = node.content.trim();
    final isExpandable = excerpt.length > 140 || excerpt.contains('\n');
    final role = l10n.t(
      node.role == 'user' ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
    );
    final stamp = node.createdAtMs > 0
        ? l10n.formatIsoDateTime(
            DateTime.fromMillisecondsSinceEpoch(node.createdAtMs),
            use24Hour: widget.use24Hour,
          )
        : '';
    final idxLabel = widget.indexNumber.toString().padLeft(2, '0');
    final touch = isTouchPlatform || isPhoneWidth(context);
    final btnDim = touch ? 36.0 : 28.0;

    return BistreActionRow(
      builder: (_, hov, hasFocusWithin) {
        final active = hov || hasFocusWithin;
        final showActions = active || touch || t.reducedEffects;
        final iconTint = active ? t.inkSecondary : t.inkMuted;
        final railColor = active
            ? (t.reducedEffects ? t.borderControl : t.accentBrass)
            : null;
        return Stack(
          children: [
            EaseDecoration(
              decoration: BoxDecoration(
                color: active ? t.hoverTint : t.hoverTint.withValues(alpha: 0),
                borderRadius: BistreRadius.chip,
              ),
              child: BistreSpacing.xy(6, touch ? 12 : 10).pad(
                BistreSpacing.only(s: _kRailStartInset).pad(
                  bistreColumn([
                    bistreRow(
                      [
                        BistreInteractive(
                          key: ValueKey<String>('pinned_row_${node.id}'),
                          onTap: widget.onJump,
                          semanticsLabel: '$role, $stamp, $excerpt',
                          focusBorderRadius: BistreRadius.r6,
                          builder: (_, _, _) => bistreColumn(
                            [
                              bistreWrap(
                                [
                                  Directionality(
                                    textDirection: TextDirection.ltr,
                                    child: InkText.caption(
                                      idxLabel,
                                      color: t.inkMuted,
                                      tabularFigures: true,
                                    ),
                                  ),
                                  InkText.label(
                                    role,
                                    color: t.accentBrass,
                                    singleLine: true,
                                  ),
                                  if (stamp.isNotEmpty)
                                    Directionality(
                                      textDirection: TextDirection.ltr,
                                      child: InkText.caption(
                                        stamp,
                                        key: ValueKey<String>(
                                          'pinned_ts_${node.id}',
                                        ),
                                        color: t.inkMuted,
                                        tabularFigures: true,
                                        textDirection: TextDirection.ltr,
                                      ),
                                    ),
                                ],
                                spacing: BistreSpacing.s8,
                                center: true,
                              ),
                              if (!_expanded)
                                OwnDirection(
                                  text: excerpt,
                                  child: InkText.compact(
                                    excerpt,
                                    color: t.inkPrimary,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                            spacing: 4,
                            start: true,
                          ),
                        ).exp,
                        RestAccessibleActions(
                          visible: showActions,
                          collapseWhenHidden: false,
                          child: bistreRow([
                            if (isExpandable)
                              AdaptiveTapTarget(
                                child: BistreInteractive(
                                  key: ValueKey<String>(
                                    'pinned_expand_${node.id}',
                                  ),
                                  expanded: _expanded,
                                  semanticsLabel: role,
                                  onTap: () =>
                                      setState(() => _expanded = !_expanded),
                                  builder: (_, h, _) => SizedBox.square(
                                    dimension: btnDim,
                                    child: VSyncDisclosureChevron(
                                      open: _expanded,
                                      vertical: true,
                                      size: 13,
                                      color: h ? t.inkPrimary : iconTint,
                                      reduceMotionOverride:
                                          widget.reduceMotionOverride,
                                    ).centered,
                                  ),
                                ),
                              ),
                            BistreCopyIconButton(
                              key: ValueKey<String>('pinned_copy_${node.id}'),
                              onCopy: widget.onCopy,
                              size: 13,
                              dimension: btnDim,
                              color: iconTint,
                              semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                              copiedSemanticsLabel: l10n.t(
                                L10nKey.chatActionCopied,
                              ),
                            ),
                            BistreIconButton(
                              key: ValueKey<String>('pinned_unpin_${node.id}'),
                              icon: BistreUiIcon.pinFilled,
                              size: 13,
                              dimension: btnDim,
                              color: iconTint,
                              semanticsLabel: l10n.t(L10nKey.chatUnpinReply),
                              tooltip: l10n.t(L10nKey.chatUnpinReply),
                              onPressed: widget.onUnpin,
                            ),
                            BistreIconButton(
                              key: ValueKey<String>('pinned_jump_${node.id}'),
                              icon: BistreUiIcon.chevronEnd,
                              size: 13,
                              dimension: btnDim,
                              color: active ? t.accentBrass : iconTint,
                              semanticsLabel: l10n.t(L10nKey.chatPinnedShow),
                              tooltip: l10n.t(L10nKey.chatPinnedShow),
                              onPressed: widget.onJump,
                            ),
                          ], spacing: 2),
                        ),
                      ],
                      spacing: BistreSpacing.s8,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      max: true,
                    ),
                    if (isExpandable)
                      DisclosureReveal(
                        open: _expanded,
                        reduceMotionOverride: widget.reduceMotionOverride,
                        child: BistreSpacing.only(t: 6).pad(
                          OwnDirection(
                            text: excerpt,
                            child: InkText.compact(
                              excerpt,
                              color: t.inkPrimary,
                            ),
                          ),
                        ),
                      ),
                  ]),
                ),
              ),
            ),
            if (railColor != null)
              PositionedDirectional(
                key: ValueKey<String>('pinned_rail_${node.id}'),
                start: 0,
                top: 6,
                bottom: 6,
                width: _kRailWidth,
                child: ColoredBox(color: railColor),
              ),
          ],
        );
      },
    );
  }
}
