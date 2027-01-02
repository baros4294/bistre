import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/layout/bistre_safe_area.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../design/theme/lazy_font_gate.dart' show CodeHighlightGate;
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/host_bridge.dart' show BistreHostBridge;
import '../assistants/assistant_editor_dialog.dart';
import '../assistants/assistant_editor_helpers.dart'
    show resolveAssistantDisplayName;
import '../shell/controller/folio_controller.dart';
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

part 'folio_mobile_hub.dart';
part 'folio_sidebar_chat_list.dart';

/// Unified luminous sidebar (`248 dp` Expanded / `260 dp` Large) and full-screen Mobile Hub.
class FolioSidebar extends StatefulWidget {
  const FolioSidebar({
    super.key,
    required this.controller,
    required this.onSelectThreadComplete,
    this.onCloseSidebar,
    this.width,
    this.mobileHub = false,
    @visibleForTesting this.debugOnRecompute,
  });

  final FolioController controller;
  final VoidCallback onSelectThreadComplete;
  final VoidCallback? onCloseSidebar;
  final double? width;
  final bool mobileHub;
  @visibleForTesting
  final VoidCallback? debugOnRecompute;

  @override
  State<FolioSidebar> createState() => _FolioSidebarState();
}

class _FolioSidebarState extends State<FolioSidebar> {
  final _filterController = TextEditingController(),
      _assistantFilterController = TextEditingController(),
      _renameController = TextEditingController();
  final _filterFocus = FocusNode(),
      _assistantFilterFocus = FocusNode(),
      _renameFocus = FocusNode();
  final _scopeMenu = FolioOverlayController();
  final _scopeMenuLink = LayerLink();
  final _scopeMenuKey = GlobalKey(debugLabel: 'sidebar_scope_anchor');
  final _threadFocusNodes = KeyedFocusNodes('sidebar_thread');
  final _kineticThreadIds = <String>{};

  SidebarInteractionMode _mode = const SidebarBrowseMode();
  bool _hasFilter = false;
  String _assistantQuery = '';
  List<EngineAssistant> _indexedAssistants = const <EngineAssistant>[];
  String _indexedAssistantLocale = '';
  FuzzySearchIndex<EngineAssistant> _assistantIndex =
      FuzzySearchIndex<EngineAssistant>(
        const <EngineAssistant>[],
        fieldsOf: _rawAssistantFields,
      );
  List<SidebarChatEntry> _dateEntries = const <SidebarChatEntry>[];
  SidebarTab? _lastTab;
  SidebarThreadScope? _lastScope;
  bool? _lastShowDates;

  static List<String> _rawAssistantFields(EngineAssistant a) => <String>[
    a.name,
    a.roleSubtitle,
    a.defaultModelId,
    a.systemPrompt,
  ];

  void _onHighlightGateReady() {
    if (!CodeHighlightGate.isReady) return;
    CodeHighlightGate.ready.removeListener(_onHighlightGateReady);
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (!CodeHighlightGate.isReady) {
      CodeHighlightGate.ready.addListener(_onHighlightGateReady);
    }
    _filterController.text = widget.controller.sidebarFilter;
    _hasFilter = _filterController.text.isNotEmpty;
    _setControllerListeners(widget.controller, attach: true);
    _recomputeSidebarState();
  }

  void _setControllerListeners(FolioController ctrl, {required bool attach}) {
    final pairs = <(Listenable, VoidCallback)>[
      (ctrl.sidebarFilterQuery, _onFilterQuery),
      (ctrl.threadStore.sidebarListRevision, _onSidebarListChanged),
      (ctrl.prefs, _onSidebarPrefsChanged),
      (ctrl.prefs.sidebarTabNotifier, _onSidebarPrefsChanged),
      (ctrl.prefs.sidebarThreadScopeNotifier, _onSidebarPrefsChanged),
    ];
    for (final (l, fn) in pairs) {
      attach ? l.addListener(fn) : l.removeListener(fn);
    }
  }

