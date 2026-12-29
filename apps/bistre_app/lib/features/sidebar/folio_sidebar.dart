import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/layout/bistre_safe_area.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'assistant_directory_pane.dart';
import 'assistant_editor_dialog.dart';
import 'folio_sidebar_bulk_bar.dart';
import 'folio_sidebar_controls.dart';
import 'folio_sidebar_rows.dart';
import 'folio_sidebar_sections.dart';

export 'folio_sidebar_controls.dart'
    show
        SidebarBrowseMode,
        SidebarBulkSelectMode,
        SidebarDeleteConfirmMode,
        SidebarInteractionMode,
        SidebarRenameMode;

/// Unified 268 dp Warm Studio Atelier sidebar rail with exhaustive
/// [SidebarInteractionMode] state machine.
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
  final _filterController = TextEditingController();
  final _renameController = TextEditingController();
  final _filterFocus = FocusNode();
  final _renameFocus = FocusNode();
  final _scopeMenu = FolioOverlayController();
  final _scopeMenuLink = LayerLink();
  final _scopeMenuKey = GlobalKey(debugLabel: 'sidebar_scope_anchor');
  final _threadFocusNodes = KeyedFocusNodes('sidebar_thread');
  final _kineticThreadIds = <String>{};

  SidebarInteractionMode _mode = const SidebarBrowseMode();
  bool _filterFocused = false, _hasFilter = false;
  List<SidebarChatEntry> _dateEntries = const <SidebarChatEntry>[];
  SidebarTab? _lastTab;
  SidebarThreadScope? _lastScope;
  double _tabSlideDir = 1.0;
  bool? _lastShowDates;

  @override
  void initState() {
    super.initState();
    _filterFocus.addListener(_onFilterFocus);
    _filterController.text = widget.controller.sidebarFilter;
    _hasFilter = _filterController.text.isNotEmpty;
    _attachControllerListeners(widget.controller);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    _recomputeSidebarState();
  }

  bool _onHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != LogicalKeyboardKey.escape) return false;
    if (_scopeMenu.openListenable.value) return false;
    final (next, handled) = _mode.handleEscape();
    if (!handled) return false;
    setState(() => _mode = next);
    return true;
  }

  void _attachControllerListeners(FolioController ctrl) {
    ctrl.sidebarFilterQuery.addListener(_onFilterQuery);
    ctrl.threadStore.addListener(_recomputeSidebarState);
    ctrl.prefs.addListener(_onSidebarPrefsChanged);
  }

  void _detachControllerListeners(FolioController ctrl) {
    ctrl.sidebarFilterQuery.removeListener(_onFilterQuery);
    ctrl.threadStore.removeListener(_recomputeSidebarState);
    ctrl.prefs.removeListener(_onSidebarPrefsChanged);
  }

  @override
  void didUpdateWidget(covariant FolioSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _detachControllerListeners(oldWidget.controller);
      _attachControllerListeners(widget.controller);
      _filterController.text = widget.controller.sidebarFilter;
      _hasFilter = _filterController.text.isNotEmpty;
      _recomputeSidebarState();
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _detachControllerListeners(widget.controller);
    _filterFocus.removeListener(_onFilterFocus);
    _filterController.dispose();
    _filterFocus.dispose();
    _renameController.dispose();
    _renameFocus.dispose();
    _threadFocusNodes.dispose();
    super.dispose();
  }

  void _recomputeSidebarState() {
    final ctrl = widget.controller;
    if (_lastTab != null && _lastTab != ctrl.sidebarTab) {
      _tabSlideDir = ctrl.sidebarTab.index >= _lastTab!.index ? 1.0 : -1.0;
    }
    _lastTab = ctrl.sidebarTab;
    _lastScope = ctrl.sidebarThreadScope;
    _lastShowDates = ctrl.uiPrefs.showChatListDates;
    final visibleIds = {for (final t in _visibleThreadsForTab(ctrl)) t.id};
    _threadFocusNodes.prune(visibleIds);
    final allLoadedIds = {for (final t in ctrl.threads) t.id};
    _mode = _mode.pruneMissing(allLoadedIds);
    _dateEntries = ctrl.sidebarTab == SidebarTab.chat
        ? buildSidebarDateEntries(
            ctrl.filteredThreads,
            now: ctrl.now(),
            showDates: ctrl.uiPrefs.showChatListDates,
            isFiltering: ctrl.sidebarFilter.trim().isNotEmpty,
            archivedThreadIds: ctrl.threadStore.archivedThreadIds,
          )
        : const <SidebarChatEntry>[];
  }

  void _onSidebarPrefsChanged() {
    final ctrl = widget.controller;
    if (ctrl.sidebarTab == _lastTab &&
        ctrl.sidebarThreadScope == _lastScope &&
        ctrl.uiPrefs.showChatListDates == _lastShowDates) {
      return;
    }
    if (ctrl.sidebarTab == SidebarTab.assistant && _mode.isSelectionMode) {
      _mode = const SidebarBrowseMode();
    }
    _recomputeSidebarState();
  }

  void _onFilterQuery() {
    final q = widget.controller.sidebarFilter;
    if (!_filterFocus.hasFocus && _filterController.text != q) {
      _filterController.text = q;
    }
    _recomputeSidebarState();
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

  void _exitSelectionMode() {
    if (!_mode.isSelectionMode) return;
    setState(() => _mode = const SidebarBrowseMode());
  }

  void _handleThreadTap(FolioController ctrl, EngineThread thread) {
    final kb = HardwareKeyboard.instance;
    if (kb.isShiftPressed) {
      final visibleIds = [for (final t in _visibleThreadsForTab(ctrl)) t.id];
      setState(
        () => _mode = _mode.selectRange(
          visibleIds,
          thread.id,
          activeThreadId: ctrl.activeThread?.id,
        ),
      );
      return;
    }
    if (kb.isMetaPressed || kb.isControlPressed || _mode.isSelectionMode) {
      setState(() => _mode = _mode.toggleBulkSelection(thread.id));
      return;
    }
    if (_mode is SidebarDeleteConfirmMode) {
      setState(() => _mode = const SidebarBrowseMode());
    }
    unawaited(ctrl.selectThread(thread.id));
    widget.onSelectThreadComplete();
  }

  void _markKinetic(Iterable<String> threadIds) {
    _kineticThreadIds
      ..clear()
      ..addAll(threadIds);
  }

  void _runBulkPin(FolioController ctrl, {required bool allPinned}) {
    final ids = _mode.selectedIds.toList(growable: false);
    if (ids.isEmpty) return;
    _markKinetic(ids);
    setState(() => _mode = _mode.withBulkConfirmDelete(false));
    unawaited(ctrl.threadController.setThreadsPinned(ids, pinned: !allPinned));
  }

  void _runBulkArchive(FolioController ctrl, {required bool allArchived}) {
    final ids = _mode.selectedIds.toList(growable: false);
    if (ids.isEmpty) return;
    _markKinetic(ids);
    unawaited(
      ctrl.threadController.setThreadsArchived(ids, archived: !allArchived),
    );
    _exitSelectionMode();
  }

  void _runBulkDelete(FolioController ctrl) {
    final ids = _mode.selectedIds.toList(growable: false);
    if (ids.isEmpty) return;
    if (!_mode.isBulkConfirmDelete) {
      setState(() => _mode = _mode.withBulkConfirmDelete(true));
      return;
    }
    _exitSelectionMode();
    unawaited(ctrl.threadController.deleteThreadsBulk(ids));
  }

  void _beginRename(EngineThread thread) {
    _renameController.value = TextEditingValue(
      text: thread.title,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: thread.title.length,
      ),
    );
    setState(() => _mode = SidebarRenameMode(thread.id));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _mode.renamingThreadId == thread.id) {
        _renameFocus.requestFocus();
      }
    });
  }

  void _finishRename(String threadId, {required bool commit}) {
    final text = _renameController.text.trim();
    setState(() => _mode = const SidebarBrowseMode());
    restoreFocusNextFrame(_threadFocusNodes.nodeFor(threadId));
    if (commit && text.isNotEmpty) {
      unawaited(
        widget.controller.threadController.renameThread(threadId, text),
      );
    }
  }

  void _closeThen(VoidCallback action) {
    widget.onCloseSidebar?.call();
    action();
  }

  List<EngineThread> _visibleThreadsForTab(FolioController ctrl) =>
      switch (ctrl.sidebarTab) {
        SidebarTab.chat => ctrl.filteredThreads,
        SidebarTab.pinned => ctrl.pinnedThreads,
        SidebarTab.assistant => const <EngineThread>[],
      };

  void _openAssistantEditor(FolioController ctrl, {EngineAssistant? initial}) {
    unawaited(
      pushBistreModal(
        context,
        (onClose) => AssistantEditorDialog(
          controller: ctrl,
          initial: initial,
          onClose: onClose,
        ),
      ),
    );
  }

  Future<void> _confirmDeleteAssistant(
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineAssistant assistant,
  ) async {
    final confirmed = await showBistreConfirmDialog(
      context,
      title: l10n.t(L10nKey.settingsAssistantsDeleteAction),
      message: l10n.t(L10nKey.settingsAssistantsDeleteNamed, {
        'name': assistant.name,
      }),
      confirmLabel: l10n.t(L10nKey.settingsAssistantsDeleteAction),
      cancelLabel: l10n.t(L10nKey.threadCancel),
      reduceMotionOverride: ctrl.reduceMotionOverride,
    );
    if (!mounted || !confirmed) return;
    await ctrl.assistantCatalogController.deleteAssistant(assistant.id);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    return SizedBox(
      width:
          widget.width ?? textScaledWidth(context, BistreSpacing.sidebarWidth),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (_mode.isSelectionMode &&
              event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape &&
              !(node.context
                      ?.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>()
                      ?.active ??
                  false)) {
            _exitSelectionMode();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: ColoredBox(
          color: theme.bgSurface,
          child: BistreSafeArea(
            end: false,
            includeKeyboard: widget.onCloseSidebar != null,
            child: bistreColumn([
              buildSidebarBrandHeader(
                context,
                theme,
                l10n,
                onNewChat: () {
                  ctrl.setSidebarTab(SidebarTab.chat);
                  unawaited(ctrl.createNewFolio());
                  widget.onSelectThreadComplete();
                },
                onCloseSidebar: widget.onCloseSidebar,
              ),
              BistreSpacing.steb(12, 0, 12, 8).pad(_buildTabSwitch(ctrl, l10n)),
              if (ctrl.sidebarTab != SidebarTab.assistant) ...[
                buildSidebarSearchBar(
                  context,
                  theme,
                  l10n,
                  ctrl,
                  filterController: _filterController,
                  filterFocus: _filterFocus,
                  filterFocused: _filterFocused,
                  hasFilter: _hasFilter,
                  selectionMode: _mode.isSelectionMode,
                  scopeMenu: _scopeMenu,
                  scopeMenuLink: _scopeMenuLink,
                  scopeMenuKey: _scopeMenuKey,
                  onClearFilter: _clearFilter,
                  onToggleSelectionMode: () =>
                      setState(() => _mode = _mode.toggleSelectionMode()),
                ),
                if (ctrl.sidebarTab == SidebarTab.chat &&
                    ctrl.sidebarThreadScope != SidebarThreadScope.active)
                  buildSidebarScopeBanner(theme, l10n, ctrl),
              ],
              ListenableBuilder(
                listenable: ctrl.sidebarList,
                builder: (context, _) => FolioSwitchTransition(
                  transitionKey: ctrl.sidebarTab,
                  beginOffset: Offset(0.03 * _tabSlideDir, 0),
                  beginOpacity: 0.15,
                  duration: BistreMotion.arriving,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  child: ScrollEdgeFade(
                    key: ValueKey<SidebarTab>(ctrl.sidebarTab),
                    fadeColor: theme.bgSurface,
                    child: switch (ctrl.sidebarTab) {
                      SidebarTab.assistant => AssistantDirectoryPane(
                        controller: ctrl,
                        onSelectAssistant: (assistant) {
                          unawaited(
                            ctrl.assistantCatalogController.selectAssistant(
                              assistant.id,
                            ),
                          );
                          widget.onSelectThreadComplete();
                        },
                        onCreateAssistant: () => _openAssistantEditor(ctrl),
                        onEditAssistant: (assistant) =>
                            _openAssistantEditor(ctrl, initial: assistant),
                        onDeleteAssistant: (assistant) => unawaited(
                          _confirmDeleteAssistant(l10n, ctrl, assistant),
                        ),
                      ),
                      SidebarTab.chat => _buildGroupedChatsList(
                        theme,
                        l10n,
                        ctrl,
                      ),
                      SidebarTab.pinned => SidebarPinnedList(
                        ctrl: ctrl,
                        buildThreadRow: (thread) => _buildThreadRow(
                          theme,
                          l10n,
                          ctrl,
                          thread,
                          subtitle: sidebarAssistantSubtitle(ctrl, thread),
                          inPinnedGroup: true,
                        ),
                        onCloseThen: _closeThen,
                      ),
                    },
                  ),
                ),
              ).exp,
              if (_mode.isSelectionMode) _buildBulkActionBar(ctrl),
              sidebarQuietFooter(
                theme,
                l10n,
                ctrl: ctrl,
                showStudioButton: widget.onCloseSidebar != null,
                onCloseThen: _closeThen,
              ),
            ], max: true),
          ),
        ),
      ),
    );
  }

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
      onTogglePin: () => _runBulkPin(ctrl, allPinned: allPinned),
      onToggleArchive: () => _runBulkArchive(ctrl, allArchived: allArchived),
      onRequestDelete: () => _runBulkDelete(ctrl),
      onCancelDelete: () =>
          setState(() => _mode = _mode.withBulkConfirmDelete(false)),
      onClear: _exitSelectionMode,
    );
  }

  Widget _buildGroupedChatsList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final entries = _dateEntries;
    if (entries.isEmpty) {
      return SidebarEmptyListState(
        icon: _hasFilter ? BistreUiIcon.search : BistreUiIcon.chat,
        emptyText: l10n.t(L10nKey.sidebarEmptyFiltered),
        showTopRule: _hasFilter,
        actionLabel: _hasFilter
            ? l10n.t(L10nKey.settingsClearSearch)
            : l10n.t(L10nKey.sidebarNewFolio),
        actionKey: ValueKey<String>(
          _hasFilter ? 'sidebar_empty_clear_filter' : 'sidebar_empty_new_chat',
        ),
        onAction: _hasFilter
            ? _clearFilter
            : () {
                unawaited(ctrl.createNewFolio());
                widget.onSelectThreadComplete();
              },
      );
    }

    final now = ctrl.now();
    final showMoreSkeleton = ctrl.loadingMoreThreads;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.metrics.extentAfter < 240 &&
            ctrl.hasMoreThreads &&
            !ctrl.loadingMoreThreads) {
          unawaited(ctrl.threadController.loadMoreThreads());
        }
        return false;
      },
      child: ListView.builder(
        padding: kSidebarListPadding,
        scrollCacheExtent: const ScrollCacheExtent.pixels(160),
        addAutomaticKeepAlives: false,
        itemCount: entries.length + (showMoreSkeleton ? 1 : 0),
        itemBuilder: (context, index) {
          if (index == entries.length && showMoreSkeleton) {
            return BistreSpacing.steb(10, 8, 10, 8).pad(
              FolioLoadingShimmer(
                lines: 2,
                variant: FolioSkeletonVariant.compactSection,
                reduceMotionOverride: ctrl.reduceMotionOverride,
              ),
            );
          }
          if (index >= entries.length - 4 &&
              ctrl.hasMoreThreads &&
              !ctrl.loadingMoreThreads) {
            unawaited(ctrl.threadController.loadMoreThreads());
          }
          return switch (entries[index]) {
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
                  theme,
                  l10n,
                  ctrl,
                  thread,
                  subtitle: sidebarAssistantSubtitle(ctrl, thread),
                  inPinnedGroup: inPinnedGroup,
                  isArchived: isArchived,
                  now: now,
                );
                return !_kineticThreadIds.contains(thread.id)
                    ? row
                    : SidebarKineticEntry(
                        key: ValueKey<String>(
                          '${isArchived ? 'arch' : (inPinnedGroup ? 'pin' : 'rec')}:${thread.id}',
                        ),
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
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread thread, {
    String? subtitle,
    bool inPinnedGroup = false,
    bool isArchived = false,
    DateTime? now,
  }) {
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
    return ThreadListTile(
      thread: thread,
      focusNode: _threadFocusNodes.nodeFor(thread.id),
      runState: ctrl.agentRunController.threadRunState(thread.id),
      isSelected: ctrl.activeThread?.id == thread.id,
      isConfirmingDelete: isConfirmingDelete,
      isGeneratingTitle: ctrl.sessionOpsController.isGeneratingTitle(thread.id),
      selectionMode: _mode.isSelectionMode,
      isBulkSelected: _mode.selectedIds.contains(thread.id),
      isArchived: isArchived || ctrl.isThreadArchived(thread.id),
      searchQuery: ctrl.sidebarFilter,
      subtitle: subtitle,
      timestampLabel: formatSidebarTimestamp(
        thread.updatedAtMs,
        now: now ?? ctrl.now(),
        l10n: l10n,
      ),
      inPinnedGroup: inPinnedGroup,
      confirmBeforeDelete: ctrl.uiPrefs.confirmBeforeDeletingChat,
      onCancelDelete: isConfirmingDelete
          ? () => setState(() => _mode = const SidebarBrowseMode())
          : null,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onTap: () => _handleThreadTap(ctrl, thread),
      onToggleBulkSelect: () =>
          setState(() => _mode = _mode.toggleBulkSelection(thread.id)),
      onEnterSelectionMode: () =>
          setState(() => _mode = _mode.enterSelectionWith(thread.id)),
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
          setState(() => _mode = SidebarDeleteConfirmMode(thread.id));
          return;
        }
        setState(() => _mode = const SidebarBrowseMode());
        unawaited(ctrl.threadController.deleteThread(thread.id));
      },
    );
  }

  Widget _buildTabSwitch(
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
}
