import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/power_guard_host.dart';
import '../chat/feed/content_direction.dart';
import '../settings/shell/settings_helpers.dart'
    show SettingsControllerListenerMixin;
import '../shell/controller/folio_controller.dart';
import '../subagents/subagent_overlay_coordinator.dart'
    show buildStudioSubagentSections;
import 'chat_files_tab.dart';
import 'studio_overview_sections.dart';
import 'studio_run_card.dart';
import 'studio_section_header.dart';

/// Single-column collapsible Studio workbench (`328 px` wide, docked at >= 960 dp or overlay
/// below; ADR-0022). Surfaces Goal, Subagents, Background tasks, Queued messages, Files,
/// Sources, Other chats running, lazy Next request, and a conditional 1-line keep-awake footer.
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
  void onListenedControllerChanged() => _syncNextRequestForActiveThread();

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.ensureAgentRunsLoaded());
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
      unawaited(widget.controller.refreshPromptInspector());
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
              widget.controller.inspectedRequest == null)) {
        _loadedRequestThreadId = threadId;
        unawaited(widget.controller.refreshPromptInspector());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final power = ctrl.powerStatus;
    final allRuns = ctrl.agentRuns;
    final subagents = allRuns
        .where((r) => r.isSubagent)
        .toList(growable: false);
    final runs = allRuns.where((r) => !r.isSubagent).toList(growable: false);
    final steering = ctrl.pendingSteering;
    final goal = ctrl.threadGoal;
    final bgTasks = ctrl.backgroundTasks;
    final filesCount = ctrl.chatFiles.length + ctrl.checkpoints.length;
    final sources = ctrl.threadGrounding;
    final isAwake = power.keepAwakeActive || power.androidFgsActive;
    final needsBatteryAction =
        BistrePowerGuardHost.isAndroid && !power.androidBatteryUnrestricted;
    final showFooter = isAwake || needsBatteryAction;

    // Map nodeId -> 1-based assistant turn index for Sources rows, offsetting by
    // unloaded earlier turns when the lightweight thread summary (`A-076`) reports more.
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

    Widget padded(Widget child) => BistreSpacing.xy(14, 12).pad(child);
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
        onToggle: () => _toggle(id, current: open),
        child: child,
      );
    }

    Widget listOrEmpty(int count, L10nKey emptyKey, Widget Function(int) row) =>
        count == 0
        ? InkText.compact(l10n.t(emptyKey), color: theme.inkMuted)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s8,
            children: [for (var i = 0; i < count; i++) row(i)],
          );
    final sections = <Widget>[
      if (goal != null)
        padded(
          StudioGoalSection(
            goal: goal,
            onClear: () => unawaited(ctrl.setThreadGoal('')),
            onSave: (objective, maxChecks) =>
                unawaited(ctrl.setThreadGoal(objective, maxChecks: maxChecks)),
          ),
        ),
      if (bgTasks.isNotEmpty)
        padded(
          StudioBackgroundTasksSection(
            tasks: bgTasks,
            onKillTask: ctrl.killBackgroundTask,
          ),
        ),
      if (subagents.isNotEmpty)
        ...buildStudioSubagentSections(
          ctrl,
          subagents,
          padded: padded,
          section: section,
          l10n: l10n,
        ),
      if (steering.isNotEmpty)
        section(
          'queued',
          l10n.t(L10nKey.composerSteerQueued, {'count': steering.length}),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              for (final s in steering)
                Row(
                  children: [
                    InkText.compact(
                      s.content,
                      color: theme.inkPrimary,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ).exp,
                    bistreCloseButton(
                      l10n.t(L10nKey.shellRemove),
                      () => unawaited(ctrl.removeSteeringMessage(s.id)),
                      size: 12,
                    ),
                  ],
                ),
            ],
          ),
          count: steering.length,
          defaultOpen: true,
        ),
      section(
        'files',
        l10n.t(L10nKey.studioTabFiles),
        ChatFilesTab(controller: ctrl, embedded: true),
        count: filesCount,
        defaultOpen: filesCount > 0,
      ),
      section(
        'sources',
        l10n.t(L10nKey.studioTabSources),
        listOrEmpty(
          sources.length,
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
      section(
        'runs',
        l10n.t(L10nKey.studioTabRuns),
        listOrEmpty(
          runs.length,
          L10nKey.studioRunsEmpty,
          (i) => buildStudioRunCard(theme, l10n, runs[i], ctrl),
        ),
        count: runs.length,
        defaultOpen: runs.isNotEmpty,
      ),
      buildCollapsibleStudioSection(
        theme,
        title: l10n.t(L10nKey.studioTabPrompt),
        open: _nextRequestOpen,
        onToggle: _toggleNextRequest,
        child: _nextRequestSectionBody(theme, l10n, ctrl),
      ),
    ];

    return ColoredBox(
      color: theme.bgSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BistreSpacing.steb(14, 10, 8, 10).pad(
            Row(
              spacing: 8,
              children: [
                const BistreIcon.accent(BistreUiIcon.server, size: 15),
                InkText.label(
                  l10n.t(L10nKey.studioTitle),
                  color: theme.inkPrimary,
                  isHeader: true,
                ).exp,
                bistreCloseButton(
                  l10n.t(L10nKey.shellClose),
                  ctrl.toggleStudioPane,
                  size: 14,
                  dimension: 30,
                ),
              ],
            ),
          ),
          const FolioDivider(),
          ScrollEdgeFade.singleChild(
            fadeColor: theme.bgSurface,
            padding: BistreSpacing.only(b: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < sections.length; i++) ...[
                  if (i > 0) const FolioDivider(),
                  sections[i],
                ],
              ],
            ),
          ).exp,
          if (showFooter) ...[
            const FolioDivider(),
            _keepAwakeFooter(theme, l10n, isAwake, needsBatteryAction, ctrl),
          ],
        ],
      ),
    ).constrain(
      maxWidth: (MediaQuery.sizeOf(context).width - 32.0).clamp(240.0, 328.0),
    );
  }
}

