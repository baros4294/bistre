import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/bistre_decorations.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/disclosure_reveal.dart';
import '../../design/fuzzy_search.dart';
import '../../design/ink_primitives.dart';
import '../../design/press_feedback.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/power_guard_host.dart';
import '../shell/folio_controller.dart';
import 'chat_files_tab.dart';
import 'studio_overview_sections.dart';

/// Multi-tab right-hand Studio Pane (`328px` wide, hidden by default) hosting:
/// - `[Runs]`: OS Sleep & Disruption Guard, active/recent SQLite-journaled runs, `INDETERMINATE_HALT`
///   reconciliation, and mid-stream steering queue.
/// - `[Files]`: the chat's files, sent, made, and edited (`chat_files_tab.dart`).
/// - `[Story]` & `[Prompt]`: Story Bible & Live Prompt Inspector tabs.
/// - `[Sources]`: web pages the chat's replies used, parsed in core.
/// Computes top padding so a 14 px task icon aligns optically with line 1 of `bodyCompact`.
double _todoIconTop(BuildContext context, BistreThemeData theme) {
  final style = BistreTypography.bodyCompact(
    theme.inkPrimary,
    config: theme.typography,
  );
  final lineHeight =
      MediaQuery.textScalerOf(context).scale(style.fontSize ?? 14.0) *
      (style.height ?? 1.44);
  final iconRendered = 14.0 * iconScaleOf(context);
  return ((lineHeight - iconRendered) / 2.0).clamp(0.0, 12.0);
}

class RunsDockPanel extends StatelessWidget {
  const RunsDockPanel({
    super.key,
    required this.controller,
    this.storyTabBuilder,
    this.promptTabBuilder,
  });

  final FolioController controller;
  final WidgetBuilder? storyTabBuilder;
  final WidgetBuilder? promptTabBuilder;

