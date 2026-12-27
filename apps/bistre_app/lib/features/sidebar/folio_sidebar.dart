import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/bistre_safe_area.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'assistant_editor_dialog.dart';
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
  String? _renamingThreadId, _pendingDeleteThreadId;
  final KeyedFocusNodes _threadFocusNodes = KeyedFocusNodes('sidebar_thread');
  List<SidebarChatEntry> _dateEntries = const <SidebarChatEntry>[];
  SidebarTab? _lastTab;
  double _tabSlideDir = 1.0;
  bool? _lastShowDates;

  static (BistreTypographyConfig, double, TextDirection, String)? _metricsKey;
  static (Map<L10nKey, double>, double, double, double) _cachedLineMetrics = (
    const <L10nKey, double>{},
    15.5,
    19.0,
    17.5,
  );

  static (Map<L10nKey, double>, double, double, double) _measureLineMetrics(
    BistreThemeData theme,
    TextScaler textScaler,
    TextDirection dir,
    BistreLocalizationController l10n,
  ) {
    final scale = textScaler.scale(1.0);
    final localeTag = l10n.activeLocale;
    final key = (theme.typography, scale, dir, localeTag);
    if (_metricsKey == key) return _cachedLineMetrics;
    final locale = Locale(localeTag);
    double lineH(TextStyle style, String sample) {
      final tp = TextPainter(
        text: TextSpan(text: sample, style: style),
        textDirection: dir,
        textScaler: textScaler,
        locale: locale,
        maxLines: 1,
      );
      try {
        tp.layout();
        return tp.height;
      } finally {
        tp.dispose();
      }
    }

    final captionStyle = BistreTypography.captionMeta(
      theme.inkMuted,
      config: theme.typography,
    );
    final headerStyle = captionStyle.copyWith(
      fontSize: (theme.typography.baseFontSizePx * 0.72).clamp(10.0, 12.0),
      fontWeight: FontWeight.w600,
      letterSpacing: 0.75,
    );
    final headerHeights = <L10nKey, double>{
      for (final labelKey in const <L10nKey>[
        L10nKey.sidebarGroupToday,
        L10nKey.sidebarGroupYesterday,
        L10nKey.sidebarGroupWeek,
        L10nKey.sidebarGroupOlder,
      ])
        labelKey: lineH(headerStyle, l10n.t(labelKey)),
    };
    final result = (
      headerHeights,
      lineH(captionStyle, 'Ag'),
      lineH(
        BistreTypography.bodyCompact(
          theme.inkPrimary,
          config: theme.typography,
        ),
        'Ag',
      ),
      lineH(
        BistreTypography.labelStrong(
          theme.inkPrimary,
          config: theme.typography,
        ),
        'Ag',
      ),
    );
    _metricsKey = key;
    _cachedLineMetrics = result;
    return result;
  }

  @override
  void initState() {
    super.initState();
    _filterFocus.addListener(_onFilterFocus);
    // A filter that is on shows its words in the field (a reopened drawer included).
    _filterController.text = widget.controller.sidebarFilter;
    _hasFilter = _filterController.text.isNotEmpty;
    _attachControllerListeners(widget.controller);
    _recomputeSidebarState();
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
    _lastShowDates = ctrl.uiPrefs.showChatListDates;
    final visibleIds = {for (final t in _visibleThreadsForTab(ctrl)) t.id};
    _threadFocusNodes.prune(visibleIds);
    _dateEntries = ctrl.sidebarTab == SidebarTab.chat
        ? buildSidebarDateEntries(
            ctrl.filteredThreads,
            now: ctrl.now(),
            showDates: ctrl.uiPrefs.showChatListDates,
          )
        : const <SidebarChatEntry>[];
  }

  void _onSidebarThreadsChanged() => _recomputeSidebarState();

  void _onSidebarPrefsChanged() {
    final ctrl = widget.controller;
    if (ctrl.sidebarTab != _lastTab ||
        ctrl.uiPrefs.showChatListDates != _lastShowDates) {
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

    return SizedBox(
      width:
          widget.width ?? textScaledWidth(context, BistreSpacing.sidebarWidth),
      child: ColoredBox(
        color: theme.bgSurface,
        child: BistreSafeArea(
          end: false,
          includeKeyboard: widget.onCloseSidebar != null,
          child: bistreColumn([
            _buildBrandHeader(theme, l10n, ctrl),
            BistreSpacing.steb(12, 0, 12, 8).pad(_buildTabSwitch(ctrl, l10n)),
            if (ctrl.sidebarTab != SidebarTab.assistant)
              BistreSpacing.steb(12, 0, 12, 10).pad(
                EaseDecoration(
                  decoration: bistreBox(
                    color: _filterFocused
                        ? theme.bgElevated
                        : theme.reducedEffects
                        ? theme.bgElevated
                        : BistreHsv.blendOver(
                            theme.inkPrimary.withValues(
                              alpha: theme.isDark ? 0.08 : 0.05,
                            ),
                            theme.bgSurface,
                          ),
                    radius: const BorderRadius.all(Radius.circular(10)),
                    borderColor: _filterFocused
                        ? theme.accentBrass
                        : (theme.reducedEffects
                              ? theme.borderControl
                              : theme.borderHairline.withValues(
                                  alpha: theme.borderHairline.a * 0.6,
                                )),
                    borderWidth: _filterFocused ? 1.5 : 1,
                    boxShadow: _filterFocused && !theme.reducedEffects
                        ? <BoxShadow>[
                            BoxShadow(
                              color: theme.accentBrass.withValues(
                                alpha: theme.isDark ? 0.18 : 0.12,
                              ),
                              blurRadius: 8,
                            ),
                          ]
                        : null,
                  ),
                  child: BistreSpacing.xy(10, 6).pad(
                    bistreRow([
                      BistreUiIcon.search.glyph(
                        13,
                        _filterFocused ? theme.accentBrass : theme.inkSecondary,
                      ),
                      const SizedBox(width: 8),
                      QuillInput(
                        controller: _filterController,
                        focusNode: _filterFocus,
                        placeholder: l10n.t(L10nKey.sidebarFilterPlaceholder),
                        semanticsLabel: l10n.t(
                          L10nKey.sidebarFilterPlaceholder,
                        ),
                        maxLines: 1,
                        submitOnEnter: false,
                        frameless: true,
                        showFocusBorder: false,
                        onSubmitted: () {},
                        onChanged: ctrl.setSidebarFilter,
                      ).exp,
                      if (_hasFilter)
                        bistreCloseButton(
                          l10n.t(L10nKey.settingsClearSearch),
                          _clearFilter,
                          size: 12,
                          dimension: 24,
                        ),
                    ], max: true),
                  ),
                ),
              ),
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
                    SidebarTab.assistant => SingleChildScrollView(
                      padding: kSidebarListPadding,
                      child: _buildAssistantsList(l10n, ctrl),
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
                      ),
                      onCloseThen: _closeThen,
                    ),
                  },
                ),
              ),
            ).exp,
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
    );
  }

  Widget _buildBrandHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return BistreSpacing.steb(12, 12, 10, 12).pad(
      bistreRow([
        bistrePanel(
          theme.reducedEffects
              ? theme.bgElevated
              : BistreHsv.blendOver(
                  theme.accentWax.withValues(alpha: theme.isDark ? 0.18 : 0.10),
                  theme.bgElevated,
                ),
          radius: const BorderRadius.all(Radius.circular(9)),
          border: theme.reducedEffects
              ? theme.borderControl
              : theme.accentWax.withValues(alpha: theme.isDark ? 0.28 : 0.18),
          boxShadow: folioCardShadows(theme),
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
    );
  }

  Widget _buildAssistantsList(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final theme = BistreTheme.of(context);
    final canDelete = ctrl.assistants.length > 1;
    final selectedFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.18 : 0.11),
            theme.bgSurface,
          );
    return bistreColumn([
      BistreSpacing.only(b: 8).pad(
        SizedBox(
          width: double.infinity,
          child: EngravedButton(
            key: const Key('sidebar_add_assistant_btn'),
            icon: BistreUiIcon.plus,
            label: l10n.t(L10nKey.settingsAssistantsCreateAction),
            tonal: true,
            compact: true,
            onPressed: () => _openAssistantEditor(ctrl),
          ),
        ),
      ),
      SlidingRubricSelectionRail<String>(
        selected: ctrl.assistants.any((a) => a.id == ctrl.activeAssistantId)
            ? ctrl.activeAssistantId
            : null,
        itemIds: [for (final a in ctrl.assistants) a.id],
        reduceMotionOverride: ctrl.reduceMotionOverride,
        borderRadius: const BorderRadius.all(Radius.circular(9)),
        fillColor: selectedFill,
        borderColor: theme.reducedEffects
            ? theme.borderControl
            : theme.bgSurface.withValues(alpha: 0),
        barStartInset: 10,
        builder: (_, keyFor, gliding) => bistreColumn([
          for (final assistant in ctrl.assistants)
            KeyedSubtree(
              key: keyFor(assistant.id),
              child: AssistantListTile(
                assistant: assistant,
                isSelected: ctrl.activeAssistantId == assistant.id,
                suppressActiveChrome:
                    gliding && ctrl.activeAssistantId == assistant.id,
                canDelete: canDelete,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onTap: () {
                  unawaited(
                    ctrl.assistantCatalogController.selectAssistant(
                      assistant.id,
                    ),
                  );
                  widget.onSelectThreadComplete();
                },
                onEdit: () => _openAssistantEditor(ctrl, initial: assistant),
                onDelete: canDelete
                    ? () => unawaited(
                        _confirmDeleteAssistant(l10n, ctrl, assistant),
                      )
                    : null,
              ),
            ),
        ]),
      ),
    ]);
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

    final (
      headerHeights,
      captionLine,
      bodyLine,
      strongLine,
    ) = _measureLineMetrics(
      theme,
      MediaQuery.textScalerOf(context),
      Directionality.of(context),
      l10n,
    );
    final renameExtent =
        4.0 + (bodyLine + 18.0 > 36.0 ? bodyLine + 18.0 : 36.0);
    final activeThreadId = ctrl.activeThread?.id;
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
        itemExtentBuilder: (index, _) {
          if (index == entries.length && showMoreSkeleton) return 68.0;
          if (index >= entries.length) return null;
          return switch (entries[index]) {
            ChatListHeader(:final labelKey, :final isFirst) =>
              (isFirst ? 11.0 : 19.0) +
                  (headerHeights[labelKey] ?? captionLine),
            ChatListThread(:final thread) => _threadRowExtent(
              ctrl,
              thread,
              isSelected: activeThreadId == thread.id,
              bodyLine: bodyLine,
              strongLine: strongLine,
              captionLine: captionLine,
              renameExtent: renameExtent,
            ),
          };
        },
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
            ChatListHeader(:final labelKey, :final isFirst) =>
              BistreSpacing.steb(
                10,
                isFirst ? 6 : 14,
                10,
                5,
              ).pad(sidebarSectionHeader(theme, l10n.t(labelKey))),
            ChatListThread(:final thread) => _buildThreadRow(
              theme,
              l10n,
              ctrl,
              thread,
              subtitle: sidebarAssistantSubtitle(ctrl, thread),
            ),
          };
        },
      ),
    );
  }

  double _threadRowExtent(
    FolioController ctrl,
    EngineThread thread, {
    required bool isSelected,
    required double bodyLine,
    required double strongLine,
    required double captionLine,
    required double renameExtent,
  }) {
    if (_renamingThreadId == thread.id) return renameExtent;
    final hasSub = sidebarAssistantSubtitle(ctrl, thread)?.isNotEmpty ?? false;
    final titleLine = isSelected ? strongLine : bodyLine;
    final textHeight = hasSub ? titleLine + captionLine : titleLine;
    final contentHeight = isSelected && textHeight < 24.0 ? 24.0 : textHeight;
    return 16.0 + contentHeight;
  }

  Widget _buildThreadRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineThread thread, {
    String? subtitle,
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
    return ThreadListTile(
      thread: thread,
      focusNode: _threadFocusNodes.nodeFor(thread.id),
      runState: ctrl.agentRunController.threadRunState(thread.id),
      isSelected: isSelected,
      isConfirmingDelete: isConfirmingDelete,
      isGeneratingTitle: ctrl.sessionOpsController.isGeneratingTitle(thread.id),
      subtitle: subtitle,
      confirmBeforeDelete: ctrl.uiPrefs.confirmBeforeDeletingChat,
      onCancelDelete: isConfirmingDelete
          ? () => setState(() => _pendingDeleteThreadId = null)
          : null,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onTap: () {
        setState(() => _pendingDeleteThreadId = null);
        unawaited(ctrl.selectThread(thread.id));
        widget.onSelectThreadComplete();
      },
      onTogglePin: () =>
          unawaited(ctrl.threadController.togglePinThread(thread.id)),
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