Widget _nextRequestSectionBody(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) {
  final req = controller.inspectedRequest;
  final err = controller.inspectedRequestError;
  if (err != null) {
    return BistreLiveStatus.text(l10n.tRawKey(err), color: theme.statusErr);
  }
  if (req == null) {
    return EngravedButton(
      label: l10n.t(L10nKey.chatTurnRawRequest),
      compact: true,
      onPressed: () => unawaited(controller.refreshPromptInspector()),
    ).align(AlignmentDirectional.centerStart);
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 6,
    children: [
      Row(
        children: [
          InkText.caption(
            '${req.method} ${req.model}',
            color: theme.inkSecondary,
            singleLine: true,
          ).exp,
          BistreIconButton(
            icon: BistreUiIcon.copy,
            size: 13,
            dimension: 28,
            semanticsLabel: l10n.t(L10nKey.chatActionCopy),
            onPressed: () => unawaited(controller.copyText(req.bodyJson)),
          ),
          BistreIconButton(
            icon: BistreUiIcon.refresh,
            size: 13,
            dimension: 28,
            semanticsLabel: l10n.t(L10nKey.studioTabPrompt),
            onPressed: () => unawaited(controller.refreshPromptInspector()),
          ),
        ],
      ),
      InkText.caption(req.url, maxLines: 2, overflow: TextOverflow.ellipsis),
      ColoredBox(
        color: theme.bgCanvas,
        child: ScrollEdgeFade.singleChild(
          fadeColor: theme.bgCanvas,
          padding: const EdgeInsetsDirectional.all(8),
          child: InkText(
            req.bodyJson,
            role: InkTextRole.codeBlock,
            color: theme.inkSecondary,
          ),
        ),
      ).constrain(maxHeight: 240),
    ],
  );
}

Widget _keepAwakeFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  bool isAwake,
  bool needsBatteryAction,
  FolioController controller,
) => BistreSpacing.steb(14, 8, 12, 8).pad(
  Row(
    spacing: 8,
    children: [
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
          onPressed: () =>
              unawaited(controller.requestAndroidBatteryUnrestricted()),
        ),
    ],
  ),
);

/// One source: `[index]`, title, site, optional `Turn X` badge, cited passage, Open, and Copy link.
Widget buildGroundingSourceRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineGroundingSource source,
  int? citationIndex,
  required VoidCallback onOpenLink,
  required VoidCallback onCopyLink,
  int? turnNumber,
}) {
  final cited = source.citedText;
  return FolioSurface(
    tone: FolioTone.elevated,
    borderRadius: BistreRadius.r8,
    padding: BistreSpacing.steb(10, 8, 4, 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BistreSpacing.only(t: 2).pad(
          citationIndex != null
              ? InkText.caption('[$citationIndex]', color: theme.accentBrass)
              : const BistreIcon.accent(BistreUiIcon.globe, size: 13),
        ),
        const SizedBox(width: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            OwnDirection(
              text: source.title.isEmpty ? source.url : source.title,
              child: InkText.label(
                source.title.isEmpty ? source.url : source.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Row(
              spacing: 6,
              children: [
                InkText.caption(
                  source.host,
                  singleLine: true,
                  textDirection: TextDirection.ltr,
                ).flexible,
                if (turnNumber != null)
                  InkText.caption(
                    l10n.t(L10nKey.chatSourcesTurnLabel, <String, Object?>{
                      'turn': turnNumber,
                    }),
                  ),
              ],
            ),
            if (cited != null && cited.isNotEmpty) ...[
              const SizedBox(height: 4),
              InkText.compact(
                cited,
                color: theme.inkSecondary,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ],
        ).exp,
        BistreIconButton(
          icon: BistreUiIcon.globe,
          size: 13,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.chatSourceOpen),
          onPressed: onOpenLink,
        ),
        BistreIconButton(
          icon: BistreUiIcon.copy,
          size: 13,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.chatSourcesCopyUrl),
          onPressed: onCopyLink,
        ),
      ],
    ),
  );
}
