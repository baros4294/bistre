import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart' show EaseDecoration;
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/overlays/context_menu.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../model_picker/model_picker_popover.dart';
import 'branch_navigator_popover.dart';
import 'folio_passage_item.dart' show PassageItem;

typedef PassageActionBtn = Widget? Function(
  BistreUiIcon icon,
  L10nKey key,
  VoidCallback? onPressed, {
  double size,
  bool? active,
  bool? expanded,
  Color? color,
});

/// Shared compact icon button builder for message action bars.
PassageActionBtn passageActionBuilder(BistreLocalizationController l10n) =>
    (icon, key, onPressed, {size = 13, active, expanded, color}) =>
        onPressed == null
        ? null
        : BistreIconButton(
            icon: icon,
            size: size,
            dimension: 28,
            active: active,
            expanded: expanded,
            color: color,
            semanticsLabel: l10n.t(key),
            onPressed: onPressed,
          );

typedef PickerAnchorSlot = ({
  FolioOverlayController ctrl,
  LayerLink link,
  GlobalKey key,
});

/// Inline trigger next to Regenerate that anchors [ModelPickerPopover] to a message.
Widget regenerateWithModelTrigger({
  required FolioController controller,
  required PickerAnchorSlot slot,
  required void Function(String providerId, String modelId) onModelSelected,
}) => anchoredPopoverTrigger(
  targetKey: slot.key,
  controller: slot.ctrl,
  link: slot.link,
  reduceMotionOverride: controller.reduceMotionOverride,
  overlayBuilder: (_) => ModelPickerPopover(
    controller: controller,
    link: slot.link,
    anchorKey: slot.key,
    onDismiss: slot.ctrl.hide,
    onModelSelected: onModelSelected,
  ),
  builder: (context, open) => BistreIconButton(
    icon: BistreUiIcon.chevronDown,
    size: 12,
    dimension: 28,
    active: open,
    expanded: open,
    semanticsLabel: BistreLocalizations.of(context)
        .t(L10nKey.chatActionRegenerateWithModel),
    onPressed: slot.ctrl.toggle,
  ),
);

/// Compact inline branch switcher (`< 1 / 2 v > | [branchTree]`) with
/// architectural hairline-ruled capsule, discoverable fork navigator popover
/// trigger, keyboard arrow navigation, and side-by-side compare toggle.
Widget buildPassageBranchPager(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required int index,
  required int total,
  required ValueChanged<int> onDelta,
  bool comparing = false,
  bool navigatorOpen = false,
  bool reduceMotionOverride = false,
  VoidCallback? onOpenNavigator,
  VoidCallback? onToggleCompare,
}) {
  final hc = theme.reducedEffects;
  final active = comparing || navigatorOpen;
  final hairline = hc ? theme.borderControl : theme.borderHairline;
  final accentInk = hc ? theme.borderControl : theme.accentBrass;
  final fill = active
      ? (hc
            ? theme.bgSurface
            : BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.10),
                theme.bgSurface,
              ))
      : (hc
            ? theme.bgSurface
            : theme.recessedSurfaceOn(
                theme.bgCanvas,
                lightDepth: 0.03,
                darkDepth: 0.22,
              ));
  final borderColor = active
      ? (hc
            ? theme.borderControl
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.44 : 0.34))
      : hairline;
  final indicatorLabel = l10n.t(L10nKey.chatBranchIndicator, {
    'current': index + 1,
    'total': total,
  });
  final counterText = Directionality(
    textDirection: TextDirection.ltr,
    child: BistreSpacing.sym(4).pad(
      bistreRow([
        InkText.caption(
          indicatorLabel,
          color: active ? accentInk : theme.inkPrimary,
          fontWeight: active ? FontWeight.w600 : FontWeight.w500,
          singleLine: true,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
        ),
        if (onOpenNavigator != null)
          VSyncDisclosureChevron(
            open: navigatorOpen,
            vertical: true,
            size: 10,
            color: active ? accentInk : theme.inkMuted,
            reduceMotionOverride: reduceMotionOverride,
          ),
      ], spacing: 3),
    ),
  );
  final Widget counterWidget = onOpenNavigator == null
      ? counterText
      : AdaptiveTapTarget(
          compact: true,
          child: BistreInteractive(
            key: const ValueKey<String>('passage_branch_counter'),
            semanticsLabel:
                '$indicatorLabel, ${l10n.t(L10nKey.chatBranchCompare)}',
            expanded: navigatorOpen,
            onTap: onOpenNavigator,
            builder: (_, hovered, focused) => DecoratedBox(
              decoration: BoxDecoration(
                color: hovered || focused || navigatorOpen
                    ? theme.hoverTint
                    : null,
                borderRadius: BistreRadius.tiny,
              ),
              child: counterText,
            ),
          ),
        );
  final canPrev = index > 0;
  final canNext = index + 1 < total;
  return Builder(
    builder: (context) {
      final isRtl = Directionality.of(context) == TextDirection.rtl;
      return CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            if (isRtl ? canNext : canPrev) onDelta(isRtl ? 1 : -1);
          },
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            if (isRtl ? canPrev : canNext) onDelta(isRtl ? -1 : 1);
          },
        },
        child: EaseDecoration(
          key: const ValueKey<String>('passage_branch_pager'),
          decoration: BoxDecoration(
            color: fill,
            border: Border.all(color: borderColor),
            borderRadius: BistreRadius.chip,
          ),
          child: BistreSpacing.xy(2, 1).pad(
            bistreRow([
              AdaptiveTapTarget(
                compact: true,
                child: BistreIconButton(
                  icon: BistreUiIcon.chevronStart,
                  size: 12,
                  dimension: 24,
                  semanticsLabel: l10n.t(L10nKey.chatBranchPrev),
                  onPressed: canPrev ? () => onDelta(-1) : null,
                ),
              ),
              counterWidget,
              AdaptiveTapTarget(
                compact: true,
                child: BistreIconButton(
                  icon: BistreUiIcon.chevronEnd,
                  size: 12,
                  dimension: 24,
                  semanticsLabel: l10n.t(L10nKey.chatBranchNext),
                  onPressed: canNext ? () => onDelta(1) : null,
                ),
              ),
              if (onToggleCompare != null) ...[
                BistreSpacing.sym(2).pad(
                  ColoredBox(
                    color: hairline,
                    child: const SizedBox(width: 1, height: 14),
                  ),
                ),
                AdaptiveTapTarget(
                  compact: true,
                  child: BistreIconButton(
                    icon: BistreUiIcon.branchTree,
                    size: 12,
                    dimension: 24,
                    active: comparing,
                    toggled: comparing,
                    color: comparing ? accentInk : theme.inkSecondary,
                    semanticsLabel: l10n.t(
                      comparing
                          ? L10nKey.chatBranchCompareClose
                          : L10nKey.chatBranchCompare,
                    ),
                    onPressed: onToggleCompare,
                  ),
                ),
              ],
            ]),
          ),
        ),
      );
    },
  );
}

