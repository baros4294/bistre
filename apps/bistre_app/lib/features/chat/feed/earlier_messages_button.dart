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
    return BistreIconButton(
      icon: s ? BistreUiIcon.stop : BistreUiIcon.volume,
      size: 14,
      dimension: 28,
      active: s,
      color: s ? BistreTheme.of(context).accentWax : null,
      semanticsLabel: BistreLocalizations.of(context)
          .t(s ? L10nKey.chatActionStop : L10nKey.chatActionListen),
      onPressed: onSpeak,
    );
  },
);