  static const List<(StudioTab, L10nKey, BistreUiIcon)> _tabs =
      <(StudioTab, L10nKey, BistreUiIcon)>[
        (StudioTab.runs, L10nKey.studioTabRuns, BistreUiIcon.awake),
        (StudioTab.files, L10nKey.studioTabFiles, BistreUiIcon.folder),
        (StudioTab.story, L10nKey.studioTabStory, BistreUiIcon.bookOpen),
        (StudioTab.prompt, L10nKey.studioTabPrompt, BistreUiIcon.eye),
        (StudioTab.sources, L10nKey.studioTabSources, BistreUiIcon.globe),
      ];

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeTab = controller.studioTab;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 328),
      child: ColoredBox(
        color: theme.bgSurface,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 8, 8),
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
                  const SizedBox(width: 4),
                  BistreIconButton(
                    icon: BistreUiIcon.close,
                    size: 14,
                    dimension: 28,
                    semanticsLabel: l10n.t(L10nKey.shellClose),
                    onPressed: controller.toggleStudioPane,
                  ),
                ],
              ),
            ),
            const FolioDivider(),
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 12, 8),
              child: _StudioTabSwitcher(
                tabs: _tabs,
                activeTab: activeTab,
                onSelected: controller.setStudioTab,
              ),
            ),
            const FolioDivider(),
            Expanded(
              child: switch (activeTab) {
                StudioTab.runs => _RunsTabBody(controller: controller),
                StudioTab.files => ChatFilesTab(controller: controller),
                StudioTab.story =>
                  storyTabBuilder?.call(context) ??
                      const _StoryPlaceholderBody(
                        titleKey: L10nKey.studioTabStory,
                        bodyKey: L10nKey.storyCodexTitle,
                      ),
                StudioTab.prompt =>
                  promptTabBuilder?.call(context) ??
                      const _StoryPlaceholderBody(
                        titleKey: L10nKey.storyInspectorTitle,
                        bodyKey: L10nKey.storyInspectorLoreTrace,
                      ),
                StudioTab.sources => _SourcesTabBody(controller: controller),
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Collapsible vertical fuzzy-searchable tab switcher for Studio (zero horizontal clipping).
class _StudioTabSwitcher extends StatefulWidget {
  const _StudioTabSwitcher({
    required this.tabs,
    required this.activeTab,
    required this.onSelected,
  });

  final List<(StudioTab, L10nKey, BistreUiIcon)> tabs;
  final StudioTab activeTab;
  final ValueChanged<StudioTab> onSelected;

  @override
  State<_StudioTabSwitcher> createState() => _StudioTabSwitcherState();
}

class _StudioTabSwitcherState extends State<_StudioTabSwitcher> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final active = widget.tabs.firstWhere(
      (t) => t.$1 == widget.activeTab,
      orElse: () => widget.tabs.first,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PressableArea(
          key: const ValueKey<String>('studio_tab_switcher_toggle'),
          label: l10n.t(active.$2),
          onPressed: () => setState(() => _open = !_open),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgElevated,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: _open ? theme.accentBrass : theme.borderHairline,
              ),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 10,
                vertical: 8,
              ),
              child: Row(
                children: [
                  BistreIcon(active.$3, size: 14, color: theme.accentWax),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InkText(
                      l10n.t(active.$2),
                      role: InkTextRole.labelStrong,
                      color: theme.inkPrimary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 6),
                  BistreIcon(
                    _open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
                    size: 12,
                    color: theme.inkMuted,
                  ),
                ],
              ),
            ),
          ),
        ),
        DisclosureReveal(
          open: _open,
          child: Padding(
            padding: const EdgeInsetsDirectional.only(top: 6),
            child: VerticalFuzzyPicker<(StudioTab, L10nKey, BistreUiIcon)>(
              searchFieldKey: const ValueKey<String>('studio_tabs_search'),
              items: widget.tabs,
              maxHeight: 220,
              searchPlaceholder: l10n.t(L10nKey.studioSearchTabs),
              labelOf: (t) => l10n.t(t.$2),
              searchFieldsOf: (t) => <String>[l10n.t(t.$2), t.$1.name],
              leadingOf: (t, selected) => BistreIcon(
                t.$3,
                size: 14,
                color: selected ? theme.accentWax : theme.inkSecondary,
              ),
              isSelected: (t) => t.$1 == widget.activeTab,
              onSelected: (t) {
                setState(() => _open = false);
                widget.onSelected(t.$1);
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _RunsTabBody extends StatelessWidget {
  const _RunsTabBody({required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final power = controller.powerStatus;
    final allRuns = controller.agentRuns;
    final subagents = allRuns
        .where((r) => r.isSubagent)
        .toList(growable: false);
    final runs = allRuns.where((r) => !r.isSubagent).toList(growable: false);
    final steering = controller.pendingSteering;
    final todos = controller.threadTodos;
    final goal = controller.threadGoal;
    final bgTasks = controller.backgroundTasks;

    return SmoothScrollable(
      builder: (_, scroll) => SingleChildScrollView(
        controller: scroll,
        padding: const EdgeInsetsDirectional.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (goal != null) ...[
              StudioGoalSection(
                goal: goal,
                onClear: () => unawaited(controller.setThreadGoal('')),
              ),
              const SizedBox(height: 14),
            ],
            if (bgTasks.isNotEmpty) ...[
              StudioBackgroundTasksSection(
                tasks: bgTasks,
                onKillTask: controller.killBackgroundTask,
              ),
              const SizedBox(height: 14),
            ],
            if (subagents.isNotEmpty) ...[
              StudioSubagentsSection(subagents: subagents),
              const SizedBox(height: 14),
            ],
            _PowerGuardCard(power: power, controller: controller),
            if (todos.isNotEmpty) ...[
              const SizedBox(height: 14),
              InkText(
                l10n.t(L10nKey.studioThreadTodos),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
              const SizedBox(height: 6),
              FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < todos.length; i++) ...[
                      if (i > 0) const SizedBox(height: 6),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: EdgeInsetsDirectional.only(
                              top: _todoIconTop(context, theme),
                            ),
                            child: BistreIcon(
                              switch (todos[i].status) {
                                'completed' => BistreUiIcon.check,
                                'in_progress' => BistreUiIcon.awake,
                                _ => BistreUiIcon.document,
                              },
                              size: 14,
                              color: switch (todos[i].status) {
                                'completed' => theme.statusOk,
                                'in_progress' => theme.accentBrass,
                                _ => theme.inkMuted,
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: InkText(
                              todos[i].content,
                              role: InkTextRole.bodyCompact,
                              color: todos[i].status == 'completed'
                                  ? theme.inkMuted
                                  : theme.inkPrimary,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (steering.isNotEmpty) ...[
              const SizedBox(height: 14),
              InkText(
                l10n.t(L10nKey.composerSteerQueued, <String, Object?>{
                  'count': steering.length,
                }),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
              const SizedBox(height: 6),
              for (final msg in steering) ...[
                FolioSurface(
                  tone: FolioTone.elevated,
                  padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 6, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: InkText(
                          msg.content,
                          role: InkTextRole.bodyCompact,
                          color: theme.inkPrimary,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        size: 12,
                        dimension: 24,
                        semanticsLabel: l10n.t(L10nKey.shellRemove),
                        onPressed: () =>
                            unawaited(controller.removeSteeringMessage(msg.id)),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
              ],
            ],
            const SizedBox(height: 14),
            InkText(
              l10n.t(L10nKey.studioTabRuns),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
            const SizedBox(height: 8),
            if (runs.isEmpty)
              FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.all(14),
                child: InkText(
                  l10n.t(L10nKey.studioRunsEmpty),
                  role: InkTextRole.bodyCompact,
                  color: theme.inkSecondary,
                ),
              )
            else
              for (final run in runs) ...[
                _RunCard(run: run, controller: controller),
                const SizedBox(height: 8),
              ],
            if (controller.batchJobs.isNotEmpty) ...[
              const SizedBox(height: 14),
              InkText(
                l10n.t(L10nKey.studioBatchTitle),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
              const SizedBox(height: 8),
              for (final job in controller.batchJobs) ...[
                _BatchJobCard(job: job, controller: controller),
                const SizedBox(height: 8),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _BatchJobCard extends StatelessWidget {
  const _BatchJobCard({required this.job, required this.controller});

  final EngineBatchJob job;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final statusKey = switch (job.status) {
      'completed' => L10nKey.studioBatchStatusCompleted,
      'in_progress' => L10nKey.studioBatchStatusInProgress,
      'failed' || 'cancelled' => L10nKey.studioBatchStatusFailed,
      _ => L10nKey.studioBatchStatusSubmitted,
    };
    final badgeStatus = switch (job.status) {
      'completed' => WaxSealStatus.ok,
      'failed' || 'cancelled' => WaxSealStatus.error,
      _ => WaxSealStatus.neutral,
    };
    return FolioSurface(
      tone: FolioTone.elevated,
      padding: const EdgeInsetsDirectional.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: InkText(
                  job.modelId,
                  role: InkTextRole.labelStrong,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              WaxSealBadge(label: l10n.t(statusKey), status: badgeStatus),
            ],
          ),
          if (job.errorDetail != null && job.errorDetail!.isNotEmpty) ...[
            const SizedBox(height: 4),
            InkText(
              job.errorDetail!,
              role: InkTextRole.captionMeta,
              color: theme.statusErr,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          if (job.isPending) ...[
            const SizedBox(height: 8),
            EngravedButton(
              label: l10n.t(L10nKey.studioBatchPoll),
              compact: true,
              onPressed: () => unawaited(controller.pollBatchJob(job.id)),
            ),
          ],
        ],
      ),
    );
  }
}

/// The web pages the open chat's replies used, newest reply last.
class _SourcesTabBody extends StatelessWidget {
  const _SourcesTabBody({required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final sources = controller.threadGrounding;
    if (sources.isEmpty) {
      return const _StoryPlaceholderBody(
        titleKey: L10nKey.studioTabSources,
        bodyKey: L10nKey.studioSourcesEmpty,
      );
    }
    // Map nodeId -> 1-based assistant turn index for clean `Turn X` badges.
    final turnByNode = <String, int>{};
    var turnNum = 0;
    for (final n in controller.visibleBranchNodes) {
      if (n.role == 'assistant') {
        turnNum++;
        turnByNode[n.id] = turnNum;
      }
    }
    return SmoothScrollable(
      builder: (_, scroll) => ListView.builder(
        controller: scroll,
        padding: const EdgeInsetsDirectional.all(12),
        itemCount: sources.length,
        itemBuilder: (context, index) => Padding(
          padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
          child: GroundingSourceRow(
            source: sources[index],
            citationIndex: index + 1,
            turnNumber: turnByNode[sources[index].nodeId],
            onOpenLink: () =>
                unawaited(controller.openWebLink(sources[index].url)),
            onCopyLink: () =>
                unawaited(controller.copyText(sources[index].url)),
          ),
        ),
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

class _StoryPlaceholderBody extends StatelessWidget {
  const _StoryPlaceholderBody({required this.titleKey, required this.bodyKey});

  final L10nKey titleKey;
  final L10nKey bodyKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Align(
      alignment: AlignmentDirectional.topStart,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(14),
        child: SizedBox(
          width: double.infinity,
          child: FolioSurface(
            tone: FolioTone.elevated,
            padding: const EdgeInsetsDirectional.all(14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkText(l10n.t(titleKey), role: InkTextRole.labelStrong),
                const SizedBox(height: 6),
                InkText(
                  l10n.t(bodyKey),
                  role: InkTextRole.bodyCompact,
                  color: theme.inkSecondary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PowerGuardCard extends StatelessWidget {
  const _PowerGuardCard({required this.power, required this.controller});

  final EnginePowerGuardStatus power;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isAwake = power.keepAwakeActive || power.androidFgsActive;

    return FolioSurface(
      tone: FolioTone.elevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: InkText(
                  l10n.t(L10nKey.studioPowerGuardTitle),
                  role: InkTextRole.labelStrong,
                  color: theme.inkPrimary,
                ),
              ),
              if (isAwake)
                WaxSealBadge(label: l10n.t(L10nKey.studioAwakeBadge)),
            ],
          ),
          const SizedBox(height: 6),
          InkText(
            isAwake
                ? l10n.t(L10nKey.studioPowerActive)
                : l10n.t(L10nKey.studioPowerIdle),
            role: InkTextRole.captionMeta,
            color: theme.inkSecondary,
          ),
          if (BistrePowerGuardHost.isAndroid &&
              !power.androidBatteryUnrestricted) ...[
            const SizedBox(height: 10),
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

class _RunCard extends StatelessWidget {
  const _RunCard({required this.run, required this.controller});

  final EngineAgentRun run;
  final FolioController controller;

  static L10nKey? _modeKey(String mode) => switch (mode) {
    'chat' => L10nKey.modeChat,
    'code' => L10nKey.modeCode,
    'plan' => L10nKey.modePlan,
    'write' => L10nKey.modeWrite,
    'translate' => L10nKey.modeTranslate,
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
    // A run at work is the normal state: calm, not a warning.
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
