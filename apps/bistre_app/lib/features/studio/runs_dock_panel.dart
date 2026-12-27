import 'dart:async';

import 'package:flutter/widgets.dart';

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
import 'chat_files_tab.dart';
import 'studio_overview_sections.dart';
import 'studio_prompt_inspector.dart';
import 'studio_run_card.dart';
import 'studio_run_comparison.dart';
import 'studio_section_header.dart';
import 'studio_tool_inspector.dart';

export 'studio_run_card.dart' show buildGroundingSourceRow;

/// Unified right-side editorial Workbench (`320 px` docked rail, expanding up to `560 px`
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
  late bool _compareOpen = widget.initialCompareOpen;
  String? _compareBaselineId;
  String? _compareCandidateId;
  String? _loadedRequestThreadId;

  @override
  Listenable get listenedController => widget.controller;
  @override
  void onListenedControllerChanged() {
    if (mounted) setState(_syncNextRequestForActiveThread);
  }

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.agentRunController.ensureAgentRunsLoaded());
    unawaited(widget.controller.refreshThreadSummary());
  }

  @override
  void didUpdateWidget(covariant RunsDockPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _syncNextRequestForActiveThread();
    }
  }

  void _syncNextRequestForActiveThread() {
    final tid = widget.controller.activeThread?.id;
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

  bool _isOpen(String id, {required bool defaultOpen}) =>
      _sectionOverrides[id] ?? defaultOpen;

  void _toggle(String id, {required bool current}) {
    setState(() => _sectionOverrides[id] = !current);
  }

  void _toggleNextRequest() {
    final opening = !_nextRequestOpen;
    setState(() => _nextRequestOpen = opening);
    if (opening) {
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
  }

  Map<String, int> _turnNumbersByNode(FolioController ctrl, int sourceCount) {
    final turnByNode = <String, int>{};
    if (sourceCount == 0) return turnByNode;
    final visibleAssistants = ctrl.visibleBranchNodes
        .where((n) => n.role == 'assistant')
        .length;
    final summary = ctrl.activeThreadSummary;
    final totalAssistants =
        summary != null && summary.threadId == ctrl.activeThread?.id
        ? summary.assistantTurns
        : visibleAssistants;
    var turnNum = totalAssistants > visibleAssistants
        ? totalAssistants - visibleAssistants
        : 0;
    for (final n in ctrl.visibleBranchNodes) {
      if (n.role == 'assistant') {
        turnNum++;
        turnByNode[n.id] = turnNum;
      }
    }
    return turnByNode;
  }

  Widget _buildWorkTab(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final runs = [
      for (final r in ctrl.agentRuns)
        if (!r.isSubagent) r,
    ];
    final bgTasks = ctrl.backgroundTasks;
    final toolCalls = ctrl.toolApprovalController.toolActivities;
    final sources = ctrl.threadBranchController.threadGrounding;
    final turnByNode = _turnNumbersByNode(ctrl, sources.length);
    final activeThreadId = ctrl.activeThread?.id;
    final activeRunId = activeThreadId == null
        ? null
        : runs.where((r) => r.threadId == activeThreadId).firstOrNull?.id;
    final railFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgSurface,
          );

    Widget section(
      String id,
      String title,
      Widget child, {
      int? count,
      Widget? trailingAction,
      bool defaultOpen = false,
    }) {
      final open = _isOpen(id, defaultOpen: defaultOpen);
      return buildCollapsibleStudioSection(
        theme,
        title: title,
        count: count,
        trailingAction: trailingAction,
        open: open,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onToggle: () => _toggle(id, current: open),
        child: child,
      );
    }

    Widget emptyRow(BistreUiIcon icon, L10nKey key) => FolioEmptyState.compact(
      icon: icon,
      title: l10n.t(key),
      padding: BistreSpacing.symV(4),
    );

    final canCompare = runs.length >= 2;
    final compareAction = canCompare
        ? EngravedButton(
            key: const ValueKey<String>('studio_compare_toggle'),
            label: l10n.t(
              _compareOpen ? L10nKey.shellClose : L10nKey.studioCompareRuns,
            ),
            compact: true,
            borderless: true,
            quiet: true,
            onPressed: () => setState(() {
              _compareOpen = !_compareOpen;
              if (_compareOpen && activeRunId != null) {
                _compareBaselineId ??= activeRunId;
              }
            }),
          )
        : null;

    final runsList = SlidingRubricSelectionRail<String>(
      selected: activeRunId,
      itemIds: [for (final r in runs) r.id],
      reduceMotionOverride: ctrl.reduceMotionOverride,
      borderRadius: BistreRadius.control,
      fillColor: railFill,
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
            railGliding: gliding,
            onCompare: canCompare
                ? () => setState(() {
                    _compareOpen = true;
                    _compareBaselineId = activeRunId ?? runs.first.id;
                    _compareCandidateId = runs[i].id == _compareBaselineId
                        ? runs
                              .firstWhere(
                                (r) => r.id != _compareBaselineId,
                                orElse: () => runs.last,
                              )
                              .id
                        : runs[i].id;
                  })
                : null,
          ),
        ],
      ], max: true),
    );

    final runsBody = runs.isEmpty
        ? emptyRow(BistreUiIcon.terminal, L10nKey.studioRunsEmpty)
        : bistreColumn(
            [
              if (canCompare && _compareOpen) ...[
                StudioRunComparisonLedger(
                  runs: runs,
                  controller: ctrl,
                  initialBaselineId: _compareBaselineId ?? activeRunId,
                  initialCandidateId: _compareCandidateId,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                ),
                const FolioDivider(),
              ],
              runsList,
            ],
            spacing: 8,
            max: true,
          );

    final sourcesBody = sources.isEmpty
        ? emptyRow(BistreUiIcon.globe, L10nKey.studioSourcesEmpty)
        : bistreColumn([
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

    final sections = <Widget>[
      if (bgTasks.isNotEmpty)
        BistreSpacing.xy(14, 12).pad(
          StudioBackgroundTasksSection(
            tasks: bgTasks,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onKillTask: ctrl.sessionOpsController.killBackgroundTask,
          ),
        ),
      section(
        'runs',
        l10n.t(L10nKey.studioTabRuns),
        runsBody,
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
        sourcesBody,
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final power = ctrl.powerStatus;
    final isAwake = power.keepAwakeActive || power.androidFgsActive;
    final needsBatteryAction =
        BistrePowerGuardHost.isAndroid && !power.androidBatteryUnrestricted;
    final showFooter =
        ctrl.workbenchTab == WorkbenchTab.work &&
        (isAwake || needsBatteryAction);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final slideSign =
        (ctrl.workbenchTab == WorkbenchTab.files ? 1.0 : -1.0) *
        (isRtl ? -1.0 : 1.0);

    final body = FolioSwitchTransition(
      transitionKey: ctrl.workbenchTab,
      beginOffset: Offset(0.03 * slideSign, 0),
      beginOpacity: 0.15,
      duration: BistreMotion.arriving,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: switch (ctrl.workbenchTab) {
        WorkbenchTab.work => _buildWorkTab(theme, l10n, ctrl),
        WorkbenchTab.files => ChatFilesTab(controller: ctrl),
      },
    );

    final panel = ColoredBox(
      color: theme.bgSurface,
      child: bistreColumn([
        BistreSpacing.steb(14, 11, 8, 9).pad(
          BistrePanelHeader(
            title: l10n.t(L10nKey.studioTitle),
            titleColor: theme.inkPrimary,
            trailing: bistreCloseButton(
              l10n.t(L10nKey.shellClose),
              ctrl.closeWorkbench,
              size: 14,
              dimension: 30,
            ),
          ),
        ),
        BistreSpacing.steb(14, 2, 14, 10).pad(
          BistreSegmentedControl<WorkbenchTab>(
            key: const ValueKey<String>('workbench_tab_switcher'),
            expand: true,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            selected: ctrl.workbenchTab,
            onSelected: ctrl.setWorkbenchTab,
            options: <BistreSegmentedOption<WorkbenchTab>>[
              BistreSegmentedOption<WorkbenchTab>(
                value: WorkbenchTab.work,
                label: l10n.t(L10nKey.studioTabWork),
              ),
              BistreSegmentedOption<WorkbenchTab>(
                value: WorkbenchTab.files,
                label: l10n.t(L10nKey.studioTabFiles),
              ),
            ],
          ),
        ),
        const FolioDivider(),
        body.exp,
        if (showFooter) ...[
          const FolioDivider(),
          _keepAwakeFooter(theme, l10n, isAwake, needsBatteryAction, ctrl),
        ],
      ], max: true),
    );
    if (widget.width case final explicitWidth?) {
      return SizedBox(width: explicitWidth, child: panel);
    }
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final hasComparableRuns =
        ctrl.agentRuns.where((r) => !r.isSubagent).length >= 2;
    final expandedCompare =
        _compareOpen &&
        hasComparableRuns &&
        ctrl.workbenchTab == WorkbenchTab.work &&
        viewportWidth >= 720.0;
    final maxPanelWidth = expandedCompare
        ? (viewportWidth - 32.0).clamp(320.0, 560.0)
        : (viewportWidth - 32.0).clamp(240.0, 320.0);
    return panel.constrain(maxWidth: maxPanelWidth);
  }
}

Widget _keepAwakeFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  bool isAwake,
  bool needsBatteryAction,
  FolioController controller,
) => BistreSpacing.steb(14, 9, 12, 9).pad(
  bistreRow(
    [
      BistreUiIcon.awake.glyph(
        13,
        isAwake ? theme.accentBrass : theme.inkMuted,
      ),
      InkText.caption(
        isAwake
            ? l10n.t(L10nKey.studioPowerActive)
            : l10n.t(L10nKey.studioPowerGuardTitle),
        color: theme.inkSecondary,
        singleLine: true,
      ).exp,
      if (needsBatteryAction)
        EngravedButton(
          label: l10n.t(L10nKey.settingsSleepAndroidBatteryAllow),
          compact: true,
          onPressed: () => unawaited(
            controller.hostHandoffController
                .requestAndroidBatteryUnrestricted(),
          ),
        ),
    ],
    spacing: 8,
    max: true,
  ),
);
