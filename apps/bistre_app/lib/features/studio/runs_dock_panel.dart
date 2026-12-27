import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_controls.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/power_guard_host.dart';
import '../settings/shell/settings_helpers.dart'
    show SettingsControllerListenerMixin;
import '../shell/controller/folio_controller.dart';
import 'chat_files_tab.dart';
import 'studio_overview_sections.dart';
import 'studio_run_card.dart';
import 'studio_section_header.dart';

export 'studio_run_card.dart' show buildGroundingSourceRow;

/// Unified right-side editorial Workbench (`320 px` wide, docked at >= 960 dp or overlay below).
/// Switches between `Work` (background tasks, runs, sources, prompt inspector) and `Files`
/// (grouped changesets and chat files).
class RunsDockPanel extends StatefulWidget {
  const RunsDockPanel({super.key, required this.controller});

  final FolioController controller;

  @override
  State<RunsDockPanel> createState() => _RunsDockPanelState();
}

class _RunsDockPanelState extends State<RunsDockPanel>
    with SettingsControllerListenerMixin<RunsDockPanel> {
  final Map<String, bool> _sectionOverrides = <String, bool>{};
  bool _nextRequestOpen = false;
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
    final sources = ctrl.threadBranchController.threadGrounding;

    final turnByNode = <String, int>{};
    if (sources.isNotEmpty) {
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
    }

    Widget section(
      String id,
      String title,
      Widget child, {
      int? count,
      bool defaultOpen = false,
    }) {
      final open = _isOpen(id, defaultOpen: defaultOpen);
      return buildCollapsibleStudioSection(
        theme,
        title: title,
        count: count,
        open: open,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onToggle: () => _toggle(id, current: open),
        child: child,
      );
    }

    Widget hairlineList(
      int count,
      BistreUiIcon emptyIcon,
      L10nKey emptyKey,
      Widget Function(int) row,
    ) => count == 0
        ? BistreSpacing.symV(6).pad(
            bistreRow([
              emptyIcon.glyph(13, theme.inkMuted),
              InkText.compact(l10n.t(emptyKey), color: theme.inkMuted).exp,
            ], spacing: 8),
          )
        : bistreColumn([
            for (var i = 0; i < count; i++) ...[
              if (i > 0) const FolioDivider(),
              row(i),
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
        hairlineList(
          runs.length,
          BistreUiIcon.terminal,
          L10nKey.studioRunsEmpty,
          (i) => buildStudioRunCard(theme, l10n, runs[i], ctrl),
        ),
        count: runs.length,
        defaultOpen: runs.isNotEmpty,
      ),
      section(
        'sources',
        l10n.t(L10nKey.studioTabSources),
        hairlineList(
          sources.length,
          BistreUiIcon.globe,
          L10nKey.studioSourcesEmpty,
          (i) => buildGroundingSourceRow(
            theme,
            l10n,
            source: sources[i],
            citationIndex: i + 1,
            turnNumber: turnByNode[sources[i].nodeId],
            onOpenLink: () => ctrl.openLink(sources[i].url),
            onCopyLink: () => unawaited(ctrl.copyText(sources[i].url)),
          ),
        ),
        count: sources.length,
        defaultOpen: sources.isNotEmpty,
      ),
      buildCollapsibleStudioSection(
        theme,
        title: l10n.t(L10nKey.studioTabPrompt),
        open: _nextRequestOpen,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onToggle: _toggleNextRequest,
        child: _nextRequestSectionBody(theme, l10n, ctrl),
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

    final body = FolioSwitchTransition(
      transitionKey: ctrl.workbenchTab,
      beginOffset: Offset(
        ctrl.workbenchTab == WorkbenchTab.files ? 0.03 : -0.03,
        0,
      ),
      beginOpacity: 0.15,
      duration: BistreMotion.arriving,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: switch (ctrl.workbenchTab) {
        WorkbenchTab.work => _buildWorkTab(theme, l10n, ctrl),
        WorkbenchTab.files => ChatFilesTab(controller: ctrl),
      },
    );

    return ColoredBox(
      color: theme.bgSurface,
      child: bistreColumn([
        BistreSpacing.steb(14, 12, 8, 8).pad(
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
    ).constrain(
      maxWidth: (MediaQuery.sizeOf(context).width - 32.0).clamp(240.0, 320.0),
    );
  }
}

Widget _dockIconBtn(BistreUiIcon icon, String label, VoidCallback onPressed) =>
    BistreIconButton(
      icon: icon,
      size: 13,
      dimension: 28,
      semanticsLabel: label,
      onPressed: onPressed,
    );

String _prettyRequestJson(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '{}';
  try {
    return const JsonEncoder.withIndent('  ').convert(jsonDecode(trimmed));
  } on FormatException {
    return raw;
  }
}

Widget _nextRequestSectionBody(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) {
  final req = controller.threadWorkspaceController.inspectedRequest;
  final err = controller.threadWorkspaceController.inspectedRequestError;
  if (err != null) {
    return BistreLiveStatus.text(l10n.tRawKey(err), color: theme.statusErr);
  }
  if (req == null) {
    return EngravedButton(
      label: l10n.t(L10nKey.chatTurnRawRequest),
      compact: true,
      onPressed: () => unawaited(
        controller.threadWorkspaceController.refreshPromptInspector(),
      ),
    ).align(AlignmentDirectional.centerStart);
  }
  final prettyBody = _prettyRequestJson(req.bodyJson);
  return bistreColumn(
    [
      bistreColumn(
        [
          bistreRow(
            [
              InkText(
                req.method,
                role: InkTextRole.codeBlock,
                color: theme.accentBrass,
                fontWeight: FontWeight.w600,
                singleLine: true,
              ),
              InkText.caption(
                req.model,
                color: theme.inkPrimary,
                singleLine: true,
              ).exp,
              _dockIconBtn(
                BistreUiIcon.copy,
                l10n.t(L10nKey.chatActionCopy),
                () => unawaited(controller.copyText(prettyBody)),
              ),
              _dockIconBtn(
                BistreUiIcon.refresh,
                l10n.t(L10nKey.studioTabPrompt),
                () => unawaited(
                  controller.threadWorkspaceController.refreshPromptInspector(),
                ),
              ),
            ],
            spacing: 6,
            max: true,
          ),
          InkText.caption(
            req.url,
            color: theme.inkMuted,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textDirection: TextDirection.ltr,
          ),
        ],
        spacing: 2,
        start: true,
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          color: theme.codeCardSurface,
          border: BorderDirectional(
            start: BorderSide(
              color: theme.reducedEffects
                  ? theme.borderControl
                  : theme.accentBrass.withValues(alpha: 0.45),
              width: 2,
            ),
            top: BorderSide(
              color: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
            ),
            bottom: BorderSide(
              color: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
            ),
          ),
        ),
        child: ScrollEdgeFade.singleChild(
          fadeColor: theme.codeCardSurface,
          padding: const EdgeInsetsDirectional.all(10),
          child: InkText(
            prettyBody,
            role: InkTextRole.codeBlock,
            color: theme.inkSecondary,
          ),
        ),
      ).constrain(maxHeight: 240),
    ],
    spacing: 8,
    max: true,
  );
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
