import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Hairline-separated pinned passage row for [PinnedRepliesModal] (zero left bar).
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
        return EaseDecoration(
          decoration: BoxDecoration(
            color: widget.selected
                ? t.activeSelectionFill(t.bgElevated)
                : (active ? t.hoverTint : t.hoverTint.withValues(alpha: 0)),
            borderRadius: BistreRadius.chip,
          ),
          child: BistreSpacing.xy(10, touch ? 12 : 10).pad(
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
                bistreRow([
                  trigger.exp,
                  RestAccessibleActions(
                    visible: showActions,
                    child: BistreSpacing.only(s: BistreSpacing.s8).pad(actions),
                  ),
                ], max: true),
              if (isExpandable)
                DisclosureReveal(
                  open: _expanded,
                  reduceMotionOverride: widget.reduceMotionOverride,
                  child: BistreSpacing.only(t: 6).pad(
                    OwnDirection(
                      text: excerpt,
                      child: InkText.compact(excerpt, color: t.inkPrimary),
                    ),
                  ),
                ),
            ]),
          ),
        );
      },
    );
  }
}
