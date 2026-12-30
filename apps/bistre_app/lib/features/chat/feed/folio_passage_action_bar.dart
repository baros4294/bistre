part of 'folio_passage_item.dart';

extension _PassageActionBar on _PassageItemState {
  Widget _buildActionBar(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isAssistant,
    required bool phone,
  }) {
    final item = widget;
    final btn = passageActionBuilder(l10n);
    final branch = item.branchInfo;
    final onDelta = item.onBranchDelta;
    final Widget? branchPager = (branch == null || onDelta == null)
        ? null
        : (item.controller != null && item.onBranchSelectIndex != null)
        ? buildPassageBranchNavigatorPager(
            controller: item.controller!,
            slot: _branchSlot(),
            branch: branch,
            onDelta: onDelta,
            onSelectIndex: item.onBranchSelectIndex!,
            comparing: item.isComparingBranch,
            reduceMotionOverride: item.reduceMotionOverride,
            onToggleCompare: item.onToggleBranchCompare,
          )
        : buildPassageBranchPager(
            theme,
            l10n,
            index: branch.index,
            total: branch.total,
            onDelta: onDelta,
            comparing: item.isComparingBranch,
            onToggleCompare: item.onToggleBranchCompare,
          );

    final actionsWrap = bistreWrap(
      [
        if (!isAssistant && item.onEditResend != null && !editing)
          ?btn(BistreUiIcon.edit, L10nKey.chatActionEdit, _startEdit, size: 14),
        if (item.onCopy != null)
          BistreCopyIconButton(
            size: 14,
            dimension: 28,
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
        if (isAssistant && _canRegenerateWithModel)
          if (_pickerMounted)
            regenerateWithModelTrigger(
              controller: item.controller!,
              slot: _pickerSlot(phone),
              onModelSelected: _handleRegenerateWithModel,
            )
          else
            ?btn(
              BistreUiIcon.chevronDown,
              L10nKey.chatActionRegenerateWithModel,
              () => _showModelPicker(phone),
              size: 12,
              active: false,
              expanded: false,
            ),
        if (!editing)
          BistreOverflowMenuButton(
            semanticsLabel: l10n.t(L10nKey.chatActionMore),
            dimension: 28,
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
          ),
      ],
      alignment: phone ? WrapAlignment.start : WrapAlignment.end,
      center: true,
    );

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
        child: actionsWrap,
        builder: (_, hovered, child) => RestAccessibleActions(
          visible: baseShow || hovered,
          collapseWhenHidden: isAssistant && !phone,
          reduceMotionOverride: item.reduceMotionOverride,
          revealOffset: const Offset(0, 0.14),
          onFocusWithinChanged: _setActionFocusWithin,
          child: child!,
        ),
      ),
    );

    final Widget bar = branchPager == null
        ? hiddenActions
        : phone
        ? LabelControlLayout(
            label: hiddenActions,
            control: branchPager,
            gap: 6,
            stackGap: 4,
            minLabelWidth: double.infinity,
            alignStackedControlEnd: true,
          )
        : bistreWrap(
            [hiddenActions, branchPager],
            spacing: 6,
            runSpacing: 4,
            alignment: WrapAlignment.end,
            center: true,
          );

    return BistreLiveStatus(
      excludeSemantics: false,
      announcement: copiedFeedback
          ? l10n.t(L10nKey.chatActionCopied)
          : _regenerateArmed
          ? l10n.t(L10nKey.chatActionRegenerateConfirm)
          : '',
      child: bar,
    );
  }
}