/// Anchors [BranchNavigatorPopover] to [buildPassageBranchPager]'s counter trigger.
Widget buildPassageBranchNavigatorPager({
  required FolioController controller,
  required PickerAnchorSlot slot,
  required BranchSlotInfo branch,
  required ValueChanged<int> onDelta,
  required ValueChanged<int> onSelectIndex,
  required bool comparing,
  required bool reduceMotionOverride,
  VoidCallback? onToggleCompare,
}) => anchoredPopoverTrigger(
  targetKey: slot.key,
  controller: slot.ctrl,
  link: slot.link,
  reduceMotionOverride: reduceMotionOverride,
  overlayBuilder: (ctx) => ListenableBuilder(
    listenable: controller.threadStore,
    builder: (_, _) {
      final nodes = controller.siblingNodesFor(branch.parentKey);
      final comparedIdx = controller.compareSiblingIndexFor(branch.parentKey);
      final summaries = <BranchSiblingSummary>[
        for (var i = 0; i < nodes.length; i++)
          BranchSiblingSummary(
            id: nodes[i].id,
            index: i,
            total: nodes.length,
            role: nodes[i].role,
            modelId: nodes[i].usageMeta?.modelId ?? '',
            preview: nodes[i].content,
            createdAtMs: nodes[i].createdAtMs,
            descendantCount: controller.descendantCountFor(nodes[i].id),
            tokenCount:
                (nodes[i].usageMeta?.inputTokens ?? 0) +
                (nodes[i].usageMeta?.outputTokens ?? 0),
            wordCount: 0,
            isActive: i == branch.index,
            isCompared: i == comparedIdx,
          ),
      ];
      return BranchNavigatorPopover(
        link: slot.link,
        anchorContext: slot.key.currentContext ?? ctx,
        siblings: summaries,
        activeIndex: branch.index,
        reduceMotionOverride: reduceMotionOverride,
        onSelectBranch: onSelectIndex,
        onCompareWith: (idx) {
          controller.setCompareBranchIndex(branch.parentKey, idx);
        },
        onDismiss: slot.ctrl.hide,
      );
    },
  ),
  builder: (ctx, open) => buildPassageBranchPager(
    BistreTheme.of(ctx),
    BistreLocalizations.of(ctx),
    index: branch.index,
    total: branch.total,
    onDelta: onDelta,
    comparing: comparing,
    navigatorOpen: open,
    reduceMotionOverride: reduceMotionOverride,
    onOpenNavigator: slot.ctrl.toggle,
    onToggleCompare: onToggleCompare,
  ),
);

