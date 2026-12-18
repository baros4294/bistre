import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'folio_passage_item.dart' show PassageItem;

/// Compact branch sibling pager (`< 1 / 2 >`) inside a message action bar.
class PassageBranchPager extends StatelessWidget {
  const PassageBranchPager({
    super.key,
    required this.index,
    required this.total,
    required this.onDelta,
  });

  final int index;
  final int total;
  final ValueChanged<int> onDelta;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        borderRadius: BistreRadius.full,
        border: Border.all(color: theme.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 3,
          vertical: 1,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            BistreIconButton(
              icon: BistreUiIcon.chevronStart,
              size: 12,
              dimension: 22,
              semanticsLabel: l10n.t(L10nKey.chatBranchPrev),
              onPressed: index > 0 ? () => onDelta(-1) : null,
            ),
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(horizontal: 3),
              child: InkText(
                l10n.t(L10nKey.chatBranchIndicator, <String, Object?>{
                  'current': index + 1,
                  'total': total,
                }),
                role: InkTextRole.captionMeta,
                color: theme.accentBrass,
              ),
            ),
            BistreIconButton(
              icon: BistreUiIcon.chevronEnd,
              size: 12,
              dimension: 22,
              semanticsLabel: l10n.t(L10nKey.chatBranchNext),
              onPressed: index + 1 < total ? () => onDelta(1) : null,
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
}) {
  final edit = w.onEditResend;
  final regenerate = w.onRegenerate;
  final translate = w.onTranslate;
  final pin = w.onToggleContextPin;
  final pinReply = w.onTogglePinReply;
  final inspectTurn = w.onInspectTurnDetails;
  final delete = w.onDelete;
  final exclude = w.onToggleExcluded;
  return <ContextMenuEntry>[
    if (isAssistant)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionReply),
        icon: BistreUiIcon.reply,
        onSelected: w.onReply,
      ),
    if (!isAssistant && edit != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionEdit),
        icon: BistreUiIcon.edit,
        onSelected: onStartEdit,
      ),
    if (isAssistant && w.onEditReply != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionEditReply),
        icon: BistreUiIcon.edit,
        onSelected: onStartEdit,
      ),
    if (exclude != null)
      ContextMenuEntry(
        label: l10n.t(
          w.isExcluded
              ? L10nKey.chatActionIncludeContext
              : L10nKey.chatActionExcludeContext,
        ),
        icon: w.isExcluded ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
        onSelected: exclude,
      ),
    ContextMenuEntry(
      label: l10n.t(L10nKey.chatActionCopy),
      icon: BistreUiIcon.copy,
      onSelected: w.onCopy,
    ),
    if (regenerate != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionRegenerate),
        icon: BistreUiIcon.refresh,
        onSelected: regenerate,
      ),
    if (translate != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionTranslate),
        icon: BistreUiIcon.globe,
        onSelected: translate,
      ),
    if (pinReply != null)
      ContextMenuEntry(
        label: w.isPinnedReply
            ? l10n.t(L10nKey.chatUnpinReply)
            : l10n.t(L10nKey.chatPinReply),
        icon: w.isPinnedReply ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        onSelected: pinReply,
      ),
    if (w.onSaveAsSkill case final saveSkill? when isAssistant)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionSaveSkill),
        icon: BistreUiIcon.bookOpen,
        onSelected: saveSkill,
      ),
    if (inspectTurn != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatTurnDetails),
        icon: BistreUiIcon.info,
        onSelected: inspectTurn,
      ),
    if (pin != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatPinContextStart),
        icon: BistreUiIcon.branchTree,
        onSelected: pin,
      ),
    if (delete != null)
      ContextMenuEntry(
        label: l10n.t(L10nKey.chatActionDelete),
        icon: BistreUiIcon.trash,
        onSelected: delete,
        destructive: true,
      ),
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
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        vertical: BistreSpacing.s12,
      ),
      child: Center(
        child: EngravedButton(
          label: l10n.t(L10nKey.chatShowEarlierMessages),
          compact: true,
          onPressed: () => unawaited(_load()),
        ),
      ),
    );
  }
}