  void _onSidebarListChanged() {
    _recomputeSidebarState();
    if (mounted) setState(() {});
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
    CodeHighlightGate.ready.removeListener(_onHighlightGateReady);
    _setControllerListeners(widget.controller, attach: false);
    _scopeMenu.dispose();
    for (final n in <ChangeNotifier>[
      _filterController,
      _filterFocus,
      _assistantFilterController,
      _assistantFilterFocus,
      _renameController,
      _renameFocus,
    ]) {
      n.dispose();
    }
    _threadFocusNodes.dispose();
    super.dispose();
  }

  List<EngineAssistant> _filteredAssistants(
    FolioController ctrl,
    BistreLocalizationController l10n,
  ) {
    final all = ctrl.assistants;
    if (!identical(_indexedAssistants, all) ||
        _indexedAssistantLocale != l10n.activeLocale) {
      _indexedAssistants = all;
      _indexedAssistantLocale = l10n.activeLocale;
      _assistantIndex = FuzzySearchIndex<EngineAssistant>(
        all,
        fieldsOf: (a) => <String>[
          resolveAssistantDisplayName(a, l10n),
          ..._rawAssistantFields(a),
        ],
      );
    }
    return _assistantQuery.trim().isEmpty
        ? all
        : _assistantIndex.search(_assistantQuery);
  }

  void _onAssistantFilterChanged(String query) {
    if (_assistantQuery != query) setState(() => _assistantQuery = query);
  }

  void _clearAssistantFilter() {
    _assistantFilterController.clear();
    if (_assistantQuery.isNotEmpty) setState(() => _assistantQuery = '');
  }

  void _openAssistantEditor(
    BuildContext context,
    FolioController ctrl, {
    EngineAssistant? initial,
  }) => unawaited(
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

  void _recomputeSidebarState() {
    widget.debugOnRecompute?.call();
    final ctrl = widget.controller;
    _lastTab = ctrl.sidebarTab;
    _lastScope = ctrl.settingsController.sidebarThreadScope;
    _lastShowDates = ctrl.uiPrefs.showChatListDates;
    _threadFocusNodes.prune({
      for (final t in _visibleThreadsForTab(ctrl)) t.id,
    });
    _mode = _mode.pruneMissing({for (final t in ctrl.threads) t.id});
    _dateEntries = buildSidebarDateEntries(
      ctrl.historyWindowController.filteredThreads,
      now: ctrl.now(),
      showDates: ctrl.uiPrefs.showChatListDates,
      isFiltering: ctrl.sidebarFilter.trim().isNotEmpty,
      archivedThreadIds: ctrl.threadStore.archivedThreadIds,
    );
  }

  void _onSidebarPrefsChanged() {
    final ctrl = widget.controller;
    if (ctrl.sidebarTab == _lastTab &&
        ctrl.settingsController.sidebarThreadScope == _lastScope &&
        ctrl.uiPrefs.showChatListDates == _lastShowDates) {
      return;
    }
    if (ctrl.sidebarTab == SidebarTab.assistant && _mode.isSelectionMode) {
      _mode = const SidebarBrowseMode();
    }
    _recomputeSidebarState();
    if (mounted) setState(() {});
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
    widget.controller.settingsController.setSidebarFilter('');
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
    unawaited(ctrl.threadController.selectThread(thread.id));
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
        SidebarTab.chat => ctrl.historyWindowController.filteredThreads,
        SidebarTab.pinned => ctrl.historyWindowController.pinnedThreads,
        SidebarTab.assistant => const <EngineThread>[],
      };

  Widget _buildSidebarSearch(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    bool showScopeButton = true,
  }) => buildSidebarSearchBar(
    context,
    theme,
    l10n,
    ctrl,
    filterController: _filterController,
    filterFocus: _filterFocus,
    hasFilter: _hasFilter,
    assistantFilterController: _assistantFilterController,
    assistantFilterFocus: _assistantFilterFocus,
    hasAssistantFilter: _assistantQuery.trim().isNotEmpty,
    resolveAssistantVisibleCount: () => _filteredAssistants(ctrl, l10n).length,
    onAssistantFilterChanged: _onAssistantFilterChanged,
    onClearAssistantFilter: _clearAssistantFilter,
    onCreateAssistant: () => _openAssistantEditor(context, ctrl),
    selectionMode: _mode.isSelectionMode,
    scopeMenu: _scopeMenu,
    scopeMenuLink: _scopeMenuLink,
    scopeMenuKey: _scopeMenuKey,
    onClearFilter: _clearFilter,
    onToggleSelectionMode: () => _setMode(_mode.toggleSelectionMode()),
    showScopeButton: showScopeButton,
  );

