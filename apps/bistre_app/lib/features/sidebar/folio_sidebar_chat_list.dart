part of 'folio_sidebar.dart';

/// Segmented tab switch for Assistant / Chat / Pinned sidebar modes.
Widget buildSidebarTabSwitch(
  FolioController ctrl,
  BistreLocalizationController l10n,
) => BistreSegmentedControl<SidebarTab>(
  expand: true,
  reduceMotionOverride: ctrl.reduceMotionOverride,
  semanticsLabel: l10n.t(L10nKey.sidebarTabsLabel),
  selected: ctrl.sidebarTab,
  onSelected: ctrl.setSidebarTab,
  options: [
    for (final (tab, key) in const [
      (SidebarTab.assistant, L10nKey.sidebarTabAssistant),
      (SidebarTab.chat, L10nKey.sidebarTabChat),
      (SidebarTab.pinned, L10nKey.sidebarTabPinned),
    ])
      BistreSegmentedOption<SidebarTab>(value: tab, label: l10n.t(key)),
  ],
);

extension _FolioSidebarChatList on _FolioSidebarState {
  /// Unconditionally mounts [SidebarBulkActionBar] so entering and exiting
  /// selection mode both animate with symmetrical `DisclosureReveal`.
  Widget _buildBulkActionBar(FolioController ctrl) {
    final selected = <EngineThread>[
      for (final id in _mode.selectedIds)
        if (ctrl.threadStore.findThread(id) case final t?) t,
    ];
    final allPinned = selected.isNotEmpty && selected.every((t) => t.isPinned);
    final allArchived =
        selected.isNotEmpty &&
        selected.every((t) => ctrl.isThreadArchived(t.id));
    return SidebarBulkActionBar(
      visible: _mode.isSelectionMode && ctrl.sidebarTab != SidebarTab.assistant,
      selectedCount: selected.length,
      allPinned: allPinned,
      allArchived: allArchived,
      confirmingDelete: _mode.isBulkConfirmDelete,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onTogglePin: () => _runBulkOp((ids) {
        _setMode(_mode.withBulkConfirmDelete(false));
        unawaited(
          ctrl.threadController.setThreadsPinned(ids, pinned: !allPinned),
        );
      }, kinetic: true),
      onToggleArchive: () => _runBulkOp((ids) {
        unawaited(
          ctrl.threadController.setThreadsArchived(ids, archived: !allArchived),
        );
        _exitSelectionMode();
      }, kinetic: true),
      onRequestDelete: () => _runBulkDelete(ctrl),
      onCancelDelete: () => _setMode(_mode.withBulkConfirmDelete(false)),
      onClear: _exitSelectionMode,
    );
  }

  Widget _buildAssistantPane(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    void openEditor({EngineAssistant? initial}) => unawaited(
      pushBistreModal(
        context,
        (onClose) => AssistantEditorDialog(
          controller: ctrl,
          initial: initial,
          onClose: onClose,
        ),
        reduceMotionOverride: ctrl.reduceMotionOverride,
      ),
    );

    return AssistantDirectoryPane(
      controller: ctrl,
      onSelectAssistant: (a) {
        unawaited(ctrl.assistantCatalogController.selectAssistant(a.id));
        widget.onSelectThreadComplete();
      },
      onCreateAssistant: openEditor,
      onEditAssistant: (a) => openEditor(initial: a),
      onDeleteAssistant: (a) => unawaited(() async {
        final confirmed = await showBistreConfirmDialog(
          context,
          title: l10n.t(L10nKey.settingsAssistantsDeleteAction),
          message: l10n.t(L10nKey.settingsAssistantsDeleteNamed, {
            'name': a.name,
          }),
          confirmLabel: l10n.t(L10nKey.settingsAssistantsDeleteAction),
          cancelLabel: l10n.t(L10nKey.threadCancel),
          reduceMotionOverride: ctrl.reduceMotionOverride,
        );
        if (context.mounted && confirmed) {
          await ctrl.assistantCatalogController.deleteAssistant(a.id);
        }
      }()),
    );
  }

