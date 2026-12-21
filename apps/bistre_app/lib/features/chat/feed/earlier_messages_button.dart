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
  ContextMenuEntry entry(
    L10nKey key,
    BistreUiIcon icon,
    VoidCallback onSelected, {
    bool destructive = false,
  }) => ContextMenuEntry(
    label: l10n.t(key),
    icon: icon,
    onSelected: onSelected,
    destructive: destructive,
  );
  return <ContextMenuEntry>[
    if (isAssistant)
      entry(L10nKey.chatActionReply, BistreUiIcon.reply, w.onReply),
    if (!isAssistant && w.onEditResend != null)
      entry(L10nKey.chatActionEdit, BistreUiIcon.edit, onStartEdit),
    if (isAssistant && w.onEditReply != null)
      entry(L10nKey.chatActionEditReply, BistreUiIcon.edit, onStartEdit),
    if (w.onToggleExcluded case final exclude?)
      entry(
        w.isExcluded
            ? L10nKey.chatActionIncludeContext
            : L10nKey.chatActionExcludeContext,
        w.isExcluded ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
        exclude,
      ),
    entry(L10nKey.chatActionCopy, BistreUiIcon.copy, w.onCopy),
    if (w.onRegenerate case final regenerate?)
      entry(L10nKey.chatActionRegenerate, BistreUiIcon.refresh, regenerate),
    if (w.onTranslate case final translate?)
      entry(L10nKey.chatActionTranslate, BistreUiIcon.globe, translate),
    if (w.onTogglePinReply case final pinReply?)
      entry(
        w.isPinnedReply ? L10nKey.chatUnpinReply : L10nKey.chatPinReply,
        w.isPinnedReply ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        pinReply,
      ),
    if (w.onSaveAsSkill case final saveSkill? when isAssistant)
      entry(L10nKey.chatActionSaveSkill, BistreUiIcon.bookOpen, saveSkill),
    if (w.onInspectTurnDetails case final inspectTurn?)
      entry(L10nKey.chatTurnDetails, BistreUiIcon.info, inspectTurn),
    if (w.onToggleContextPin case final pin?)
      entry(L10nKey.chatPinContextStart, BistreUiIcon.branchTree, pin),
    if (w.onDelete case final delete?)
      entry(
        L10nKey.chatActionDelete,
        BistreUiIcon.trash,
        delete,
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
