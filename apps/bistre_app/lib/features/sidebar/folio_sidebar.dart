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

part 'folio_sidebar_chat_list.dart';

/// Unified 268 dp Warm Studio Atelier sidebar rail.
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
  final _filterController = TextEditingController(),
      _renameController = TextEditingController();
  final _filterFocus = FocusNode(), _renameFocus = FocusNode();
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
    _setControllerListeners(widget.controller, attach: true);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    _recomputeSidebarState();
  }

  bool _onHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape ||
        _scopeMenu.openListenable.value) {
      return false;
    }
    final (next, handled) = _mode.handleEscape();
    if (!handled) return false;
    _setMode(next);
    return true;
  }

  void _setControllerListeners(FolioController ctrl, {required bool attach}) {
    final pairs = <(Listenable, VoidCallback)>[
      (ctrl.sidebarFilterQuery, _onFilterQuery),
      (ctrl.threadStore, _recomputeSidebarState),
      (ctrl.prefs, _onSidebarPrefsChanged),
    ];
    for (final (l, fn) in pairs) {
      attach ? l.addListener(fn) : l.removeListener(fn);
    }
  }

  @override
  void didUpdateWidget(covariant FolioSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    _setControllerListeners(oldWidget.controller, attach: false);
    _setControllerListeners(widget.controller, attach: true);
    _filterController.text = widget.controller.sidebarFilter;
    _hasFilter = _filterController.text.isNotEmpty;
    _recomputeSidebarState();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _setControllerListeners(widget.controller, attach: false);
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
    _threadFocusNodes.prune({
      for (final t in _visibleThreadsForTab(ctrl)) t.id,
    });
    _mode = _mode.pruneMissing({for (final t in ctrl.threads) t.id});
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

  void _setMode(SidebarInteractionMode next) => setState(() => _mode = next);

  void _exitSelectionMode() {
    if (!_mode.isSelectionMode) return;
    _setMode(const SidebarBrowseMode());
  }

  void _handleThreadTap(FolioController ctrl, EngineThread thread) {
    final kb = HardwareKeyboard.instance;
    if (kb.isShiftPressed) {
      _setMode(
        _mode.selectRange(
          [for (final t in _visibleThreadsForTab(ctrl)) t.id],
          thread.id,
          activeThreadId: ctrl.activeThread?.id,
        ),
      );
      return;
    }
    if (kb.isMetaPressed || kb.isControlPressed || _mode.isSelectionMode) {
      _setMode(_mode.toggleBulkSelection(thread.id));
      return;
    }
    if (_mode is SidebarDeleteConfirmMode) _setMode(const SidebarBrowseMode());
    unawaited(ctrl.selectThread(thread.id));
    widget.onSelectThreadComplete();
  }

  void _markKinetic(Iterable<String> threadIds) {
    _kineticThreadIds
      ..clear()
      ..addAll(threadIds);
  }

  void _runBulkOp(
    void Function(List<String> ids) action, {
    bool kinetic = false,
  }) {
    final ids = _mode.selectedIds.toList(growable: false);
    if (ids.isEmpty) return;
    if (kinetic) _markKinetic(ids);
    action(ids);
  }

  void _runBulkDelete(FolioController ctrl) => _runBulkOp((ids) {
    if (!_mode.isBulkConfirmDelete) {
      _setMode(_mode.withBulkConfirmDelete(true));
      return;
    }
    _exitSelectionMode();
    unawaited(ctrl.threadController.deleteThreadsBulk(ids));
  });

  void _beginRename(EngineThread thread) {
    _renameController.value = TextEditingValue(
      text: thread.title,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: thread.title.length,
      ),
    );
    _setMode(SidebarRenameMode(thread.id));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _mode.renamingThreadId == thread.id) {
        _renameFocus.requestFocus();
      }
    });
  }

  void _finishRename(String threadId, {required bool commit}) {
    final text = _renameController.text.trim();
    _setMode(const SidebarBrowseMode());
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
              BistreSpacing.steb(
                12,
                0,
                12,
                8,
              ).pad(buildSidebarTabSwitch(ctrl, l10n)),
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
                      _setMode(_mode.toggleSelectionMode()),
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
                      SidebarTab.assistant => _buildAssistantPane(
                        context,
                        l10n,
                        ctrl,
                      ),
                      SidebarTab.chat => _buildGroupedChatsList(
                        theme,
                        l10n,
                        ctrl,
                      ),
                      SidebarTab.pinned => SidebarPinnedList(
                        ctrl: ctrl,
                        buildThreadRow: (t) =>
                            _buildThreadRow(t, inPinnedGroup: true),
                        onCloseThen: _closeThen,
                      ),
                    },
                  ),
                ),
              ).exp,
              _buildBulkActionBar(ctrl),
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
}
