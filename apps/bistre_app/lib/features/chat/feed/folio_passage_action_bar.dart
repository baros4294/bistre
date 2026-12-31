part of 'folio_passage_item.dart';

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
PassageActionBtn passageActionBuilder(
  BistreLocalizationController l10n, {
  double dimension = 28,
}) =>
    (icon, key, onPressed, {size = 13, active, expanded, color}) =>
        onPressed == null
        ? null
        : BistreIconButton(
            icon: icon,
            size: size,
            dimension: dimension,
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

/// Inline trigger anchoring [ModelPickerPopover] to a message control.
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

/// Builds the right-click / overflow context menu entries for a [PassageItem].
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

final _nullSpeakingNode = ValueNotifier<String?>(null);

/// Read-aloud speak/stop button scoped to [listenable] so TTS toggles never
/// rebuild the surrounding [PassageItem].
Widget buildPassageSpeakButton(
  String nodeId,
  bool isSpeaking,
  ValueNotifier<String?>? listenable,
  VoidCallback onSpeak, {
  double dimension = 28,
}) => ValueListenableBuilder<String?>(
  valueListenable: listenable ?? _nullSpeakingNode,
  builder: (context, id, _) {
    final s = listenable != null ? id == nodeId : isSpeaking;
    final theme = BistreTheme.of(context);
    final activeColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return BistreIconButton(
      icon: s ? BistreUiIcon.stop : BistreUiIcon.volume,
      size: 14,
      dimension: dimension,
      active: s,
      color: s ? activeColor : null,
      semanticsLabel: BistreLocalizations.of(context)
          .t(s ? L10nKey.chatActionStop : L10nKey.chatActionListen),
      onPressed: onSpeak,
    );
  },
);

extension _PassageActionBar on _PassageItemState {
  Widget _buildOverflowButton(
    BistreLocalizationController l10n,
    bool isAssistant,
    bool phone, {
    double dimension = 28,
  }) {
    final item = widget;
    final btn = BistreOverflowMenuButton(
      semanticsLabel: l10n.t(L10nKey.chatActionMore),
      dimension: dimension,
      reduceMotionOverride: item.reduceMotionOverride,
      onOpenChanged: _setMoreActionsOpen,
      menuBuilder: (_, close) => contextMenuEntryList(
        buildPassageMenuEntries(
          w: item,
          l10n: l10n,
          onStartEdit: _startEdit,
          onRegenerateWithModel: _canRegenerateWithModel
              ? () => _showModelPicker(phone)
              : null,
        ),
        (e) {
          if (e.destructive) BistreHaptics.destructive();
          close(immediate: true);
          e.onSelected!();
        },
        autofocusFirst: true,
      ),
    );
    if (!isAssistant || !_canRegenerateWithModel || !_pickerMounted) {
      return btn;
    }
    final slot = _pickerSlot(phone);
    return FolioOverlay(
      controller: slot.ctrl,
      overlayBuilder: (_) => ModelPickerPopover(
        controller: item.controller!,
        link: slot.link,
        anchorKey: slot.key,
        onDismiss: slot.ctrl.hide,
        onModelSelected: _handleRegenerateWithModel,
      ),
      child: CompositedTransformTarget(
        key: slot.key,
        link: slot.link,
        child: btn,
      ),
    );
  }

  Widget _buildActionBar(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isAssistant,
    required bool phone,
  }) {
    final item = widget;
    Widget buildActionsWrap(BuildContext ctx) {
      final touch = isTouchErgonomicsFor(ctx);
      final dim = touch ? 32.0 : 28.0;
      final btn = passageActionBuilder(l10n, dimension: dim);
      return bistreWrap(
        [
          if (!isAssistant && item.onEditResend != null && !editing)
            ?btn(
              BistreUiIcon.edit,
              L10nKey.chatActionEdit,
              _startEdit,
              size: 14,
            ),
          if (item.onCopy != null)
            BistreCopyIconButton(
              size: 14,
              dimension: dim,
              copiedColor: theme.statusOk,
              semanticsLabel: l10n.t(L10nKey.chatActionCopy),
              copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
              onCopy: _copyMessage,
            ),
          if (item.onSpeak case final speak?)
            buildPassageSpeakButton(
              item.node.id,
              item.isSpeaking,
              item.speakingNodeIdListenable,
              speak,
              dimension: dim,
            ),
          if (item.onRegenerate != null)
            ?btn(
              _regenerateArmed ? BistreUiIcon.check : BistreUiIcon.refresh,
              _regenerateArmed
                  ? L10nKey.chatActionRegenerateConfirm
                  : L10nKey.chatActionRegenerate,
              _onRegeneratePressed,
              size: 14,
              color: _regenerateArmed ? theme.accentWax : null,
            ),
          if (!editing)
            _buildOverflowButton(l10n, isAssistant, phone, dimension: dim),
        ],
        spacing: touch ? 10.0 : 4.0,
        runSpacing: touch ? 8.0 : 4.0,
        alignment: phone ? WrapAlignment.start : WrapAlignment.end,
        center: true,
      );
    }

    final baseShow =
        _focused ||
        _actionFocusWithin ||
        editing ||
        _revealed ||
        _moreActionsOpen ||
        item.showActionsAtRest;
    final hiddenActions = RepaintBoundary(
      child: ValueListenableBuilder<bool>(
        valueListenable: _hovered,
        builder: (_, hovered, _) => RestAccessibleActions(
          visible: baseShow || hovered,
          collapseWhenHidden: isAssistant && !phone,
          reduceMotionOverride: item.reduceMotionOverride,
          revealOffset: const Offset(0, 0.14),
          onFocusWithinChanged: _setActionFocusWithin,
          childBuilder: buildActionsWrap,
        ),
      ),
    );

    return BistreLiveStatus(
      excludeSemantics: false,
      announcement: copiedFeedback
          ? l10n.t(L10nKey.chatActionCopied)
          : _regenerateArmed
          ? l10n.t(L10nKey.chatActionRegenerateConfirm)
          : '',
      child: hiddenActions,
    );
  }
}
