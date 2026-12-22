import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/context_menu.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/model_picker_popover.dart';
import '../../shell/controller/folio_controller.dart';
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

/// Inline trigger next to Regenerate that anchors [ModelPickerPopover] to a message.
Widget regenerateWithModelTrigger({
  required FolioController controller,
  required FolioOverlayController overlayController,
  required LayerLink link,
  required GlobalKey anchorKey,
  required void Function(String providerId, String modelId) onModelSelected,
}) => anchoredPopoverTrigger(
  targetKey: anchorKey,
  controller: overlayController,
  link: link,
  overlayBuilder: (_) => ModelPickerPopover(
    controller: controller,
    link: link,
    anchorKey: anchorKey,
    onDismiss: overlayController.hide,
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
    onPressed: overlayController.toggle,
  ),
);

/// Compact branch sibling pager (`< 1 / 2 >`) inside a message action bar.
class PassageBranchPager extends StatelessWidget {
  const PassageBranchPager({
    super.key,
    required this.index,
    required this.total,
    required this.onDelta,
  });

  final int index, total;
  final ValueChanged<int> onDelta;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    Widget navBtn(BistreUiIcon icon, L10nKey labelKey, int delta, bool canGo) =>
        BistreIconButton(
          icon: icon,
          size: 12,
          dimension: 22,
          semanticsLabel: l10n.t(labelKey),
          onPressed: canGo ? () => onDelta(delta) : null,
        );
    return bistrePanel(
      theme.bgSurface,
      radius: BistreRadius.full,
      border: theme.borderHairline,
      child: BistreSpacing.xy(3, 1).pad(
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            navBtn(
              BistreUiIcon.chevronStart,
              L10nKey.chatBranchPrev,
              -1,
              index > 0,
            ),
            BistreSpacing.sym(3).pad(
              InkText.caption(
                l10n.t(L10nKey.chatBranchIndicator, {
                  'current': index + 1,
                  'total': total,
                }),
                color: theme.accentBrass,
              ),
            ),
            navBtn(
              BistreUiIcon.chevronEnd,
              L10nKey.chatBranchNext,
              1,
              index + 1 < total,
            ),
          ],
        ),
      ),
    );
  }
}

/// Builds the right-click / long-press context menu entries for a [PassageItem].
List<ContextMenuEntry> buildPassageMenuEntries({
  required PassageItem w,
  required BistreLocalizationController l10n,
  required bool isAssistant,
  required VoidCallback onStartEdit,
  VoidCallback? onRegenerateWithModel,
}) {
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
  return <ContextMenuEntry>[
    if (isAssistant)
      ?entry(L10nKey.chatActionReply, BistreUiIcon.reply, w.onReply),
    if (!isAssistant && w.onEditResend != null)
      ?entry(L10nKey.chatActionEdit, BistreUiIcon.edit, onStartEdit),
    if (isAssistant && w.onEditReply != null)
      ?entry(L10nKey.chatActionEditReply, BistreUiIcon.edit, onStartEdit),
    ?entry(
      w.isExcluded
          ? L10nKey.chatActionIncludeContext
          : L10nKey.chatActionExcludeContext,
      w.isExcluded ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
      w.onToggleExcluded,
    ),
    ?entry(L10nKey.chatActionCopy, BistreUiIcon.copy, w.onCopy),
    ?entry(L10nKey.chatActionRegenerate, BistreUiIcon.refresh, w.onRegenerate),
    if (isAssistant)
      ?entry(
        L10nKey.chatActionRegenerateWithModel,
        BistreUiIcon.server,
        onRegenerateWithModel,
      ),
    ?entry(L10nKey.chatActionTranslate, BistreUiIcon.globe, w.onTranslate),
    ?entry(
      w.isPinnedReply ? L10nKey.chatUnpinReply : L10nKey.chatPinReply,
      w.isPinnedReply ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
      w.onTogglePinReply,
    ),
    if (isAssistant)
      ?entry(
        L10nKey.chatActionSaveSkill,
        BistreUiIcon.bookOpen,
        w.onSaveAsSkill,
      ),
    ?entry(L10nKey.chatTurnDetails, BistreUiIcon.info, w.onInspectTurnDetails),
    ?entry(
      L10nKey.chatPinContextStart,
      BistreUiIcon.branchTree,
      w.onToggleContextPin,
    ),
    ?entry(
      L10nKey.chatActionDelete,
      BistreUiIcon.trash,
      w.onDelete,
      destructive: true,
    ),
  ];
}

/// Builds the expanded "More" action bar buttons for a [PassageItem].
List<Widget> buildPassageMoreActions(
  BistreLocalizationController l10n, {
  required PassageItem w,
  required BistreThemeData theme,
  required bool isAssistant,
  required bool editing,
  required VoidCallback onStartEdit,
  VoidCallback? onRegenerateWithModel,
}) {
  final btn = passageActionBuilder(l10n);
  return <Widget>[
    if (isAssistant)
      ?btn(BistreUiIcon.reply, L10nKey.chatActionReply, w.onReply, size: 14),
    if (isAssistant && onRegenerateWithModel != null)
      ?btn(
        BistreUiIcon.server,
        L10nKey.chatActionRegenerateWithModel,
        onRegenerateWithModel,
        size: 14,
      ),
    if (!editing) ...[
      ?btn(
        w.isPinnedReply ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        w.isPinnedReply ? L10nKey.chatUnpinReply : L10nKey.chatPinReply,
        w.onTogglePinReply,
        color: w.isPinnedReply ? theme.accentBrass : theme.inkMuted,
      ),
      ?btn(
        BistreUiIcon.branchTree,
        L10nKey.chatPinContextStart,
        w.onToggleContextPin,
        color: w.isPinnedContextStart ? theme.accentBrass : theme.inkMuted,
      ),
      if (isAssistant && w.onEditReply != null)
        ?btn(BistreUiIcon.edit, L10nKey.chatActionEditReply, onStartEdit),
      ?btn(
        w.isExcluded ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
        w.isExcluded
            ? L10nKey.chatActionIncludeContext
            : L10nKey.chatActionExcludeContext,
        w.onToggleExcluded,
        active: w.isExcluded,
      ),
      ?btn(BistreUiIcon.globe, L10nKey.chatActionTranslate, w.onTranslate),
      if (isAssistant)
        ?btn(
          BistreUiIcon.bookOpen,
          L10nKey.chatActionSaveSkill,
          w.onSaveAsSkill,
        ),
      ?btn(
        BistreUiIcon.newChat,
        L10nKey.chatActionBranchNewChat,
        w.onBranchNewChat,
      ),
      ?btn(BistreUiIcon.trash, L10nKey.chatActionDelete, w.onDelete, size: 14),
    ],
    ?btn(BistreUiIcon.info, L10nKey.chatTurnDetails, w.onInspectTurnDetails),
    ?btn(BistreUiIcon.document, L10nKey.chatActionCopyPlain, w.onCopyPlain),
  ];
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