  Widget _buildSidebarTabDeck(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    double bottomPad = 0,
  }) => FolioSurfaceDeck.indexed(
    index: ctrl.sidebarTab.index,
    itemCount: SidebarTab.values.length,
    slidePixels: 6.0,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    itemBuilder: (context, index) {
      final pane = switch (SidebarTab.values[index]) {
        SidebarTab.assistant => ListenableBuilder(
          listenable: ctrl.stores.sidebarAssistants,
          builder: (ctx, _) =>
              _buildAssistantPane(ctx, l10n, ctrl, bottomPad: bottomPad),
        ),
        SidebarTab.chat => ListenableBuilder(
          listenable: ctrl.stores.sidebarFilter,
          builder: (_, _) =>
              _buildGroupedChatsList(theme, l10n, ctrl, bottomPad: bottomPad),
        ),
        SidebarTab.pinned => ListenableBuilder(
          listenable: ctrl.stores.sidebarFilter,
          builder: (_, _) => SidebarPinnedList(
            ctrl: ctrl,
            bottomPad: bottomPad,
            buildThreadRow: (t) => _buildThreadRow(t, inPinnedGroup: true),
            onCloseThen: _closeThen,
          ),
        ),
      };
      return ScrollEdgeFade(fadeColor: theme.bgSurface, child: pane);
    },
  );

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
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape &&
              !_scopeMenu.openListenable.value &&
              !(node.context
                      ?.findAncestorWidgetOfExactType<BistreOverlayFocusTrap>()
                      ?.active ??
                  false)) {
            final (next, handled) = _mode.handleEscape();
            if (handled) {
              _setMode(next);
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: ColoredBox(
          color: theme.bgSurface,
          child: widget.mobileHub
              ? _buildMobileHubBody(context, theme, l10n, ctrl)
              : BistreSafeArea(
                  end: false,
                  includeKeyboard: widget.onCloseSidebar != null,
                  child: bistreColumn([
                    buildSidebarBrandHeader(
                      context,
                      theme,
                      l10n,
                      newChatShortcut: ctrl.settingsController.shortcutFor(
                        'new_chat',
                      ),
                      onNewChat: () {
                        ctrl.settingsController.setSidebarTab(SidebarTab.chat);
                        unawaited(ctrl.threadController.createNewFolio());
                        widget.onSelectThreadComplete();
                      },
                      onCloseSidebar: widget.onCloseSidebar,
                    ),
                    BistreSpacing.steb(
                      12,
                      0,
                      12,
                      10,
                    ).pad(buildSidebarTabSwitch(ctrl, l10n)),
                    _buildSidebarSearch(context, theme, l10n, ctrl),
                    if (ctrl.sidebarTab == SidebarTab.chat &&
                        ctrl.settingsController.sidebarThreadScope !=
                            SidebarThreadScope.active)
                      buildSidebarScopeBanner(theme, l10n, ctrl)
                    else
                      BistreSpacing.xy(12, 0).pad(const FolioDivider()),
                    _buildSidebarTabDeck(theme, l10n, ctrl).exp,
                    _buildBulkActionBar(ctrl),
                    sidebarQuietFooter(
                      theme,
                      l10n,
                      ctrl: ctrl,
                      showStudioButton:
                          widget.onCloseSidebar != null &&
                          BistreHostBridge.desktop != null,
                      onCloseThen: _closeThen,
                    ),
                  ], max: true),
                ),
        ),
      ),
    );
  }
}
