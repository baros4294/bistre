import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/layout/bistre_safe_area.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/primitives/user_avatar_thumb.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/plain_preview.dart';
import '../shell/controller/folio_controller.dart';
import 'folio_sidebar_bulk_bar.dart';
import 'folio_sidebar_projects.dart';
import 'folio_sidebar_rows.dart';
import 'sidebar_batch_actions.dart';

/// Calm `268px` Warm Studio Atelier left rail:
/// - Clean Brand header + `New chat` button + sidebar collapse
/// - Clean 3-tab switch: `Assistants | Chats | Pinned`
/// - Projects with their chats, then the other chats in date groups (`Today`, `Yesterday`,
///   `Previous 7 days`, `Older`)
/// - Quiet single-row footer (`Settings` + Theme toggle): ZERO duplicate `Add API Key` CTAs!
class FolioSidebar extends StatefulWidget {
  const FolioSidebar({
    super.key,
    required this.controller,
    required this.onSelectThreadComplete,
    this.onCloseSidebar,
    this.width,
  });

  final FolioController controller;
  final VoidCallback onSelectThreadComplete;
  final VoidCallback? onCloseSidebar;
  final double? width;

  @override
  State<FolioSidebar> createState() => _FolioSidebarState();
}

class _FolioSidebarState extends State<FolioSidebar> {
  final TextEditingController _filterController = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  final TextEditingController _renameController = TextEditingController();
  final FocusNode _renameFocus = FocusNode();
  bool _filterFocused = false;
  bool _hasFilter = false;
  String? _renamingThreadId;
  String? _pendingDeleteThreadId;
  bool _selectionMode = false;
  bool _confirmingBulkDelete = false;
  final Set<String> _selectedThreadIds = <String>{};
  List<String>? _projectPickerThreadIds;
  String? _projectPickerCurrentId;
  final FolioOverlayController _projectPickerOverlay = FolioOverlayController();

  /// Projects whose chats are hidden; for this sidebar's life only.
  final Set<String> _collapsedProjects = <String>{};
  final SidebarChatEntriesCache _entriesCache = SidebarChatEntriesCache();

