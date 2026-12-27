import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/bistre_safe_area.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/context_menu.dart';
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
import 'folio_sidebar_rows.dart';
import 'folio_sidebar_sections.dart';

/// Calm `268px` Warm Studio Atelier left rail:
/// - Clean Brand header + `New chat` button + sidebar collapse
/// - Clean 3-tab switch: `Assistant | Chat | Pinned`
/// - Chats grouped by date (`Today`, `Yesterday`, `Previous 7 days`, `Older`)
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
  final TextEditingController _renameController = TextEditingController();
  final FocusNode _filterFocus = FocusNode(), _renameFocus = FocusNode();
  bool _filterFocused = false, _hasFilter = false;
  bool _selectionMode = false, _bulkConfirmDelete = false;
  final Set<String> _selectedThreadIds = <String>{};
  final Set<String> _kineticThreadIds = <String>{};
  String? _renamingThreadId, _pendingDeleteThreadId, _selectionAnchorId;
  final FolioOverlayController _scopeMenu = FolioOverlayController();
  final LayerLink _scopeMenuLink = LayerLink();
  final GlobalKey _scopeMenuKey = GlobalKey(debugLabel: 'sidebar_scope_anchor');
  final KeyedFocusNodes _threadFocusNodes = KeyedFocusNodes('sidebar_thread');
  List<SidebarChatEntry> _dateEntries = const <SidebarChatEntry>[];
  SidebarTab? _lastTab;
  SidebarThreadScope? _lastScope;
  double _tabSlideDir = 1.0;
  bool? _lastShowDates;

  @override
  void initState() {
    super.initState();
    _filterFocus.addListener(_onFilterFocus);
    // A filter that is on shows its words in the field (a reopened drawer included).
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
    if (_renamingThreadId != null) return false;
    if (!_selectionMode && _selectedThreadIds.isEmpty) return false;
    if (_bulkConfirmDelete) {
      setState(() => _bulkConfirmDelete = false);
      return true;
    }
    _exitSelectionMode();
    return true;
  }

  void _attachControllerListeners(FolioController ctrl) {
    ctrl.sidebarFilterQuery.addListener(_onFilterQuery);
    ctrl.threadStore.addListener(_onSidebarThreadsChanged);
    ctrl.prefs.addListener(_onSidebarPrefsChanged);
  }

  void _detachControllerListeners(FolioController ctrl) {
    ctrl.sidebarFilterQuery.removeListener(_onFilterQuery);
    ctrl.threadStore.removeListener(_onSidebarThreadsChanged);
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
    _selectedThreadIds.removeWhere((id) => !allLoadedIds.contains(id));
    if (_selectedThreadIds.isEmpty) _bulkConfirmDelete = false;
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

  void _onSidebarThreadsChanged() => _recomputeSidebarState();

  void _onSidebarPrefsChanged() {
    final ctrl = widget.controller;
    if (ctrl.sidebarTab != _lastTab ||
        ctrl.sidebarThreadScope != _lastScope ||
        ctrl.uiPrefs.showChatListDates != _lastShowDates) {
      if (ctrl.sidebarTab == SidebarTab.assistant && _selectionMode) {
        _selectionMode = false;
        _selectedThreadIds.clear();
        _bulkConfirmDelete = false;
      }
      _recomputeSidebarState();
    }
  }

  /// A filter set or cleared elsewhere reaches the field; typing in it is never overwritten.
  void _onFilterQuery() {
    final q = widget.controller.sidebarFilter;
    if (!_filterFocus.hasFocus && _filterController.text != q) {
      _filterController.text = q;
    }
    _recomputeSidebarState();
    // Only the clear button depends on it: rebuild when it appears or goes, not per key.
    if (_hasFilter != q.isNotEmpty) setState(() => _hasFilter = q.isNotEmpty);
  }

  void _clearFilter() {
    _filterController.clear();
    widget.controller.setSidebarFilter('');
  }

  void _toggleSelectionMode() {
    setState(() {
      _selectionMode = !_selectionMode;
      _bulkConfirmDelete = false;
      if (!_selectionMode) {
        _selectedThreadIds.clear();
        _selectionAnchorId = null;
      }
    });
  }

  void _exitSelectionMode() {
    if (!_selectionMode && _selectedThreadIds.isEmpty) return;
    setState(() {
      _selectionMode = false;
      _bulkConfirmDelete = false;
      _selectedThreadIds.clear();
      _selectionAnchorId = null;
    });
  }

  void _enterSelectionWith(String threadId) {
    setState(() {
      _selectionMode = true;
      _bulkConfirmDelete = false;
      _pendingDeleteThreadId = null;
      _selectedThreadIds.add(threadId);
      _selectionAnchorId = threadId;
    });
  }

  void _toggleBulkSelection(String threadId) {
    setState(() {
      _selectionMode = true;
      _bulkConfirmDelete = false;
      if (!_selectedThreadIds.remove(threadId)) {
        _selectedThreadIds.add(threadId);
      }
      _selectionAnchorId = threadId;
    });
  }

  void _selectRangeTo(FolioController ctrl, String threadId) {
    final visible = _visibleThreadsForTab(ctrl);
    final targetIdx = visible.indexWhere((t) => t.id == threadId);
    if (targetIdx < 0) return;
    final anchorId = _selectionAnchorId ?? ctrl.activeThread?.id;
    final anchorIdx = anchorId == null
        ? targetIdx
        : visible.indexWhere((t) => t.id == anchorId);
    final start = anchorIdx < 0
        ? targetIdx
        : (anchorIdx < targetIdx ? anchorIdx : targetIdx);
    final end = anchorIdx < 0
        ? targetIdx
        : (anchorIdx > targetIdx ? anchorIdx : targetIdx);
    setState(() {
      _selectionMode = true;
      _bulkConfirmDelete = false;
      _pendingDeleteThreadId = null;
      for (var i = start; i <= end; i++) {
        _selectedThreadIds.add(visible[i].id);
      }
      _selectionAnchorId = threadId;
    });
  }

  void _handleThreadTap(FolioController ctrl, EngineThread thread) {
    final kb = HardwareKeyboard.instance;
    if (kb.isShiftPressed) {
      _selectRangeTo(ctrl, thread.id);
      return;
    }
    if (kb.isMetaPressed || kb.isControlPressed) {
      _toggleBulkSelection(thread.id);
      return;
    }
    if (_selectionMode) {
      _toggleBulkSelection(thread.id);
      return;
    }
    setState(() => _pendingDeleteThreadId = null);
    unawaited(ctrl.selectThread(thread.id));
    widget.onSelectThreadComplete();
  }

  void _markKinetic(Iterable<String> threadIds) {
    _kineticThreadIds
      ..clear()
      ..addAll(threadIds);
  }

  void _runBulkPin(FolioController ctrl, {required bool allPinned}) {
    final ids = _selectedThreadIds.toList(growable: false);
    if (ids.isEmpty) return;
    _markKinetic(ids);
    setState(() => _bulkConfirmDelete = false);
    unawaited(ctrl.threadController.setThreadsPinned(ids, pinned: !allPinned));
  }

  void _runBulkArchive(FolioController ctrl, {required bool allArchived}) {
    final ids = _selectedThreadIds.toList(growable: false);
    if (ids.isEmpty) return;
    _markKinetic(ids);
    unawaited(
      ctrl.threadController.setThreadsArchived(ids, archived: !allArchived),
    );
    _exitSelectionMode();
  }

  void _runBulkDelete(FolioController ctrl) {
    if (_selectedThreadIds.isEmpty) return;
    if (!_bulkConfirmDelete) {
      setState(() => _bulkConfirmDelete = true);
      return;
    }
    final ids = _selectedThreadIds.toList(growable: false);
    _exitSelectionMode();
    unawaited(ctrl.threadController.deleteThreadsBulk(ids));
  }

  void _onFilterFocus() {
    if (_filterFocused != _filterFocus.hasFocus) {
      setState(() => _filterFocused = _filterFocus.hasFocus);
    }
  }

  void _beginRename(EngineThread thread) {
    _renameController.value = TextEditingValue(
      text: thread.title,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: thread.title.length,
      ),
    );
    setState(() {
      _pendingDeleteThreadId = null;
      _renamingThreadId = thread.id;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _renamingThreadId == thread.id) {
        _renameFocus.requestFocus();
      }
    });
  }

  void _finishRename(String threadId, {required bool commit}) {
    final text = _renameController.text.trim();
    setState(() => _renamingThreadId = null);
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
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;

    return SizedBox(
      width:
          widget.width ?? textScaledWidth(context, BistreSpacing.sidebarWidth),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (_selectionMode &&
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
              _buildBrandHeader(theme, l10n, ctrl),
              BistreSpacing.steb(12, 0, 12, 8).pad(_buildTabSwitch(ctrl, l10n)),
              if (ctrl.sidebarTab != SidebarTab.assistant) ...[
                _buildSearchBar(theme, l10n, ctrl),
                if (ctrl.sidebarTab == SidebarTab.chat &&
                    ctrl.sidebarThreadScope != SidebarThreadScope.active)
                  _buildScopeBanner(theme, l10n, ctrl),
              ],
              // Filter keystrokes rebuild only this list.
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
                        use24Hour: use24Hour,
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
                          use24Hour: use24Hour,
                        ),
                        onCloseThen: _closeThen,
                      ),
                    },
                  ),
                ),
              ).exp,
              if (_selectionMode) _buildBulkActionBar(ctrl),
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
      for (final id in _selectedThreadIds)
        if (ctrl.threadStore.findThread(id) case final t?) t,
    ];
    final allPinned = selected.isNotEmpty && selected.every((t) => t.isPinned);
    final allArchived =
        selected.isNotEmpty &&
        selected.every((t) => ctrl.isThreadArchived(t.id));
    return SidebarBulkActionBar(
      visible: _selectionMode && ctrl.sidebarTab != SidebarTab.assistant,
      selectedCount: selected.length,
      allPinned: allPinned,
      allArchived: allArchived,
      confirmingDelete: _bulkConfirmDelete,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onTogglePin: () => _runBulkPin(ctrl, allPinned: allPinned),
      onToggleArchive: () => _runBulkArchive(ctrl, allArchived: allArchived),
      onRequestDelete: () => _runBulkDelete(ctrl),
      onCancelDelete: () => setState(() => _bulkConfirmDelete = false),
      onClear: _exitSelectionMode,
    );
  }

  String _scopeLabel(
    BistreLocalizationController l10n,
    SidebarThreadScope scope,
  ) => switch (scope) {
    SidebarThreadScope.active => l10n.t(L10nKey.sidebarScopeActive),
    SidebarThreadScope.pinned => l10n.t(L10nKey.sidebarScopePinned),
    SidebarThreadScope.archived => l10n.t(L10nKey.sidebarScopeArchived),
    SidebarThreadScope.all => l10n.t(L10nKey.sidebarScopeAll),
  };

  Widget _buildScopeBanner(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => BistreSpacing.steb(12, 0, 10, 6).pad(
    bistreColumn([
      bistreRow([
        InkText.caption(
          _scopeLabel(l10n, ctrl.sidebarThreadScope),
          color: theme.inkSecondary,
          singleLine: true,
        ).exp,
        Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            '${ctrl.filteredThreads.length}',
            color: theme.inkMuted,
            tabularFigures: true,
            singleLine: true,
          ),
        ),
        const SizedBox(width: 4),
        bistreCloseButton(
          l10n.t(L10nKey.sidebarScopeActive),
          () => ctrl.setSidebarThreadScope(SidebarThreadScope.active),
          size: 11,
          dimension: 22,
        ),
      ], max: true),
      const SizedBox(height: 4),
      const FolioDivider(),
    ]),
  );

  Widget _buildBrandHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: BistreSpacing.topBarHeight),
      child: BistreSpacing.steb(12, 8, 10, 8).pad(
        bistreRow([
          bistrePanel(
            theme.reducedEffects
                ? theme.bgElevated
                : BistreHsv.blendOver(
                    theme.accentWax.withValues(
                      alpha: theme.isDark ? 0.16 : 0.09,
                    ),
                    theme.bgElevated,
                  ),
            radius: const BorderRadius.all(Radius.circular(8)),
            border: theme.reducedEffects ? theme.borderControl : null,
            padding: const EdgeInsetsDirectional.all(5),
            child: EngravedIcon(
              assetPath: 'assets/icons/bistre_icon.vec',
              semanticsLabel: l10n.t(L10nKey.appTitle),
              size: 18,
            ),
          ),
          const SizedBox(width: 9),
          InkText.title(l10n.t(L10nKey.appTitle)).exp,
          TapTargetExpander(
            minSize: widget.onCloseSidebar != null ? minTapTarget : 30,
            child: bistrePanel(
              theme.reducedEffects
                  ? theme.bgElevated
                  : BistreHsv.blendOver(
                      theme.accentWax.withValues(
                        alpha: theme.isDark ? 0.16 : 0.09,
                      ),
                      theme.bgSurface,
                    ),
              radius: const BorderRadius.all(Radius.circular(8)),
              border: theme.reducedEffects ? theme.borderControl : null,
              child: BistreIconButton(
                icon: BistreUiIcon.newChat,
                size: 15,
                dimension: 30,
                color: theme.inkPrimary,
                semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
                tooltip: widget.onCloseSidebar == null
                    ? l10n.t(L10nKey.shellTooltipWithShortcut, {
                        'label': l10n.t(L10nKey.sidebarNewFolio),
                        'shortcut': 'Ctrl+N',
                      })
                    : l10n.t(L10nKey.sidebarNewFolio),
                onPressed: () {
                  ctrl.setSidebarTab(SidebarTab.chat);
                  unawaited(ctrl.createNewFolio());
                  widget.onSelectThreadComplete();
                },
              ),
            ),
          ),
          // The phone drawer has no header behind it, so it keeps its own close button; the
          // docked sidebar is toggled only from the chat header.
          if (widget.onCloseSidebar case final close?) ...[
            const SizedBox(width: 4),
            TapTargetExpander(
              minSize: minTapTarget,
              child: BistreIconButton(
                icon: BistreUiIcon.sidebar,
                size: 15,
                dimension: 30,
                semanticsLabel: l10n.t(L10nKey.sidebarToggle),
                onPressed: close,
              ),
            ),
          ],
        ], max: true),
      ),
    );
  }

  Widget _buildSearchBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => BistreSpacing.steb(12, 0, 12, 10).pad(
    Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        if (_hasFilter &&
            event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape &&
            !isImeComposing(_filterController.value) &&
            !(node.context
                    ?.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>()
                    ?.active ??
                false)) {
          _clearFilter();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: EaseDecoration(
        decoration: bistreBox(
          color: _filterFocused || theme.reducedEffects
              ? theme.bgElevated
              : (theme.isDark
                    ? BistreHsv.blendOver(
                        theme.bgCanvas.withValues(alpha: 0.65),
                        theme.bgSurface,
                      )
                    : BistreHsv.blendOver(
                        theme.inkPrimary.withValues(alpha: 0.05),
                        theme.bgSurface,
                      )),
          radius: BistreRadius.control,
          borderColor: _filterFocused
              ? theme.accentBrass
              : (theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline.withValues(
                        alpha: theme.borderHairline.a * 0.6,
                      )),
          borderWidth: _filterFocused ? 1.5 : 1,
        ),
        child: BistreSpacing.xy(10, 5).pad(
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 24),
            child: bistreRow([
              BistreUiIcon.search.glyph(
                14,
                _filterFocused ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 8),
              QuillInput(
                controller: _filterController,
                focusNode: _filterFocus,
                placeholder: l10n.t(L10nKey.sidebarFilterPlaceholder),
                semanticsLabel: l10n.t(L10nKey.sidebarFilterPlaceholder),
                maxLines: 1,
                submitOnEnter: false,
                frameless: true,
                showFocusBorder: false,
                onSubmitted: () {},
                onChanged: ctrl.setSidebarFilter,
              ).exp,
              if (_hasFilter) ...[
                ListenableBuilder(
                  listenable: ctrl.sidebarList,
                  builder: (_, _) {
                    final matchCount = ctrl.sidebarTab == SidebarTab.pinned
                        ? ctrl.pinnedThreads.length +
                              ctrl.filteredPinnedNodes.length
                        : ctrl.filteredThreads.length;
                    return BistreSpacing.only(e: 4).pad(
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: InkText.caption(
                          '$matchCount',
                          color: theme.inkMuted,
                          tabularFigures: true,
                          singleLine: true,
                        ),
                      ),
                    );
                  },
                ),
                bistreCloseButton(
                  l10n.t(L10nKey.settingsClearSearch),
                  _clearFilter,
                  size: 12,
                  dimension: 24,
                ),
              ],
              if (ctrl.sidebarTab == SidebarTab.chat) ...[
                BistreSpacing.xy(3, 0).pad(
                  ColoredBox(
                    color: theme.borderHairline,
                    child: const SizedBox(width: 1, height: 14),
                  ),
                ),
                anchoredPopoverTrigger(
                  targetKey: _scopeMenuKey,
                  controller: _scopeMenu,
                  link: _scopeMenuLink,
                  overlayBuilder: (ctx) => BistreAnchoredPopover(
                    anchorContext: _scopeMenuKey.currentContext ?? context,
                    link: _scopeMenuLink,
                    onDismiss: _scopeMenu.hide,
                    preferredWidth: 168,
                    preferredMaxHeight: 240,
                    alignStart: false,
                    preferBelow: true,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    padding: const EdgeInsetsDirectional.all(6),
                    child: contextMenuEntryList(
                      [
                        for (final scope in SidebarThreadScope.values)
                          ContextMenuEntry(
                            icon: ctrl.sidebarThreadScope == scope
                                ? BistreUiIcon.check
                                : BistreUiIcon.chat,
                            label: _scopeLabel(l10n, scope),
                            onSelected: () => ctrl.setSidebarThreadScope(scope),
                          ),
                      ],
                      (e) {
                        _scopeMenu.hideNow();
                        e.onSelected!();
                      },
                      autofocusFirst: true,
                    ),
                  ),
                  builder: (_, isOpen) => TapTargetExpander(
                    minSize: widget.onCloseSidebar != null ? minTapTarget : 24,
                    child: BistreIconButton(
                      key: const ValueKey<String>('sidebar_scope_filter_btn'),
                      icon: BistreUiIcon.sliders,
                      size: 13,
                      dimension: 24,
                      active:
                          isOpen ||
                          ctrl.sidebarThreadScope != SidebarThreadScope.active,
                      color:
                          isOpen ||
                              ctrl.sidebarThreadScope !=
                                  SidebarThreadScope.active
                          ? theme.accentBrass
                          : theme.inkSecondary,
                      semanticsLabel: l10n.t(L10nKey.sidebarScopeLabel),
                      onPressed: _scopeMenu.toggle,
                    ),
                  ),
                ),
                TapTargetExpander(
                  minSize: widget.onCloseSidebar != null ? minTapTarget : 24,
                  child: BistreIconButton(
                    key: const ValueKey<String>('sidebar_bulk_toggle_btn'),
                    icon: BistreUiIcon.check,
                    size: 13,
                    dimension: 24,
                    active: _selectionMode,
                    color: _selectionMode
                        ? (theme.reducedEffects
                              ? theme.inkPrimary
                              : theme.accentWax)
                        : theme.inkSecondary,
                    semanticsLabel: l10n.t(
                      _selectionMode
                          ? L10nKey.sidebarBulkExit
                          : L10nKey.sidebarBulkToggle,
                    ),
                    onPressed: _toggleSelectionMode,
                  ),
                ),
              ],
            ], max: true),
          ),
        ),
      ),
    ),
  );
  Widget _buildGroupedChatsList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required bool use24Hour,
  }) {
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
          final entry = entries[index];
          return switch (entry) {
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
              _kineticThreadIds.contains(thread.id)
                  ? SidebarKineticEntry(
                      key: ValueKey<String>(
                        '${isArchived ? 'arch' : (inPinnedGroup ? 'pin' : 'rec')}:${thread.id}',
                      ),
                      animateOnMount: true,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      child: _buildThreadRow(
                        theme,
                        l10n,
                        ctrl,
                        thread,
                        subtitle: sidebarAssistantSubtitle(ctrl, thread),
                        inPinnedGroup: inPinnedGroup,
                        isArchived: isArchived,
                        now: now,
                        use24Hour: use24Hour,
                      ),
                    )
                  : _buildThreadRow(
                      theme,
                      l10n,
                      ctrl,
                      thread,
                      subtitle: sidebarAssistantSubtitle(ctrl, thread),
                      inPinnedGroup: inPinnedGroup,
                      isArchived: isArchived,
                      now: now,
                      use24Hour: use24Hour,
                    ),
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
    bool use24Hour = true,
  }) {
    final isSelected = ctrl.activeThread?.id == thread.id;
    if (_renamingThreadId == thread.id) {
      return BistreSpacing.only(b: 4).pad(
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                !isImeComposing(_renameController.value)) {
              _finishRename(thread.id, commit: false);
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: bistreRow([
            QuillInput(
              controller: _renameController,
              focusNode: _renameFocus,
              placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
              semanticsLabel: l10n.t(L10nKey.threadRenamePlaceholder),
              maxLines: 1,
              compact: true,
              onSubmitted: () => _finishRename(thread.id, commit: true),
            ).exp,
            const SizedBox(width: 4),
            BistreIconButton(
              icon: BistreUiIcon.check,
              size: 14,
              dimension: 28,
              color: theme.statusOk,
              semanticsLabel: l10n.t(L10nKey.threadSave),
              onPressed: () => _finishRename(thread.id, commit: true),
            ),
            bistreCloseButton(
              l10n.t(L10nKey.threadCancel),
              () => _finishRename(thread.id, commit: false),
              size: 14,
            ),
          ], max: true),
        ),
      );
    }

    final isConfirmingDelete = _pendingDeleteThreadId == thread.id;
    final timestampLabel = formatSidebarTimestamp(
      thread.updatedAtMs,
      now: now ?? ctrl.now(),
      l10n: l10n,
      use24Hour: use24Hour,
    );
    return ThreadListTile(
      thread: thread,
      focusNode: _threadFocusNodes.nodeFor(thread.id),
      runState: ctrl.agentRunController.threadRunState(thread.id),
      isSelected: isSelected,
      isConfirmingDelete: isConfirmingDelete,
      isGeneratingTitle: ctrl.sessionOpsController.isGeneratingTitle(thread.id),
      selectionMode: _selectionMode,
      isBulkSelected: _selectedThreadIds.contains(thread.id),
      isArchived: isArchived || ctrl.isThreadArchived(thread.id),
      searchQuery: ctrl.sidebarFilter,
      subtitle: subtitle,
      timestampLabel: timestampLabel,
      inPinnedGroup: inPinnedGroup,
      confirmBeforeDelete: ctrl.uiPrefs.confirmBeforeDeletingChat,
      onCancelDelete: isConfirmingDelete
          ? () => setState(() => _pendingDeleteThreadId = null)
          : null,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onTap: () => _handleThreadTap(ctrl, thread),
      onToggleBulkSelect: () => _toggleBulkSelection(thread.id),
      onEnterSelectionMode: () => _enterSelectionWith(thread.id),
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
      // Off (default): delete at once, restorable from the 8 s Undo toast. On (Settings >
      // Appearance): the first click asks, the second deletes.
      onRequestDelete: () {
        if (ctrl.uiPrefs.confirmBeforeDeletingChat && !isConfirmingDelete) {
          setState(() => _pendingDeleteThreadId = thread.id);
          return;
        }
        setState(() => _pendingDeleteThreadId = null);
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
