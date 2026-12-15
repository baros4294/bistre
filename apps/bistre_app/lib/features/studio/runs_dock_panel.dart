import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/smooth_scroll.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/power_guard_host.dart';
import '../shell/controller/folio_controller.dart';
import 'chat_files_tab.dart';
import 'studio_overview_sections.dart';

/// Single-column collapsible Studio workbench (`328 px` wide, docked at >= 960 dp or overlay
/// below; ADR-0022). Surfaces Goal, Subagents, Background tasks, Queued messages, Files,
/// Sources, Other chats running, lazy Next request, and a conditional 1-line keep-awake footer.
class RunsDockPanel extends StatefulWidget {
  const RunsDockPanel({super.key, required this.controller});

  final FolioController controller;

  @override
  State<RunsDockPanel> createState() => _RunsDockPanelState();
}

class _RunsDockPanelState extends State<RunsDockPanel> {
  final Map<String, bool> _sectionOverrides = <String, bool>{};
  bool _nextRequestOpen = false;
  String? _loadedRequestThreadId;

  bool _isOpen(String id, {required bool defaultOpen}) =>
      _sectionOverrides[id] ?? defaultOpen;

  void _toggle(String id, {required bool current}) {
    setState(() => _sectionOverrides[id] = !current);
  }

  void _toggleNextRequest() {
    final opening = !_nextRequestOpen;
    setState(() => _nextRequestOpen = opening);
    final threadId = widget.controller.activeThread?.id;
    if (opening && threadId != null && _loadedRequestThreadId != threadId) {
      _loadedRequestThreadId = threadId;
      unawaited(widget.controller.refreshPromptInspector());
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

    final filesOpen = _isOpen('files', defaultOpen: filesCount > 0);
    final sourcesOpen = _isOpen('sources', defaultOpen: sources.isNotEmpty);
    final runsOpen = _isOpen('runs', defaultOpen: runs.isNotEmpty);

    // Map nodeId -> 1-based assistant turn index for Sources rows.
    final turnByNode = <String, int>{};
    if (sources.isNotEmpty) {
      var turnNum = 0;
      for (final n in ctrl.visibleBranchNodes) {
        if (n.role == 'assistant') {
          turnNum++;
          turnByNode[n.id] = turnNum;
        }
      }
    }

    final sections = <Widget>[
      if (goal != null)
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 14,
            vertical: 12,
          ),
          child: StudioGoalSection(
            goal: goal,
            onClear: () => unawaited(ctrl.setThreadGoal('')),
            onSave: (objective, maxChecks) =>
                unawaited(ctrl.setThreadGoal(objective, maxChecks: maxChecks)),
          ),
        ),
      if (subagents.isNotEmpty)
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 14,
            vertical: 12,
          ),
          child: StudioSubagentsSection(subagents: subagents),
        ),
      if (bgTasks.isNotEmpty)
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 14,
            vertical: 12,
          ),
          child: StudioBackgroundTasksSection(
            tasks: bgTasks,
            onKillTask: ctrl.killBackgroundTask,
          ),
        ),
      if (steering.isNotEmpty)
        _CollapsibleStudioSection(
          title: l10n.t(L10nKey.composerSteerQueued, <String, Object?>{
            'count': steering.length,
          }),
          count: steering.length,
          open: _isOpen('queued', defaultOpen: true),
          onToggle: () =>
              _toggle('queued', current: _isOpen('queued', defaultOpen: true)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < steering.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: InkText(
                        steering[i].content,
                        role: InkTextRole.bodyCompact,
                        color: theme.inkPrimary,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    BistreIconButton(
                      icon: BistreUiIcon.close,
                      size: 12,
                      dimension: 28,
                      semanticsLabel: l10n.t(L10nKey.shellRemove),
                      onPressed: () =>
                          unawaited(ctrl.removeSteeringMessage(steering[i].id)),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      _CollapsibleStudioSection(
        title: l10n.t(L10nKey.studioTabFiles),
        count: filesCount,
        open: filesOpen,
        onToggle: () => _toggle('files', current: filesOpen),
        child: ChatFilesTab(controller: ctrl, embedded: true),
      ),
      _CollapsibleStudioSection(
        title: l10n.t(L10nKey.studioTabSources),
        count: sources.length,
        open: sourcesOpen,
        onToggle: () => _toggle('sources', current: sourcesOpen),
        child: sources.isEmpty
            ? InkText(
                l10n.t(L10nKey.studioSourcesEmpty),
                role: InkTextRole.bodyCompact,
                color: theme.inkMuted,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < sources.length; i++) ...[
                    if (i > 0) const SizedBox(height: BistreSpacing.s8),
                    GroundingSourceRow(
                      source: sources[i],
                      citationIndex: i + 1,
                      turnNumber: turnByNode[sources[i].nodeId],
                      onOpenLink: () =>
                          unawaited(ctrl.openWebLink(sources[i].url)),
                      onCopyLink: () =>
                          unawaited(ctrl.copyText(sources[i].url)),
                    ),
                  ],
                ],
              ),
      ),
      _CollapsibleStudioSection(
        title: l10n.t(L10nKey.studioTabRuns),
        count: runs.length,
        open: runsOpen,
        onToggle: () => _toggle('runs', current: runsOpen),
        child: runs.isEmpty
            ? InkText(
                l10n.t(L10nKey.studioRunsEmpty),
                role: InkTextRole.bodyCompact,
                color: theme.inkMuted,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < runs.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    _RunCard(run: runs[i], controller: ctrl),
                  ],
                ],
              ),
      ),
      _CollapsibleStudioSection(
        title: l10n.t(L10nKey.studioTabPrompt),
        open: _nextRequestOpen,
        onToggle: _toggleNextRequest,
        child: _NextRequestSectionBody(controller: ctrl),
      ),
    ];

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: (MediaQuery.sizeOf(context).width - 32.0).clamp(240.0, 328.0),
      ),
      child: ColoredBox(
        color: theme.bgSurface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 8, 10),
              child: Row(
                children: [
                  BistreIcon(
                    BistreUiIcon.server,
                    size: 15,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InkText(
                      l10n.t(L10nKey.studioTitle),
                      role: InkTextRole.labelStrong,
                      color: theme.inkPrimary,
                    ),
                  ),
                  BistreIconButton(
                    icon: BistreUiIcon.close,
                    size: 14,
                    dimension: 30,
                    semanticsLabel: l10n.t(L10nKey.shellClose),
                    onPressed: ctrl.toggleStudioPane,
                  ),
                ],
              ),
            ),
            const FolioDivider(),
            Expanded(
              child: SmoothScrollable(
                builder: (_, scroll) => SingleChildScrollView(
                  controller: scroll,
                  padding: const EdgeInsetsDirectional.only(bottom: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < sections.length; i++) ...[
                        if (i > 0) const FolioDivider(),
                        sections[i],
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (showFooter) ...[
              const FolioDivider(),
              _KeepAwakeFooter(
                isAwake: isAwake,
                needsBatteryAction: needsBatteryAction,
                controller: ctrl,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Borderless collapsible section header and smoothly revealed body.
class _CollapsibleStudioSection extends StatelessWidget {
  const _CollapsibleStudioSection({
    required this.title,
    this.count,
    required this.open,
    required this.onToggle,
    required this.child,
  });

  final String title;
  final int? count;
  final bool open;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        PressableArea(
          label: title,
          onPressed: onToggle,
          borderRadius: BorderRadius.zero,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 12, 10),
            child: Row(
              children: [
                BistreIcon(
                  open
                      ? BistreUiIcon.chevronDown
                      : (isRtl
                            ? BistreUiIcon.chevronStart
                            : BistreUiIcon.chevronEnd),
                  size: 13,
                  color: theme.inkMuted,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: InkText(
                    title,
                    role: InkTextRole.labelStrong,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (count != null && count! > 0) ...[
                  const SizedBox(width: 6),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.bgCanvas,
                      borderRadius: BistreRadius.full,
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 7,
                        vertical: 1,
                      ),
                      child: InkText(
                        '$count',
                        role: InkTextRole.captionMeta,
                        color: theme.inkSecondary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        DisclosureReveal(
          open: open,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(14, 0, 14, 12),
            child: child,
          ),
        ),
      ],
    );
  }
}

class _NextRequestSectionBody extends StatelessWidget {
  const _NextRequestSectionBody({required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final req = controller.inspectedRequest;
    final err = controller.inspectedRequestError;
    if (err != null) {
      return InkText(
        l10n.tRawKey(err),
        role: InkTextRole.captionMeta,
        color: theme.statusErr,
      );
    }
    if (req == null) {
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: EngravedButton(
          label: l10n.t(L10nKey.chatTurnRawRequest),
          compact: true,
          onPressed: () => unawaited(controller.refreshPromptInspector()),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: InkText(
                '${req.method} ${req.model}',
                role: InkTextRole.captionMeta,
                color: theme.inkSecondary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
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
        const SizedBox(height: 4),
        InkText(
          req.url,
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 240),
          child: ColoredBox(
            color: theme.bgCanvas,
            child: SingleChildScrollView(
              padding: const EdgeInsetsDirectional.all(8),
              child: InkText(
                req.bodyJson,
                role: InkTextRole.codeBlock,
                color: theme.inkSecondary,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _KeepAwakeFooter extends StatelessWidget {
  const _KeepAwakeFooter({
    required this.isAwake,
    required this.needsBatteryAction,
    required this.controller,
  });

  final bool isAwake;
  final bool needsBatteryAction;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 12, 8),
      child: Row(
        children: [
          BistreIcon(
            BistreUiIcon.awake,
            size: 13,
            color: isAwake ? theme.accentBrass : theme.inkMuted,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: InkText(
              isAwake
                  ? l10n.t(L10nKey.studioPowerActive)
                  : l10n.t(L10nKey.studioPowerGuardTitle),
              role: InkTextRole.captionMeta,
              color: theme.inkSecondary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (needsBatteryAction) ...[
            const SizedBox(width: 8),
            EngravedButton(
              label: l10n.t(L10nKey.settingsSleepAndroidBatteryAllow),
              compact: true,
              onPressed: () =>
                  unawaited(controller.requestAndroidBatteryUnrestricted()),
            ),
          ],
        ],
      ),
    );
  }
}

/// One source: `[index]`, title, site, optional `Turn X` badge, cited passage, Open, and Copy link.
class GroundingSourceRow extends StatelessWidget {
  const GroundingSourceRow({
    super.key,
    required this.source,
    this.citationIndex,
    this.turnNumber,
    required this.onOpenLink,
    required this.onCopyLink,
  });

  final EngineGroundingSource source;
  final int? citationIndex;
  final int? turnNumber;
  final VoidCallback onOpenLink;
  final VoidCallback onCopyLink;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final cited = source.citedText;
    return FolioSurface(
      tone: FolioTone.elevated,
      borderRadius: 8,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 4, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.only(top: 2),
            child: citationIndex != null
                ? InkText(
                    '[$citationIndex]',
                    role: InkTextRole.captionMeta,
                    color: theme.accentBrass,
                  )
                : BistreIcon(
                    BistreUiIcon.globe,
                    size: 13,
                    color: theme.accentBrass,
                  ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                InkText(
                  source.title.isEmpty ? source.url : source.title,
                  role: InkTextRole.labelStrong,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                Row(
                  children: [
                    Flexible(
                      child: InkText(
                        source.host,
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (turnNumber != null) ...[
                      const SizedBox(width: 6),
                      InkText(
                        l10n.t(L10nKey.chatSourcesTurnLabel, <String, Object?>{
                          'turn': turnNumber,
                        }),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      ),
                    ],
                  ],
                ),
                if (cited != null && cited.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  InkText(
                    cited,
                    role: InkTextRole.bodyCompact,
                    color: theme.inkSecondary,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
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
}

class _RunCard extends StatelessWidget {
  const _RunCard({required this.run, required this.controller});

  final EngineAgentRun run;
  final FolioController controller;

  static L10nKey? _modeKey(String mode) => switch (mode) {
    'act' || 'chat' || 'code' || 'build' => L10nKey.modeAct,
    'plan' => L10nKey.modePlan,
    _ => null,
  };

  static L10nKey _statusKey(String status) => switch (status) {
    'running' => L10nKey.studioRunStatusRunning,
    'waiting_approval' => L10nKey.studioRunStatusWaitingApproval,
    'waiting_for_tasks' => L10nKey.studioRunStatusWaitingForTasks,
    'backoff_wait' => L10nKey.studioRunStatusBackoffWait,
    'sleep_paused' => L10nKey.studioRunStatusSleepPaused,
    'indeterminate_halt' => L10nKey.studioRunStatusIndeterminateHalt,
    'completed' => L10nKey.studioRunStatusCompleted,
    'cancelled' => L10nKey.studioRunStatusCancelled,
    _ => L10nKey.studioRunStatusFailed,
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final statusBadge = switch (run.status) {
      'running' => WaxSealStatus.neutral,
      'waiting_approval' ||
      'waiting_for_tasks' ||
      'backoff_wait' => WaxSealStatus.warn,
      'completed' => WaxSealStatus.ok,
      'indeterminate_halt' || 'failed' => WaxSealStatus.error,
      _ => WaxSealStatus.neutral,
    };

    final thread = controller.threads
        .where((t) => t.id == run.threadId)
        .firstOrNull;
    final runTitle = thread == null || thread.title.trim().isEmpty
        ? l10n.t(L10nKey.shellThreadDefaultTitle)
        : thread.title;
    final modeKey = _modeKey(run.mode);
    final meta = l10n.joinMeta(<String>[
      if (modeKey != null) l10n.t(modeKey),
      l10n.t(L10nKey.studioRunStep, <String, Object?>{
        'step': run.stepIndex + 1,
      }),
      FolioController.formatMicrosUsd(run.costMicros, showSubCent: true),
    ]);
    return FolioSurface(
      tone: FolioTone.elevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: InkText(
                  runTitle,
                  role: InkTextRole.labelStrong,
                  color: theme.inkPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              WaxSealBadge(
                label: l10n.t(_statusKey(run.status)),
                status: statusBadge,
              ),
            ],
          ),
          const SizedBox(height: 4),
          InkText(meta, role: InkTextRole.captionMeta, color: theme.inkMuted),
          if (run.status == 'indeterminate_halt') ...[
            const SizedBox(height: 8),
            InkText(
              l10n.t(L10nKey.diagRunIndeterminateHalt),
              role: InkTextRole.captionMeta,
              color: theme.statusErr,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: EngravedButton(
                    label: l10n.t(L10nKey.studioConfirmCompleted),
                    compact: true,
                    onPressed: () => unawaited(
                      controller.resolveIndeterminateRun(
                        run.id,
                        confirmCompleted: true,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: EngravedButton(
                    label: l10n.t(L10nKey.studioRetryStep),
                    primary: true,
                    compact: true,
                    onPressed: () => unawaited(
                      controller.resolveIndeterminateRun(
                        run.id,
                        confirmCompleted: false,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