  @override
  void initState() {
    super.initState();
    _filterFocus.addListener(_onFilterFocus);
    // A filter that is on shows its words in the field (a reopened drawer included).
    _filterController.text = widget.controller.sidebarFilter;
    _hasFilter = _filterController.text.isNotEmpty;
    widget.controller.sidebarFilterQuery.addListener(_onFilterQuery);
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_closeProjectPicker);
    widget.controller.sidebarFilterQuery.removeListener(_onFilterQuery);
    _filterFocus.removeListener(_onFilterFocus);
    _filterController.dispose();
    _filterFocus.dispose();
    _renameController.dispose();
    _renameFocus.dispose();
    super.dispose();
  }

  /// A filter set or cleared elsewhere reaches the field; typing in it is never overwritten.
  void _onFilterQuery() {
    final q = widget.controller.sidebarFilter;
    if (!_filterFocus.hasFocus && _filterController.text != q) {
      _filterController.text = q;
    }
    // Only the clear button depends on it: rebuild when it appears or goes, not per key.
    if (_hasFilter != q.isNotEmpty) setState(() => _hasFilter = q.isNotEmpty);
  }

  void _clearFilter() {
    _filterController.clear();
    widget.controller.setSidebarFilter('');
  }

  void _onFilterFocus() {
    if (_filterFocused != _filterFocus.hasFocus) {
      setState(() => _filterFocused = _filterFocus.hasFocus);
    }
  }

  void _beginRename(EngineThread thread) {
    setState(() {
      _pendingDeleteThreadId = null;
      _renamingThreadId = thread.id;
      _renameController.text = thread.title;
    });
    _renameFocus.requestFocus();
  }

  void _commitRename(String threadId) {
    final text = _renameController.text.trim();
    setState(() => _renamingThreadId = null);
    if (text.isNotEmpty) {
      unawaited(widget.controller.renameThread(threadId, text));
    }
  }

  void _closeThen(VoidCallback action) {
    widget.onCloseSidebar?.call();
    action();
  }

  void _toggleSelectionMode() {
    setState(() {
      _selectionMode = !_selectionMode;
      _selectedThreadIds.clear();
      _confirmingBulkDelete = false;
      _pendingDeleteThreadId = null;
      _renamingThreadId = null;
    });
  }

  void _exitSelectionMode() {
    if (!_selectionMode && _selectedThreadIds.isEmpty) return;
    setState(() {
      _selectionMode = false;
      _selectedThreadIds.clear();
      _confirmingBulkDelete = false;
    });
  }

  void _toggleThreadSelected(String threadId) {
    setState(() {
      _confirmingBulkDelete = false;
      if (!_selectedThreadIds.remove(threadId)) {
        _selectedThreadIds.add(threadId);
      }
    });
  }

  List<EngineThread> _visibleThreadsForTab(FolioController ctrl) =>
      switch (ctrl.sidebarTab) {
        SidebarTab.chat => ctrl.filteredThreads,
        SidebarTab.pinned => ctrl.pinnedThreads,
        SidebarTab.assistant => const <EngineThread>[],
      };

  void _openProjectPicker(List<String> threadIds, String? currentProjectId) {
    if (threadIds.isEmpty) return;
    AnchoredPopoverRegistry.register(_closeProjectPicker);
    setState(() {
      _projectPickerThreadIds = threadIds;
      _projectPickerCurrentId = currentProjectId;
    });
    _projectPickerOverlay.show();
  }

  void _closeProjectPicker() {
    AnchoredPopoverRegistry.unregister(_closeProjectPicker);
    _projectPickerOverlay.hide();
    if (_projectPickerThreadIds != null && mounted) {
      setState(() {
        _projectPickerThreadIds = null;
        _projectPickerCurrentId = null;
      });
    }
  }

  void _handleProjectPicked(String? projectId) {
    final ids = _projectPickerThreadIds;
    _closeProjectPicker();
    if (ids == null || ids.isEmpty) return;
    final ctrl = widget.controller;
    if (ids.length == 1 && !_selectionMode) {
      unawaited(ctrl.moveThreadToProject(ids.first, projectId));
    } else {
      _exitSelectionMode();
      unawaited(ctrl.moveThreadsToProjectBatch(ids, projectId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final liveIds = <String>{for (final t in ctrl.threads) t.id};
    _selectedThreadIds.retainAll(liveIds);
    final visibleThreads = _visibleThreadsForTab(ctrl);
    final visibleIds = <String>{for (final t in visibleThreads) t.id};
    final allVisibleSelected =
        visibleIds.isNotEmpty && visibleIds.every(_selectedThreadIds.contains);
    final selectedThreads = ctrl.threads
        .where((t) => _selectedThreadIds.contains(t.id))
        .toList(growable: false);
    final allSelectedPinned =
        selectedThreads.isNotEmpty && selectedThreads.every((t) => t.isPinned);

    return FolioOverlay(
      controller: _projectPickerOverlay,
      overlayBuilder: (_) => SidebarProjectPickerDialog(
        projects: ctrl.projects,
        currentProjectId: _projectPickerCurrentId,
        onSelect: _handleProjectPicked,
        onClose: _closeProjectPicker,
      ),
      child: SizedBox(
        width:
            widget.width ??
            textScaledWidth(context, BistreSpacing.sidebarWidth),
        child: ColoredBox(
          color: theme.bgSurface,
          child: BistreSafeArea(
            end: false,
            includeKeyboard: widget.onCloseSidebar != null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildBrandHeader(theme, l10n, ctrl),
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 12),
                  child: textScaleOf(context) >= 1.45
                      ? ScrollEdgeFade(
                          axis: Axis.horizontal,
                          fadeColor: theme.bgSurface,
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: _buildTabSwitch(ctrl, l10n, expand: false),
                          ),
                        )
                      : _buildTabSwitch(ctrl, l10n, expand: true),
                ),
                if (ctrl.sidebarTab != SidebarTab.assistant)
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 8),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.bgCanvas.withValues(
                          alpha: theme.isDark ? 0.55 : 0.65,
                        ),
                        borderRadius: BistreRadius.card,
                        border: _filterFocused
                            ? Border.all(color: theme.accentBrass, width: 1.4)
                            : Border.all(
                                color: theme.borderHairline.withValues(
                                  alpha: 0.6,
                                ),
                              ),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          10,
                          6,
                          10,
                          6,
                        ),
                        child: Row(
                          children: [
                            BistreIcon(
                              BistreUiIcon.search,
                              size: 13,
                              color: theme.inkMuted,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: QuillInput(
                                controller: _filterController,
                                focusNode: _filterFocus,
                                placeholder: l10n.t(
                                  L10nKey.sidebarFilterPlaceholder,
                                ),
                                maxLines: 1,
                                submitOnEnter: false,
                                frameless: true,
                                onSubmitted: () {},
                                onChanged: ctrl.setSidebarFilter,
                              ),
                            ),
                            if (_hasFilter)
                              BistreIconButton(
                                icon: BistreUiIcon.close,
                                size: 12,
                                dimension: 24,
                                semanticsLabel: l10n.t(
                                  L10nKey.settingsClearSearch,
                                ),
                                onPressed: _clearFilter,
                              ),
                            BistreIconButton(
                              icon: BistreUiIcon.check,
                              size: 13,
                              dimension: 24,
                              active: _selectionMode,
                              semanticsLabel: l10n.t(
                                L10nKey.sidebarSelectChats,
                              ),
                              onPressed: _toggleSelectionMode,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (_selectionMode && ctrl.sidebarTab != SidebarTab.assistant)
                  SidebarBulkActionBar(
                    selectedCount: _selectedThreadIds.length,
                    allVisibleSelected: allVisibleSelected,
                    allSelectedPinned: allSelectedPinned,
                    isConfirmingDelete: _confirmingBulkDelete,
                    hasVisibleThreads: visibleIds.isNotEmpty,
                    onToggleSelectAll: () => setState(() {
                      _confirmingBulkDelete = false;
                      if (allVisibleSelected) {
                        _selectedThreadIds.removeAll(visibleIds);
                      } else {
                        _selectedThreadIds.addAll(visibleIds);
                      }
                    }),
                    onMove: () {
                      final ids = _selectedThreadIds.toList(growable: false);
                      final projectIds = selectedThreads
                          .map((t) => ctrl.projectOf(t)?.id)
                          .toSet();
                      _openProjectPicker(
                        ids,
                        projectIds.length == 1 ? projectIds.first : null,
                      );
                    },
                    onTogglePin: () {
                      final ids = _selectedThreadIds.toList(growable: false);
                      final nextPinned = !allSelectedPinned;
                      _exitSelectionMode();
                      unawaited(
                        ctrl.setThreadsPinnedBatch(ids, isPinned: nextPinned),
                      );
                    },
                    onDelete: () {
                      if (ctrl.uiPrefs.confirmBeforeDeletingChat &&
                          !_confirmingBulkDelete) {
                        setState(() => _confirmingBulkDelete = true);
                        return;
                      }
                      final ids = _selectedThreadIds.toList(growable: false);
                      _exitSelectionMode();
                      unawaited(ctrl.deleteThreadsBatch(ids));
                    },
                    onCancel: _exitSelectionMode,
                  ),
                Expanded(
                  // Filter keystrokes rebuild only this list.
                  child: ListenableBuilder(
                    listenable: ctrl.sidebarFilterQuery,
                    builder: (context, _) => ScrollEdgeFade(
                      key: ValueKey<SidebarTab>(ctrl.sidebarTab),
                      fadeColor: theme.bgSurface,
                      child: switch (ctrl.sidebarTab) {
                        SidebarTab.assistant => SingleChildScrollView(
                          padding: kSidebarListPadding,
                          child: _buildAssistantsList(theme, l10n, ctrl),
                        ),
                        SidebarTab.chat => _buildGroupedChatsList(
                          theme,
                          l10n,
                          ctrl,
                          ctrl.filteredThreads,
                          emptyText: l10n.t(L10nKey.sidebarEmptyFiltered),
                          withProjects: true,
                        ),
                        SidebarTab.pinned => _buildPinnedCombinedList(
                          theme,
                          l10n,
                          ctrl,
                        ),
                      },
                    ),
                  ),
                ),
                const FolioDivider(),
                _buildQuietFooter(theme, l10n, ctrl),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBrandHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 8, 10),
      child: Row(
        children: [
          EngravedIcon(
            assetPath: 'assets/icons/bistre_icon.vec',
            semanticsLabel: l10n.t(L10nKey.appTitle),
            size: 22,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: InkText(
              l10n.t(L10nKey.appTitle),
              role: InkTextRole.titleMedium,
            ),
          ),
          BistreIconButton(
            icon: BistreUiIcon.newChat,
            size: 16,
            dimension: 30,
            color: theme.inkPrimary,
            semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
            onPressed: () {
              ctrl.setSidebarTab(SidebarTab.chat);
              unawaited(ctrl.createNewFolio());
              widget.onSelectThreadComplete();
            },
          ),
          // The phone drawer has no header behind it, so it keeps its own close button; the
          // docked sidebar is toggled only from the chat header.
          if (widget.onCloseSidebar case final close?)
            BistreIconButton(
              icon: BistreUiIcon.sidebar,
              size: 15,
              dimension: 30,
              semanticsLabel: l10n.t(L10nKey.sidebarToggle),
              onPressed: close,
            ),
        ],
      ),
    );
  }

  Widget _buildAssistantsList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final canDelete = ctrl.assistants.length > 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final assistant in ctrl.assistants)
          AssistantListTile(
            assistant: assistant,
            isSelected: ctrl.activeAssistantId == assistant.id,
            canDelete: canDelete,
            onTap: () {
              unawaited(ctrl.selectAssistant(assistant.id));
              widget.onSelectThreadComplete();
            },
            onEdit: () =>
                _closeThen(() => ctrl.openAssistantEditor(assistant.id)),
            onDelete: canDelete
                ? () => unawaited(ctrl.deleteAssistant(assistant.id))
                : null,
          ),
        const SizedBox(height: 10),
        EngravedButton(
          label: l10n.t(L10nKey.sidebarAssistantNew),
          compact: true,
          leading: BistreIcon(
            BistreUiIcon.plus,
            size: 13,
            color: theme.accentBrass,
          ),
          onPressed: () => _closeThen(ctrl.openAssistantEditor),
        ),
      ],
    );
  }

  Widget _buildPinnedCombinedList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final pinnedThreads = ctrl.pinnedThreads;
    final pinnedNodes = ctrl.pinnedNodes;
    if (pinnedThreads.isEmpty && pinnedNodes.isEmpty) {
      return _buildEmptyListState(
        theme,
        icon: BistreUiIcon.pin,
        emptyText: l10n.t(L10nKey.sidebarPinnedEmpty),
      );
    }
    final items = <PinnedSidebarEntry>[
      if (pinnedThreads.isNotEmpty) ...[
        const PinnedSidebarHeader(isReplies: false, isFirst: true),
        for (final t in pinnedThreads) PinnedSidebarThread(t),
      ],
      if (pinnedNodes.isNotEmpty) ...[
        PinnedSidebarHeader(isReplies: true, isFirst: pinnedThreads.isEmpty),
        for (final n in pinnedNodes) PinnedSidebarNode(n),
      ],
    ];
    return ListView.builder(
      padding: kSidebarListPadding,
      scrollCacheExtent: const ScrollCacheExtent.pixels(160),
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return switch (item) {
          PinnedSidebarHeader(isReplies: false) => Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 10, 4),
            child: InkText(
              l10n.t(L10nKey.sidebarTabChat),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          ),
          PinnedSidebarHeader(isReplies: true) => Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              10,
              item.isFirst ? 4 : 12,
              10,
              4,
            ),
            child: Row(
              children: [
                Expanded(
                  child: InkText(
                    l10n.t(L10nKey.chatPinnedRepliesTitle),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                ),
                EngravedButton(
                  label: l10n.t(L10nKey.chatPinnedRepliesOpen),
                  compact: true,
                  onPressed: ctrl.togglePinnedPanel,
                ),
              ],
            ),
          ),
          PinnedSidebarThread(:final thread) => _buildThreadRow(
            theme,
            l10n,
            ctrl,
            thread,
            subtitle: sidebarAssistantSubtitle(ctrl, thread),
          ),
          PinnedSidebarNode(:final node) => Padding(
            padding: const EdgeInsetsDirectional.only(bottom: 4),
            // A pinned reply opens at that exact message.
            child: BistreInteractive(
              semanticsLabel: plainPreview(node.content),
              onTap: () => _closeThen(
                () => unawaited(ctrl.revealNode(node.threadId, node.id)),
              ),
              builder: (_, hovered, focused) => DecoratedBox(
                decoration: BoxDecoration(
                  color: hovered ? theme.hoverTint : theme.bgCanvas,
                  borderRadius: BistreRadius.control,
                  border: Border.all(
                    color: focused ? theme.accentBrass : theme.borderHairline,
                    width: focused ? 1.5 : 1,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 10, 7),
                  child: Row(
                    children: [
                      BistreIcon(
                        BistreUiIcon.pinFilled,
                        size: 11,
                        color: theme.accentBrass,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: InkText(
                          node.content.replaceAll('\n', ' ').trim(),
                          role: InkTextRole.captionMeta,
                          color: theme.inkPrimary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        };
      },
    );
  }

  Widget _buildEmptyListState(
    BistreThemeData theme, {
    required BistreUiIcon icon,
    required String emptyText,
  }) {
    return SingleChildScrollView(
      padding: kSidebarListPadding,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 14,
          vertical: 36,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BistreIcon(
              icon,
              size: 20,
              color: theme.inkMuted.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 8),
            InkText(
              emptyText,
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGroupedChatsList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<EngineThread> threads, {
    required String emptyText,
    bool withProjects = false,
  }) {
    final entries = _entriesCache.resolve(
      ctrl: ctrl,
      threads: threads,
      collapsedProjects: _collapsedProjects,
      withProjects: withProjects,
      selectionSig: Object.hash(_selectionMode, _selectedThreadIds.length),
    );
    if (entries.isEmpty) {
      return _buildEmptyListState(
        theme,
        icon: BistreUiIcon.chat,
        emptyText: emptyText,
      );
    }

    return ListView.builder(
      padding: kSidebarListPadding,
      scrollCacheExtent: const ScrollCacheExtent.pixels(160),
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        return switch (entry) {
          ChatListHeader(:final labelKey, :final isFirst) => Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              10,
              isFirst ? 4 : 12,
              10,
              4,
            ),
            child: InkText(
              l10n.t(labelKey),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          ),
          ChatListProjectsHeader() => Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 0, 2),
            child: Row(
              children: [
                Expanded(
                  child: InkText(
                    l10n.t(L10nKey.settingsTabProjects),
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                  ),
                ),
                BistreIconButton(
                  icon: BistreUiIcon.plus,
                  size: 12,
                  dimension: 24,
                  semanticsLabel: l10n.t(L10nKey.settingsProjectsNew),
                  onPressed: () => _closeThen(() => ctrl.openProjectEditor('')),
                ),
              ],
            ),
          ),
          ChatListProject(:final project, :final isCollapsed) =>
            ProjectHeaderRow(
              project: project,
              isCollapsed: isCollapsed,
              onToggle: () => setState(() {
                if (!_collapsedProjects.remove(project.id)) {
                  _collapsedProjects.add(project.id);
                }
              }),
              onNewChat: () {
                unawaited(ctrl.createChatInProject(project.id));
                widget.onSelectThreadComplete();
              },
              onEdit: () =>
                  _closeThen(() => ctrl.openProjectEditor(project.id)),
            ),
          ChatListThread(:final thread, :final inProject) => Padding(
            padding: EdgeInsetsDirectional.only(start: inProject ? 14 : 0),
            child: _buildThreadRow(
              theme,
              l10n,
              ctrl,
              thread,
              subtitle: sidebarAssistantSubtitle(ctrl, thread),
            ),
          ),
        };
      },
    );
  }

  Widget _buildThreadRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread thread, {
    String? subtitle,
  }) {
    final isSelected = ctrl.activeThread?.id == thread.id;
    final isRenaming = _renamingThreadId == thread.id;
    final isConfirmingDelete = _pendingDeleteThreadId == thread.id;

    if (isRenaming) {
      return Padding(
        padding: const EdgeInsetsDirectional.only(bottom: 4),
        child: Row(
          children: [
            Expanded(
              child: QuillInput(
                controller: _renameController,
                focusNode: _renameFocus,
                placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
                maxLines: 1,
                compact: true,
                onSubmitted: () => _commitRename(thread.id),
              ),
            ),
            const SizedBox(width: 4),
            BistreIconButton(
              icon: BistreUiIcon.check,
              size: 14,
              dimension: 28,
              color: theme.statusOk,
              semanticsLabel: l10n.t(L10nKey.threadSave),
              onPressed: () => _commitRename(thread.id),
            ),
            BistreIconButton(
              icon: BistreUiIcon.close,
              size: 14,
              dimension: 28,
              semanticsLabel: l10n.t(L10nKey.threadCancel),
              onPressed: () => setState(() => _renamingThreadId = null),
            ),
          ],
        ),
      );
    }

    return ThreadListTile(
      thread: thread,
      runState: ctrl.threadRunState(thread.id),
      isSelected: isSelected,
      isConfirmingDelete: isConfirmingDelete,
      isGeneratingTitle: ctrl.isGeneratingTitle(thread.id),
      subtitle: subtitle,
      selectionMode: _selectionMode,
      isChecked: _selectedThreadIds.contains(thread.id),
      onTap: () {
        if (_selectionMode) {
          _toggleThreadSelected(thread.id);
          return;
        }
        setState(() => _pendingDeleteThreadId = null);
        unawaited(ctrl.selectThread(thread.id));
        widget.onSelectThreadComplete();
      },
      onTogglePin: () => unawaited(ctrl.togglePinThread(thread.id)),
      onMoveToProject: () =>
          _openProjectPicker(<String>[thread.id], ctrl.projectOf(thread)?.id),
      onRename: () => _beginRename(thread),
      onRegenerateTitle: () => unawaited(ctrl.regenerateThreadTitle(thread.id)),
      // Off (default): delete at once, restorable from the 8 s Undo toast. On (Settings >
      // Appearance): the first click asks, the second deletes.
      onRequestDelete: () {
        if (ctrl.uiPrefs.confirmBeforeDeletingChat && !isConfirmingDelete) {
          setState(() => _pendingDeleteThreadId = thread.id);
          return;
        }
        setState(() => _pendingDeleteThreadId = null);
        unawaited(ctrl.deleteThread(thread.id));
      },
    );
  }

  /// Minimal, calm single-row footer: zero repeated `Add API Key` clutter.
  Widget _buildQuietFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final themeIcon = ctrl.isDark ? BistreUiIcon.sun : BistreUiIcon.moon;

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 10, 10),
      child: Row(
        children: [
          if (ctrl.profileAvatarPath.isNotEmpty) ...[
            UserAvatarThumb(path: ctrl.profileAvatarPath, size: 24),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: QuietSidebarAction(
              icon: BistreUiIcon.settings,
              label: l10n.t(L10nKey.sidebarSettings),
              selected: ctrl.settingsOpen,
              onTap: () => _closeThen(ctrl.openSettings),
            ),
          ),
          if (widget.onCloseSidebar != null) ...[
            const SizedBox(width: 4),
            BistreIconButton(
              icon: BistreUiIcon.server,
              size: 15,
              dimension: 32,
              active: ctrl.studioPaneOpen,
              semanticsLabel: l10n.t(L10nKey.studioTitle),
              onPressed: () => _closeThen(ctrl.toggleStudioPane),
            ),
          ],
          const SizedBox(width: 4),
          BistreIconButton(
            icon: themeIcon,
            size: 15,
            dimension: 32,
            semanticsLabel: ctrl.isDark
                ? l10n.t(L10nKey.shellThemeDay)
                : l10n.t(L10nKey.shellThemeNight),
            onPressed: ctrl.toggleTheme,
          ),
        ],
      ),
    );
  }

  Widget _buildTabSwitch(
    FolioController ctrl,
    BistreLocalizationController l10n, {
    required bool expand,
  }) => BistreSegmentedControl<SidebarTab>(
    expand: expand,
    selected: ctrl.sidebarTab,
    onSelected: ctrl.setSidebarTab,
    options: <BistreSegmentedOption<SidebarTab>>[
      BistreSegmentedOption<SidebarTab>(
        value: SidebarTab.assistant,
        label: l10n.t(L10nKey.sidebarTabAssistant),
      ),
      BistreSegmentedOption<SidebarTab>(
        value: SidebarTab.chat,
        label: l10n.t(L10nKey.sidebarTabChat),
      ),
      BistreSegmentedOption<SidebarTab>(
        value: SidebarTab.pinned,
        label: l10n.t(L10nKey.sidebarTabPinned),
      ),
    ],
  );
}
