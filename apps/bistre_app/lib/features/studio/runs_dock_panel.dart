import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/power_guard_host.dart';
import '../settings/shared/settings_helpers.dart'
    show SettingsControllerListenerMixin;
import '../shell/controller/folio_controller.dart';
import '../sidebar/folio_sidebar_branch_tree.dart';
import 'chat_files_tab.dart';
import 'studio_overview_sections.dart';
import 'studio_prompt_inspector.dart';
import 'studio_run_card.dart';
import 'studio_run_comparison.dart';
import 'studio_section_header.dart';
import 'studio_selection_state.dart';
import 'studio_telemetry_widgets.dart';
import 'studio_tool_inspector.dart';

export 'studio_run_card.dart' show buildGroundingSourceRow;

/// Unified right-side Studio Workbench (`320 px` docked rail, expanding up to `560 px`
/// on desktop when comparing runs, or `320 dp`-safe overlay below `960 dp`).
/// Switches between `Work` (background tasks, runs, comparison ledger, tool/MCP calls,
/// sources, prompt inspector) and `Files` (grouped changesets and chat files).
class RunsDockPanel extends StatefulWidget {
  const RunsDockPanel({
    super.key,
    required this.controller,
    this.width,
    this.initialCompareOpen = false,
  });

  final FolioController controller;
  final double? width;
  final bool initialCompareOpen;

  @override
  State<RunsDockPanel> createState() => _RunsDockPanelState();
}