  Widget _buildGroupedChatsList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    if (_dateEntries.isEmpty) {
      final hasNonDefaultScope =
          ctrl.sidebarThreadScope != SidebarThreadScope.active;
      final isFilteredOrScoped = _hasFilter || hasNonDefaultScope;
      return SidebarEmptyListState(
        icon: _hasFilter
            ? BistreUiIcon.search
            : (hasNonDefaultScope ? BistreUiIcon.sliders : BistreUiIcon.chat),
        emptyText: l10n.t(L10nKey.sidebarEmptyFiltered),
        showTopRule: isFilteredOrScoped,
        actionLabel: l10n.t(
          _hasFilter
              ? L10nKey.settingsClearSearch
              : (hasNonDefaultScope
                    ? L10nKey.sidebarScopeActive
                    : L10nKey.sidebarNewFolio),
        ),
        actionKey: ValueKey<String>(
          _hasFilter
              ? 'sidebar_empty_clear_filter'
              : (hasNonDefaultScope
                    ? 'sidebar_empty_reset_scope'
                    : 'sidebar_empty_new_chat'),
        ),
        onAction: _hasFilter
            ? _clearFilter
            : (hasNonDefaultScope
                  ? () => ctrl.setSidebarThreadScope(SidebarThreadScope.active)
                  : () {
                      unawaited(ctrl.createNewFolio());
                      widget.onSelectThreadComplete();
                    }),
      );
    }
    final now = ctrl.now();
    final showMore = ctrl.loadingMoreThreads;
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.metrics.extentAfter < 240 && ctrl.hasMoreThreads && !showMore) {
          unawaited(ctrl.threadController.loadMoreThreads());
        }
        return false;
      },
      child: ListView.builder(
        padding: kSidebarListPadding,
        scrollCacheExtent: ScrollCacheExtent.pixels(
          CodeHighlightGate.isReady ? 160 : 0,
        ),
        addAutomaticKeepAlives: false,
        itemCount: _dateEntries.length + (showMore ? 1 : 0),
        itemBuilder: (context, index) {
          if (index == _dateEntries.length && showMore) {
            return BistreSpacing.steb(10, 8, 10, 8).pad(
              FolioLoadingShimmer(
                lines: 2,
                variant: FolioSkeletonVariant.compactSection,
                reduceMotionOverride: ctrl.reduceMotionOverride,
              ),
            );
          }
          if (!ctrl.session.postBootDeferred &&
              index >= _dateEntries.length - 4 &&
              ctrl.hasMoreThreads &&
              !showMore) {
            unawaited(ctrl.threadController.loadMoreThreads());
          }
          return switch (_dateEntries[index]) {
            ChatListHeader(
              :final labelKey,
              :final isFirst,
              :final count,
              :final isPinnedGroup,
            ) =>
              sidebarSectionHeader(
                theme,
                l10n.t(labelKey),
                count: count,
                isFirst: isFirst,
                isPinnedGroup: isPinnedGroup,
              ),
            ChatListThread(
              :final thread,
              :final inPinnedGroup,
              :final isArchived,
            ) =>
              () {
                final row = _buildThreadRow(
                  thread,
                  inPinnedGroup: inPinnedGroup,
                  isArchived: isArchived,
                  now: now,
                );
                if (!_kineticThreadIds.contains(thread.id)) return row;
                final prefix = isArchived
                    ? 'arch'
                    : (inPinnedGroup ? 'pin' : 'rec');
                return SidebarKineticEntry(
                  key: ValueKey<String>('$prefix:${thread.id}'),
                  animateOnMount: true,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  child: row,
                );
              }(),
          };
        },
      ),
    );
  }

  Widget _buildThreadRow(
    EngineThread thread, {
    bool inPinnedGroup = false,
    bool isArchived = false,
    DateTime? now,
  }) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    if (_mode.renamingThreadId == thread.id) {
      return buildSidebarInlineRenameRow(
        theme,
        l10n,
        controller: _renameController,
        focusNode: _renameFocus,
        onCommit: () => _finishRename(thread.id, commit: true),
        onCancel: () => _finishRename(thread.id, commit: false),
      );
    }
    final isConfirmingDelete = _mode.pendingDeleteThreadId == thread.id;
    final isSelected = ctrl.activeThread?.id == thread.id;
    final tile = ThreadListTile(
      thread: thread,
      focusNode: _threadFocusNodes.nodeFor(thread.id),
      runState: ctrl.agentRunController.threadRunState(thread.id),
      isSelected: isSelected,
      isConfirmingDelete: isConfirmingDelete,
      isGeneratingTitle: ctrl.sessionOpsController.isGeneratingTitle(thread.id),
      selectionMode: _mode.isSelectionMode,
      isBulkSelected: _mode.selectedIds.contains(thread.id),
      isArchived: isArchived || ctrl.isThreadArchived(thread.id),
      searchQuery: ctrl.sidebarFilter,
      subtitle: sidebarAssistantSubtitle(ctrl, thread),
      timestampLabel: formatSidebarTimestamp(
        thread.updatedAtMs,
        now: now ?? ctrl.now(),
        l10n: l10n,
      ),
      inPinnedGroup: inPinnedGroup,
      confirmBeforeDelete: ctrl.uiPrefs.confirmBeforeDeletingChat,
      onCancelDelete: isConfirmingDelete
          ? () => _setMode(const SidebarBrowseMode())
          : null,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onTap: () => _handleThreadTap(ctrl, thread),
      onToggleBulkSelect: () => _setMode(_mode.toggleBulkSelection(thread.id)),
      onEnterSelectionMode: () => _setMode(_mode.enterSelectionWith(thread.id)),
      onTogglePin: () {
        _markKinetic(<String>[thread.id]);
        unawaited(ctrl.threadController.togglePinThread(thread.id));
      },
      onToggleArchive: () {
        _markKinetic(<String>[thread.id]);
        unawaited(ctrl.threadController.toggleArchiveThread(thread.id));
      },
      onRename: () => _beginRename(thread),
      onRegenerateTitle: () =>
          unawaited(ctrl.threadController.regenerateThreadTitle(thread.id)),
      onRequestDelete: () {
        if (ctrl.uiPrefs.confirmBeforeDeletingChat && !isConfirmingDelete) {
          _setMode(SidebarDeleteConfirmMode(thread.id));
          return;
        }
        _setMode(const SidebarBrowseMode());
        unawaited(ctrl.threadController.deleteThread(thread.id));
      },
    );
    if (!isSelected ||
        _mode.isSelectionMode ||
        !ctrl.dagProjection.hasMultipleBranches) {
      return tile;
    }
    return bistreColumn([
      tile,
      SidebarActiveBranchTree(
        controller: ctrl,
        onSelectBranchComplete: widget.onSelectThreadComplete,
      ),
    ]);
  }
}
