import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/agent/memory_ledger_facets.dart';
import '../feed/content_direction.dart';

/// Hairline-separated pinned passage row for [PinnedRepliesModal].
class PinnedLedgerRow extends StatefulWidget {
  const PinnedLedgerRow({
    super.key,
    required this.node,
    required this.indexNumber,
    required this.reduceMotionOverride,
    required this.onJump,
    required this.onCopy,
    required this.onUnpin,
    this.selected = false,
    this.onSelect,
  });

  final EngineNode node;
  final int indexNumber;
  final bool reduceMotionOverride, selected;
  final VoidCallback onJump, onCopy, onUnpin;
  final VoidCallback? onSelect;

  @override
  State<PinnedLedgerRow> createState() => _PinnedLedgerRowState();
}

class _PinnedLedgerRowState extends State<PinnedLedgerRow> {
  static const double _kRailWidth = 2.5;
  static const double _kRailStartInset = 12.0;

  bool _expanded = false;

  Widget _buildMetaLine(
    BistreThemeData t,
    String idxLabel,
    String role,
    String stamp,
  ) => bistreWrap(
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
        color: t.reducedEffects ? t.inkPrimary : t.accentBrass,
        singleLine: true,
      ),
      if (stamp.isNotEmpty)
        Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            stamp,
            key: ValueKey<String>('pinned_ts_${widget.node.id}'),
            color: t.inkMuted,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
          ),
        ),
    ],
    spacing: BistreSpacing.s8,
    runSpacing: 2,
    center: true,
  );

  Widget _buildActionBar(
    BistreThemeData t,
    BistreLocalizationController l10n, {
    required bool isExpandable,
    required bool active,
    required Color iconTint,
    required double btnDim,
    required String role,
  }) => bistreRow([
    if (isExpandable)
      AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: ValueKey<String>('pinned_expand_${widget.node.id}'),
          expanded: _expanded,
          semanticsLabel: role,
          onTap: () => setState(() => _expanded = !_expanded),
          builder: (_, h, _) => SizedBox.square(
            dimension: btnDim,
            child: VSyncDisclosureChevron(
              open: _expanded,
              vertical: true,
              size: 13,
              color: h ? t.inkPrimary : iconTint,
              reduceMotionOverride: widget.reduceMotionOverride,
            ).centered,
          ),
        ),
      ),
    AdaptiveTapTarget(
      compact: true,
      child: BistreCopyIconButton(
        key: ValueKey<String>('pinned_copy_${widget.node.id}'),
        onCopy: widget.onCopy,
        size: 13,
        dimension: btnDim,
        color: iconTint,
        semanticsLabel: l10n.t(L10nKey.chatActionCopy),
        copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
      ),
    ),
    AdaptiveTapTarget(
      compact: true,
      child: BistreIconButton(
        key: ValueKey<String>('pinned_unpin_${widget.node.id}'),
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
        key: ValueKey<String>('pinned_jump_${widget.node.id}'),
        icon: BistreUiIcon.chevronEnd,
        size: 13,
        dimension: btnDim,
        color: active ? t.accentBrass : iconTint,
        semanticsLabel: l10n.t(L10nKey.chatPinnedShow),
        tooltip: l10n.t(L10nKey.chatPinnedShow),
        onPressed: widget.onJump,
      ),
    ),
  ], spacing: 2);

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
            use24Hour: l10n.use24HourClock,
          )
        : '';
    final idxLabel = widget.indexNumber.toString().padLeft(2, '0');
    final phone = isPhoneWidth(context);
    final touch = isTouchPlatform || phone;
    final btnDim = touch ? 32.0 : 28.0;

    return BistreActionRow(
      selected: widget.selected,
      builder: (_, hov, hasFocusWithin) {
        final active = hov || hasFocusWithin || widget.selected;
        final showActions = active || touch || t.reducedEffects;
        final iconTint = active ? t.inkSecondary : t.inkMuted;
        final railColor = active
            ? (t.reducedEffects ? t.borderControl : t.accentBrass)
            : null;
        final actions = _buildActionBar(
          t,
          l10n,
          isExpandable: isExpandable,
          active: active,
          iconTint: iconTint,
          btnDim: btnDim,
          role: role,
        );
        final trigger = BistreInteractive(
          key: ValueKey<String>('pinned_row_${node.id}'),
          onTap: widget.onSelect ?? widget.onJump,
          selected: widget.selected,
          semanticsLabel: '$role, $stamp, $excerpt',
          focusBorderRadius: BistreRadius.r6,
          builder: (_, _, _) => bistreColumn(
            [
              _buildMetaLine(t, idxLabel, role, stamp),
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
        );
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
                    if (phone) ...[
                      trigger,
                      BistreSpacing.only(t: 4).pad(
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: actions,
                        ),
                      ),
                    ] else
                      bistreRow(
                        [
                          trigger.exp,
                          RestAccessibleActions(
                            visible: showActions,
                            collapseWhenHidden: false,
                            child: actions,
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

/// Editorial desktop reading pane for the selected pinned reply inside
/// [PinnedRepliesModal], using [FolioSwitchTransition] (`0 ms` under reduced motion).
class PinnedReplyDetailPane extends StatelessWidget {
  const PinnedReplyDetailPane({
    super.key,
    required this.node,
    required this.indexNumber,
    required this.reduceMotionOverride,
    required this.onJump,
    required this.onCopy,
    required this.onUnpin,
  });

  final EngineNode node;
  final int indexNumber;
  final bool reduceMotionOverride;
  final VoidCallback onJump, onCopy, onUnpin;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
    final role = l10n.t(
      node.role == 'user' ? L10nKey.shellRoleUser : L10nKey.shellRoleAssistant,
    );
    final stamp = node.createdAtMs > 0
        ? l10n.formatIsoDateTime(
            DateTime.fromMillisecondsSinceEpoch(node.createdAtMs),
            use24Hour: l10n.use24HourClock,
          )
        : '';
    final idxLabel = indexNumber.toString().padLeft(2, '0');
    final tags = extractLedgerTags(node.content);
    final railColor = t.reducedEffects ? t.borderControl : t.accentBrass;

    return FolioSwitchTransition(
      transitionKey: node.id,
      reduceMotionOverride: reduceMotionOverride,
      child: KeyedSubtree(
        key: const Key('pinned_detail_pane'),
        child: Stack(
          children: [
            BistreSpacing.steb(16, 10, 8, 10).pad(
              bistreColumn(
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
                      InkText(
                        role,
                        role: InkTextRole.sectionEyebrow,
                        color: t.reducedEffects ? t.inkPrimary : t.accentBrass,
                        singleLine: true,
                      ),
                      if (stamp.isNotEmpty)
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: InkText.caption(
                            stamp,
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
                  Expanded(
                    child: SingleChildScrollView(
                      child: OwnDirection(
                        text: node.content.trim(),
                        child: InkText(
                          node.content.trim(),
                          color: t.inkPrimary,
                        ),
                      ),
                    ),
                  ),
                  if (tags.isNotEmpty)
                    bistreWrap(
                      [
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
                    ),
                  const FolioDivider(),
                  bistreWrap(
                    [
                      AdaptiveTapTarget(
                        compact: true,
                        child: EngravedButton(
                          key: const Key('pinned_detail_jump'),
                          label: l10n.t(L10nKey.chatPinnedShow),
                          primary: true,
                          compact: true,
                          icon: BistreUiIcon.chevronEnd,
                          iconColor: t.onAccentWax,
                          onPressed: onJump,
                        ),
                      ),
                      AdaptiveTapTarget(
                        compact: true,
                        child: BistreCopyIconButton(
                          key: const Key('pinned_detail_copy'),
                          onCopy: onCopy,
                          size: 14,
                          dimension: 30,
                          color: t.inkSecondary,
                          semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                          copiedSemanticsLabel: l10n.t(
                            L10nKey.chatActionCopied,
                          ),
                        ),
                      ),
                      AdaptiveTapTarget(
                        compact: true,
                        child: BistreIconButton(
                          key: const Key('pinned_detail_unpin'),
                          icon: BistreUiIcon.pinFilled,
                          size: 14,
                          dimension: 30,
                          color: t.inkSecondary,
                          semanticsLabel: l10n.t(L10nKey.chatUnpinReply),
                          tooltip: l10n.t(L10nKey.chatUnpinReply),
                          onPressed: onUnpin,
                        ),
                      ),
                    ],
                    spacing: BistreSpacing.s8,
                    runSpacing: 4,
                    center: true,
                  ),
                ],
                spacing: BistreSpacing.s12,
                start: true,
              ),
            ),
            PositionedDirectional(
              start: 0,
              top: 8,
              bottom: 8,
              width: 2.5,
              child: ColoredBox(color: railColor),
            ),
          ],
        ),
      ),
    );
  }
}