class _RunsDockPanelState extends State<RunsDockPanel>
    with SettingsControllerListenerMixin<RunsDockPanel> {
  final Map<String, bool> _sectionOverrides = <String, bool>{};
  bool _nextRequestOpen = false;
  late StudioSelectionState _selection = StudioSelectionState(
    compareOpen: widget.initialCompareOpen,
  );
  String? _loadedRequestThreadId;
  String? _lastActiveThreadId;

  late final Listenable _scopedListenable = Listenable.merge([
    widget.controller.session,
    widget.controller.threadStore,
    widget.controller.stores.panes,
  ]);

  @override
  Listenable get listenedController => _scopedListenable;
  @override
  void onListenedControllerChanged() {
    if (mounted) setState(_syncNextRequestForActiveThread);
  }

  @override
  void initState() {
    super.initState();
    _lastActiveThreadId = widget.controller.activeThread?.id;
    unawaited(
      widget.controller.agentRunController.ensureAgentRunsLoaded().whenComplete(
        () {
          if (mounted) _hydrateInspectedRun();
        },
      ),
    );
    _hydrateInspectedRun();
    unawaited(widget.controller.historyWindowController.refreshThreadSummary());
  }

  @override
  void didUpdateWidget(covariant RunsDockPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _syncNextRequestForActiveThread();
    }
  }

  String? _resolveInspectedRunId(
    FolioController ctrl,
    List<EngineAgentRun> runs,
  ) => _selection.resolveInspectedRunId(
    activeThreadId: ctrl.activeThread?.id,
    runs: runs.map((r) => (id: r.id, threadId: r.threadId)),
  );

  void _hydrateInspectedRun() {
    final ctrl = widget.controller;
    final runs = [
      for (final r in ctrl.session.agentRuns)
        if (!r.isSubagent) r,
    ];
    final runId = _resolveInspectedRunId(ctrl, runs);
    if (runId != null) {
      unawaited(ctrl.toolApprovalController.hydrateRunSteps(runId));
    }
  }

  void _syncNextRequestForActiveThread() {
    final tid = widget.controller.activeThread?.id;
    if (_lastActiveThreadId != tid) {
      _lastActiveThreadId = tid;
      _selection = _selection.reconcileActiveThread(tid);
    }
    _hydrateInspectedRun();
    if (tid == null) {
      _loadedRequestThreadId = null;
      return;
    }
    if (_nextRequestOpen && _loadedRequestThreadId != tid) {
      _loadedRequestThreadId = tid;
      unawaited(
        widget.controller.threadWorkspaceController.refreshPromptInspector(),
      );
    }
  }

  void _toggleNextRequest() {
    final opening = !_nextRequestOpen;
    setState(() => _nextRequestOpen = opening);
    if (!opening) return;
    final threadId = widget.controller.activeThread?.id;
    if (threadId != null &&
        (_loadedRequestThreadId != threadId ||
            widget.controller.threadWorkspaceController.inspectedRequest ==
                null)) {
      _loadedRequestThreadId = threadId;
      unawaited(
        widget.controller.threadWorkspaceController.refreshPromptInspector(),
      );
    }
  }

  Map<String, int> _turnNumbersByNode(FolioController ctrl, int sourceCount) {
    final turnByNode = <String, int>{};
    if (sourceCount == 0) return turnByNode;
    final visible = ctrl.visibleBranchNodes
        .where((n) => n.role == 'assistant')
        .length;
    final summary = ctrl.threadStore.activeThreadSummary;
    final total = summary != null && summary.threadId == ctrl.activeThread?.id
        ? summary.assistantTurns
        : visible;
    var turnNum = total > visible ? total - visible : 0;
    for (final n in ctrl.visibleBranchNodes) {
      if (n.role == 'assistant') turnByNode[n.id] = ++turnNum;
    }
    return turnByNode;
  }

  Widget _buildRunsBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<EngineAgentRun> runs,
    String? activeRunId,
    bool canCompare,
  ) {
    if (runs.isEmpty) {
      return FolioEmptyState.compact(
        icon: BistreUiIcon.terminal,
        title: l10n.t(L10nKey.studioRunsEmpty),
        padding: BistreSpacing.symV(4),
      );
    }
    final runIds = [for (final r in runs) r.id];
    void openCompareFor(String runId) => setState(
      () => _selection = _selection.openCompareFor(
        runId,
        runIds: runIds,
        activeRunId: activeRunId,
      ),
    );
    final runsList = SlidingRubricSelectionRail<String>(
      selected: activeRunId,
      itemIds: runIds,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      borderRadius: BistreRadius.control,
      fillColor: studioActiveSelectionFill(theme),
      borderColor: theme.reducedEffects ? theme.borderControl : null,
      barHeight: 16,
      barStartInset: 8,
      builder: (_, keyFor, gliding) => bistreColumn([
        for (var i = 0; i < runs.length; i++) ...[
          if (i > 0) const FolioDivider(),
          buildStudioRunCard(
            theme,
            l10n,
            runs[i],
            ctrl,
            itemKey: keyFor(runs[i].id),
            isSelected: runs[i].id == activeRunId,
            railGliding: gliding,
            onSelectRun: () {
              setState(
                () => _selection = _selection.selectRun(
                  runId: runs[i].id,
                  threadId: runs[i].threadId,
                ),
              );
              unawaited(
                ctrl.toolApprovalController.hydrateRunSteps(runs[i].id),
              );
            },
            onCompare: canCompare ? () => openCompareFor(runs[i].id) : null,
          ),
        ],
      ], max: true),
    );
    final comparePair = _selection.resolveComparePair(
      runIds,
      fallbackBaselineId: activeRunId,
    );
    return bistreColumn(
      [
        if (canCompare && _selection.compareOpen) ...[
          StudioRunComparisonLedger(
            runs: runs,
            controller: ctrl,
            baselineId: comparePair.baselineId,
            candidateId: comparePair.candidateId,
            onPairChanged: (base, cand) => setState(
              () => _selection = _selection.withComparePair(
                baselineId: base,
                candidateId: cand,
              ),
            ),
            reduceMotionOverride: ctrl.reduceMotionOverride,
          ),
          const FolioDivider(),
        ],
        runsList,
      ],
      spacing: 8,
      max: true,
    );
  }

  Widget _buildSourcesBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final sources = ctrl.threadBranchController.threadGrounding;
    if (sources.isEmpty) {
      return FolioEmptyState.compact(
        icon: BistreUiIcon.globe,
        title: l10n.t(L10nKey.studioSourcesEmpty),
        padding: BistreSpacing.symV(4),
      );
    }
    final turnByNode = _turnNumbersByNode(ctrl, sources.length);
    return bistreColumn([
      for (var i = 0; i < sources.length; i++) ...[
        if (i > 0) const FolioDivider(),
        buildGroundingSourceRow(
          theme,
          l10n,
          source: sources[i],
          citationIndex: i + 1,
          turnNumber: turnByNode[sources[i].nodeId],
          quietDesktopActions: true,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onOpenLink: () => ctrl.openLink(sources[i].url),
          onCopyLink: () => unawaited(ctrl.copyText(sources[i].url)),
        ),
      ],
    ], max: true);
  }

  Widget _buildWorkTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final runs = [
      for (final r in ctrl.session.agentRuns)
        if (!r.isSubagent) r,
    ];
    final bgTasks = ctrl.backgroundTasks;
    final sources = ctrl.threadBranchController.threadGrounding;
    final activeRunId = _resolveInspectedRunId(ctrl, runs);
    final toolCalls = activeRunId == null || activeRunId.startsWith('live:')
        ? ctrl.toolApprovalController.toolActivities
        : ctrl.toolApprovalController.toolActivitiesForRun(activeRunId);
    final canCompare = runs.length >= 2;

    Widget section(
      String id,
      String title,
      Widget child, {
      int? count,
      Widget? trailingAction,
      bool defaultOpen = false,
    }) {
      final open = _sectionOverrides[id] ?? defaultOpen;
      return buildCollapsibleStudioSection(
        theme,
        title: title,
        count: count,
        trailingAction: trailingAction,
        open: open,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onToggle: () => setState(() => _sectionOverrides[id] = !open),
        child: child,
      );
    }

    final compareAction = canCompare
        ? EngravedButton(
            key: const ValueKey<String>('studio_compare_toggle'),
            label: l10n.t(
              _selection.compareOpen
                  ? L10nKey.shellClose
                  : L10nKey.studioCompareRuns,
            ),
            compact: true,
            borderless: true,
            quiet: true,
            onPressed: () => setState(
              () => _selection = _selection.toggleCompare(
                activeRunId: activeRunId,
              ),
            ),
          )
        : null;

    final sections = <Widget>[
      if (bgTasks.isNotEmpty)
        BistreSpacing.xy(14, 12).pad(
          StudioBackgroundTasksSection(
            tasks: bgTasks,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onKillTask: ctrl.sessionOpsController.killBackgroundTask,
            onLoadTaskOutput: ctrl.sessionOpsController.getBackgroundTaskOutput,
            onCopyText: ctrl.copyText,
          ),
        ),
      section(
        'runs',
        l10n.t(L10nKey.studioTabRuns),
        _buildRunsBody(theme, l10n, ctrl, runs, activeRunId, canCompare),
        count: runs.length,
        trailingAction: compareAction,
        defaultOpen: runs.isNotEmpty,
      ),
      if (toolCalls.isNotEmpty)
        section(
          'tools',
          l10n.t(L10nKey.chatToolsTitle),
          StudioToolInspectorList(
            entries: toolCalls,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onCopyText: ctrl.copyText,
          ),
          count: toolCalls.length,
          defaultOpen: true,
        ),
      section(
        'sources',
        l10n.t(L10nKey.studioTabSources),
        _buildSourcesBody(theme, l10n, ctrl),
        count: sources.length,
        defaultOpen: sources.isNotEmpty,
      ),
      buildCollapsibleStudioSection(
        theme,
        title: l10n.t(L10nKey.studioTabPrompt),
        open: _nextRequestOpen,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onToggle: _toggleNextRequest,
        child: StudioPromptInspector(
          controller: ctrl,
          reduceMotionOverride: ctrl.reduceMotionOverride,
        ),
      ),
    ];

    return ScrollEdgeFade.singleChild(
      fadeColor: theme.bgSurface,
      padding: BistreSpacing.only(b: 16),
      child: bistreColumn([
        for (var i = 0; i < sections.length; i++) ...[
          if (i > 0) const FolioDivider(),
          sections[i],
        ],
      ], max: true),
    );
  }

  Widget _buildBranchesTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    if (!ctrl.threadStore.dagProjection.hasMultipleBranches) {
      return FolioEmptyState.compact(
        icon: BistreUiIcon.branchTree,
        title: l10n.t(L10nKey.chatBranchesTitle),
        padding: BistreSpacing.xy(16, 20),
      );
    }
    return ScrollEdgeFade.singleChild(
      fadeColor: theme.bgSurface,
      padding: BistreSpacing.only(b: 16),
      child: SidebarActiveBranchTree(
        controller: ctrl,
        onSelectBranchComplete: () {},
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller, sc = ctrl.settingsController;
    final power = ctrl.session.powerStatus;
    final isAwake = power.keepAwakeActive || power.androidFgsActive;
    final needsBatteryAction =
        BistrePowerGuardHost.isAndroid && !power.androidBatteryUnrestricted;
    final tab = sc.workbenchTab;
    final showFooter =
        tab == WorkbenchTab.work && (isAwake || needsBatteryAction);
    final body = FolioSurfaceDeck.indexed(
      index: tab.index,
      itemCount: WorkbenchTab.values.length,
      slidePixels: 6.0,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      itemBuilder: (_, index) => switch (WorkbenchTab.values[index]) {
        WorkbenchTab.work => _buildWorkTab(theme, l10n, ctrl),
        WorkbenchTab.files => ChatFilesTab(controller: ctrl),
        WorkbenchTab.branches => _buildBranchesTab(theme, l10n, ctrl),
      },
    );

    final panel = RepaintBoundary(
      child: ColoredBox(
        color: theme.bgSurface,
        child: bistreColumn([
          ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: BistreSpacing.topBarHeight,
            ),
            child: BistreSpacing.steb(14, 8, 8, 8).pad(
              BistrePanelHeader(
                title: l10n.t(L10nKey.studioTitle),
                titleColor: theme.inkPrimary,
                trailing: bistreCloseButton(
                  l10n.t(L10nKey.shellClose),
                  sc.closeWorkbench,
                  size: 14,
                  dimension: 30,
                ),
              ),
            ),
          ),
          BistreSpacing.steb(14, 0, 14, 8).pad(
            BistreSegmentedControl<WorkbenchTab>(
              key: const ValueKey<String>('workbench_tab_switcher'),
              expand: true,
              ruled: true,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              selected: tab,
              onSelected: sc.setWorkbenchTab,
              options: <BistreSegmentedOption<WorkbenchTab>>[
                BistreSegmentedOption<WorkbenchTab>(
                  value: WorkbenchTab.work,
                  label: l10n.t(L10nKey.studioTabWork),
                ),
                BistreSegmentedOption<WorkbenchTab>(
                  value: WorkbenchTab.files,
                  label: l10n.t(L10nKey.studioTabFiles),
                ),
                BistreSegmentedOption<WorkbenchTab>(
                  value: WorkbenchTab.branches,
                  label: l10n.t(L10nKey.chatBranchesTitle),
                ),
              ],
            ),
          ),
          const FolioDivider(),
          body.exp,
          if (showFooter) ...[
            const FolioDivider(),
            buildStudioKeepAwakeFooter(
              theme,
              l10n,
              isAwake,
              needsBatteryAction,
              ctrl,
            ),
          ],
        ], max: true),
      ),
    );
    if (widget.width case final explicitWidth?) {
      return SizedBox(width: explicitWidth, child: panel);
    }
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final hasComparableRuns =
        ctrl.session.agentRuns.where((r) => !r.isSubagent).length >= 2;
    final expandedCompare =
        _selection.compareOpen &&
        hasComparableRuns &&
        tab == WorkbenchTab.work &&
        viewportWidth >= 720.0;
    final maxPanelWidth = expandedCompare
        ? (viewportWidth - 32.0).clamp(320.0, 560.0)
        : (viewportWidth - 32.0).clamp(240.0, 320.0);
    return panel.constrain(maxWidth: maxPanelWidth);
  }
}
