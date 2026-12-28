import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_interactive.dart';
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

/// Compact inline branch switcher (`< 1 / 2 >`) with optional fork navigator
/// popover trigger and side-by-side compare toggle.
Widget buildPassageBranchPager(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required int index,
  required int total,
  required ValueChanged<int> onDelta,
  bool comparing = false,
  bool navigatorOpen = false,
  VoidCallback? onOpenNavigator,
  VoidCallback? onToggleCompare,
}) {
  final hc = theme.reducedEffects;
  final active = comparing || navigatorOpen;
  final hairline = hc ? theme.borderControl : theme.borderHairline;
  final accentInk = hc ? theme.borderControl : theme.accentBrass;
  final borderColor = active
      ? (hc
            ? theme.borderControl
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.42 : 0.30))
      : const Color(0x00000000);
  final indicatorLabel = l10n.t(L10nKey.chatBranchIndicator, {
    'current': index + 1,
    'total': total,
  });
  final counterText = Directionality(
    textDirection: TextDirection.ltr,
    child: BistreSpacing.sym(4).pad(
      InkText.caption(
        indicatorLabel,
        color: active ? accentInk : theme.inkSecondary,
        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
        singleLine: true,
        tabularFigures: true,
        textDirection: TextDirection.ltr,
      ),
    ),
  );
  final Widget counterWidget = onOpenNavigator == null
      ? counterText
      : AdaptiveTapTarget(
          child: BistreInteractive(
            key: const ValueKey<String>('passage_branch_counter'),
            semanticsLabel: indicatorLabel,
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
  return DecoratedBox(
    key: const ValueKey<String>('passage_branch_pager'),
    decoration: BoxDecoration(
      color: active
          ? (hc
                ? theme.bgSurface
                : BistreHsv.blendOver(
                    theme.accentBrass.withValues(
                      alpha: theme.isDark ? 0.16 : 0.10,
                    ),
                    theme.bgSurface,
                  ))
          : null,
      border: Border.all(color: borderColor),
      borderRadius: BistreRadius.chip,
    ),
    child: BistreSpacing.xy(2, 1).pad(
      bistreRow([
        BistreIconButton(
          icon: BistreUiIcon.chevronStart,
          size: 12,
          dimension: 24,
          semanticsLabel: l10n.t(L10nKey.chatBranchPrev),
          onPressed: index > 0 ? () => onDelta(-1) : null,
        ),
        counterWidget,
        BistreIconButton(
          icon: BistreUiIcon.chevronEnd,
          size: 12,
          dimension: 24,
          semanticsLabel: l10n.t(L10nKey.chatBranchNext),
          onPressed: index + 1 < total ? () => onDelta(1) : null,
        ),
        if (onToggleCompare != null) ...[
          BistreSpacing.sym(2).pad(
            ColoredBox(
              color: hairline,
              child: const SizedBox(width: 1, height: 14),
            ),
          ),
          BistreIconButton(
            icon: BistreUiIcon.branchTree,
            size: 12,
            dimension: 24,
            active: comparing,
            toggled: comparing,
            color: comparing ? accentInk : theme.inkMuted,
            semanticsLabel: l10n.t(
              comparing
                  ? L10nKey.chatBranchCompareClose
                  : L10nKey.chatBranchCompare,
            ),
            onPressed: onToggleCompare,
          ),
        ],
      ]),
    ),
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
    onOpenNavigator: slot.ctrl.toggle,
    onToggleCompare: onToggleCompare,
  ),
);

(BistreUiIcon, L10nKey) _excludeAction(bool excluded) => excluded
    ? (BistreUiIcon.eye, L10nKey.chatActionIncludeContext)
    : (BistreUiIcon.eyeOff, L10nKey.chatActionExcludeContext);

(BistreUiIcon, L10nKey) _pinAction(bool pinned) => pinned
    ? (BistreUiIcon.pinFilled, L10nKey.chatUnpinReply)
    : (BistreUiIcon.pin, L10nKey.chatPinReply);

List<ContextMenuEntry> _joinEntryGroups(List<List<ContextMenuEntry?>> groups) {
  final out = <ContextMenuEntry>[];
  for (final group in groups) {
    final present = [for (final e in group) ?e];
    if (present.isEmpty) continue;
    final needsDivider = out.isNotEmpty;
    for (var i = 0; i < present.length; i++) {
      final e = present[i];
      out.add(
        i == 0 && needsDivider
            ? ContextMenuEntry(
                label: e.label,
                icon: e.icon,
                onSelected: e.onSelected,
                destructive: e.destructive,
                dividerBefore: true,
              )
            : e,
      );
    }
  }
  return out;
}

/// Builds the right-click / long-press context menu entries for a [PassageItem].
List<ContextMenuEntry> buildPassageMenuEntries({
  required PassageItem w,
  required BistreLocalizationController l10n,
  required VoidCallback onStartEdit,
  VoidCallback? onRegenerateWithModel,
}) {
  final isAssistant = w.node.role == 'assistant';
  final (exIcon, exKey) = _excludeAction(w.isExcluded);
  final (pinIcon, pinKey) = _pinAction(w.isPinnedReply);
  ContextMenuEntry? entry(
    L10nKey key,
    BistreUiIcon icon,
    VoidCallback? onSelected, {
    bool destructive = false,
  }) => onSelected == null
      ? null
      : ContextMenuEntry(
          label: l10n.t(key),
          icon: icon,
          onSelected: onSelected,
          destructive: destructive,
        );
  return _joinEntryGroups([
    [
      if (isAssistant)
        entry(L10nKey.chatActionReply, BistreUiIcon.reply, w.onReply),
      if (!isAssistant && w.onEditResend != null)
        entry(L10nKey.chatActionEdit, BistreUiIcon.edit, onStartEdit),
      if (isAssistant && w.onEditReply != null)
        entry(L10nKey.chatActionEditReply, BistreUiIcon.edit, onStartEdit),
      entry(exKey, exIcon, w.onToggleExcluded),
    ],
    [
      entry(L10nKey.chatActionCopy, BistreUiIcon.copy, w.onCopy),
      entry(L10nKey.chatActionCopyPlain, BistreUiIcon.document, w.onCopyPlain),
      entry(L10nKey.chatActionRegenerate, BistreUiIcon.refresh, w.onRegenerate),
      if (isAssistant)
        entry(
          L10nKey.chatActionRegenerateWithModel,
          BistreUiIcon.server,
          onRegenerateWithModel,
        ),
      entry(L10nKey.chatActionTranslate, BistreUiIcon.globe, w.onTranslate),
    ],
    [
      entry(pinKey, pinIcon, w.onTogglePinReply),
      if (isAssistant)
        entry(
          L10nKey.chatActionSaveSkill,
          BistreUiIcon.bookOpen,
          w.onSaveAsSkill,
        ),
      entry(
        L10nKey.chatActionBranchNewChat,
        BistreUiIcon.newChat,
        w.onBranchNewChat,
      ),
      entry(L10nKey.chatTurnDetails, BistreUiIcon.info, w.onInspectTurnDetails),
      entry(
        L10nKey.chatPinContextStart,
        BistreUiIcon.branchTree,
        w.onToggleContextPin,
      ),
      entry(
        L10nKey.chatActionDelete,
        BistreUiIcon.trash,
        w.onDelete,
        destructive: true,
      ),
    ],
  ]);
}

/// Top of a partly loaded chat: loads the page before the first message shown, then keeps
/// that message in view so the reader does not lose their place.
class EarlierMessagesButton extends StatelessWidget {
  const EarlierMessagesButton({super.key, required this.controller});

  final FolioController controller;

  Future<void> _load() async {
    final anchor = controller.visibleBranchNodes.firstOrNull?.id;
    if (!await controller.loadEarlierNodes() || anchor == null) return;
    controller.revealRequest
      ..value = null
      ..value = anchor;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSpacing.xy(0, BistreSpacing.s12).pad(
      EngravedButton(
        label: l10n.t(L10nKey.chatShowEarlierMessages),
        compact: true,
        onPressed: () => unawaited(_load()),
      ).centered,
    );
  }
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