/// Builds the right-click / long-press context menu entries for a [PassageItem].
List<ContextMenuEntry> buildPassageMenuEntries({
  required PassageItem w,
  required BistreLocalizationController l10n,
  required VoidCallback onStartEdit,
  VoidCallback? onRegenerateWithModel,
}) {
  final isAst = w.node.role == 'assistant';
  final out = <ContextMenuEntry>[];
  var startGroup = false;
  void nextGroup() => startGroup = out.isNotEmpty;
  void add(
    L10nKey key,
    BistreUiIcon icon,
    VoidCallback? onSelected, {
    bool destructive = false,
  }) {
    if (onSelected == null) return;
    out.add(
      ContextMenuEntry(
        label: l10n.t(key),
        icon: icon,
        onSelected: onSelected,
        destructive: destructive,
        dividerBefore: startGroup,
      ),
    );
    startGroup = false;
  }

  if (isAst) add(L10nKey.chatActionReply, BistreUiIcon.reply, w.onReply);
  if (!isAst && w.onEditResend != null) {
    add(L10nKey.chatActionEdit, BistreUiIcon.edit, onStartEdit);
  }
  if (isAst && w.onEditReply != null) {
    add(L10nKey.chatActionEditReply, BistreUiIcon.edit, onStartEdit);
  }
  add(
    w.isExcluded
        ? L10nKey.chatActionIncludeContext
        : L10nKey.chatActionExcludeContext,
    w.isExcluded ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
    w.onToggleExcluded,
  );

  nextGroup();
  add(L10nKey.chatActionCopy, BistreUiIcon.copy, w.onCopy);
  add(L10nKey.chatActionCopyPlain, BistreUiIcon.document, w.onCopyPlain);
  add(L10nKey.chatActionRegenerate, BistreUiIcon.refresh, w.onRegenerate);
  if (isAst) {
    add(
      L10nKey.chatActionRegenerateWithModel,
      BistreUiIcon.server,
      onRegenerateWithModel,
    );
  }
  add(L10nKey.chatActionTranslate, BistreUiIcon.globe, w.onTranslate);

  nextGroup();
  add(
    w.isPinnedReply ? L10nKey.chatUnpinReply : L10nKey.chatPinReply,
    w.isPinnedReply ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
    w.onTogglePinReply,
  );
  if (isAst) {
    add(L10nKey.chatActionSaveSkill, BistreUiIcon.bookOpen, w.onSaveAsSkill);
  }
  add(L10nKey.chatActionBranchNewChat, BistreUiIcon.newChat, w.onBranchNewChat);
  add(L10nKey.chatTurnDetails, BistreUiIcon.info, w.onInspectTurnDetails);
  add(
    L10nKey.chatPinContextStart,
    BistreUiIcon.branchTree,
    w.onToggleContextPin,
  );
  add(
    L10nKey.chatActionDelete,
    BistreUiIcon.trash,
    w.onDelete,
    destructive: true,
  );
  return out;
}

/// Top of a partly loaded chat: loads the page before the first message shown, then keeps
/// that message in view so the reader does not lose their place.
class EarlierMessagesButton extends StatefulWidget {
  const EarlierMessagesButton({super.key, required this.controller});

  final FolioController controller;

  @override
  State<EarlierMessagesButton> createState() => _EarlierMessagesButtonState();
}

class _EarlierMessagesButtonState extends State<EarlierMessagesButton> {
  bool _loading = false;

  Future<void> _load() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final anchor = widget.controller.visibleBranchNodes.firstOrNull?.id;
      if (!await widget.controller.loadEarlierNodes() || anchor == null) return;
      widget.controller.revealRequest
        ..value = null
        ..value = anchor;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      BistreSpacing.xy(0, BistreSpacing.s12).pad(
        bistreRow(
          [
            const FolioDivider().exp,
            EngravedButton(
              label: BistreLocalizations.of(context)
                  .t(L10nKey.chatShowEarlierMessages),
              icon: BistreUiIcon.chevronUp,
              compact: true,
              onPressed: _loading ? null : () => unawaited(_load()),
            ),
            const FolioDivider().exp,
          ],
          spacing: BistreSpacing.s12,
          max: true,
        ),
      );
}

final _nullSpeakingNode = ValueNotifier<String?>(null);

/// Read-aloud speak/stop button scoped to [listenable] so TTS toggles never
/// rebuild the surrounding [PassageItem].
Widget buildPassageSpeakButton(
  String nodeId,
  bool isSpeaking,
  ValueNotifier<String?>? listenable,
  VoidCallback onSpeak,
) => ValueListenableBuilder<String?>(
  valueListenable: listenable ?? _nullSpeakingNode,
  builder: (context, id, _) {
    final s = listenable != null ? id == nodeId : isSpeaking;
    final theme = BistreTheme.of(context);
    final activeColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return AdaptiveTapTarget(
      child: BistreIconButton(
        icon: s ? BistreUiIcon.stop : BistreUiIcon.volume,
        size: 14,
        dimension: 28,
        active: s,
        color: s ? activeColor : null,
        semanticsLabel: BistreLocalizations.of(context)
            .t(s ? L10nKey.chatActionStop : L10nKey.chatActionListen),
        onPressed: onSpeak,
      ),
    );
  },
);
