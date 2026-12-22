import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_conflict_sheet.dart';
import 'subagent_live_drawer.dart';
import 'subagent_live_drawer_parts.dart';
import 'subagent_models.dart';

/// Subagent Inspector UI (`4A-3`): renders active & completed `sub_run_id` trees,
/// lifecycle states, `held_by` attribution badges, `spawn_depth`, elapsed time,
/// per-subagent cost rolled up against the Wallet Shield ceiling, scoped Tier-2
/// approvals with sibling [BistreLiveStatus.announcer], 1-click `Stop`/`Continue`,
/// Live Child Drawer launcher, and 3-Way Conflict Preview Sheet launcher.
class SubagentInspectorSection extends StatefulWidget {
  const SubagentInspectorSection({
    super.key,
    required this.controller,
    required this.subagents,
  });

  final FolioController controller;
  final List<EngineAgentRun> subagents;

  @override
  State<SubagentInspectorSection> createState() =>
      _SubagentInspectorSectionState();
}

class _SubagentInspectorSectionState extends State<SubagentInspectorSection> {
  OverlayEntry? _drawerEntry, _conflictEntry;
  final Set<String> _busyIds = <String>{};

  @override
  void dispose() {
    _drawerEntry?.remove();
    _conflictEntry?.remove();
    super.dispose();
  }

  OverlayEntry? _replaceOverlay(OverlayEntry? current, WidgetBuilder builder) {
    current?.remove();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return null;
    final entry = OverlayEntry(builder: builder);
    overlay.insert(entry);
    return entry;
  }

  OverlayEntry? _drop(OverlayEntry? entry) {
    entry?.remove();
    return null;
  }

  void _closeDrawer() => _drawerEntry = _drop(_drawerEntry);

  void _closeConflict() => _conflictEntry = _drop(_conflictEntry);

  void _openDrawer(EngineAgentRun run) {
    _drawerEntry = _replaceOverlay(
      _drawerEntry,
      (_) => SubagentLiveDrawer(
        controller: widget.controller,
        run: run,
        onClose: _closeDrawer,
        onOpenConflict: run.isConflictPreserved
            ? () => unawaited(_openConflictSheet(run))
            : null,
      ),
    );
  }

  Future<void> _openConflictSheet(EngineAgentRun run) async {
    final subRunId = resolveSubRunId(run);
    String unifiedDiff = run.partialTextBuffer;
    try {
      final slice = await widget.controller.gateway.listSubagentTranscript(
        subRunId: subRunId,
        mode: 'slice',
        maxChars: 4000,
      );
      for (final e in slice.entries.reversed) {
        if (e.content.contains('--- ') && e.content.contains('+++ ')) {
          unifiedDiff = e.content;
          break;
        }
      }
    } catch (e) {
      widget.controller.noteNonFatal('subagent_conflict_diff', e);
    }
    if (!mounted) return;
    final resolvePrompt = BistreLocalizations.of(context)
        .t(L10nKey.subagentConflictResolvePrompt);
    final details = SubagentConflictDetails(
      subRunId: subRunId,
      unifiedDiff: unifiedDiff,
      filesChanged: parseChangedFilesFromDiff(unifiedDiff),
      testStatus: run.stopReason ?? run.status,
      worktreePath: run.worktreePath,
    );
    _conflictEntry = _replaceOverlay(
      _conflictEntry,
      (_) => SubagentConflictSheet(
        details: details,
        onApply: () async {
          final res = await widget.controller.gateway.applySubagentWorktree(
            subRunId,
          );
          await widget.controller.refreshAgentRuns();
          return res;
        },
        onInspect: () {
          _closeConflict();
          _openDrawer(run);
        },
        onContinueToResolve: () async {
          await widget.controller.gateway.controlSubagent(
            EngineSubagentControlRequest(
              subRunId: subRunId,
              action: 'continue',
              message: resolvePrompt,
            ),
          );
          await widget.controller.refreshAgentRuns();
        },
        onDiscardAndGc: () async {
          await widget.controller.gateway.discardSubagentWorktree(subRunId);
          await widget.controller.gateway.gcSubagentWorktrees();
          await widget.controller.refreshAgentRuns();
        },
        onClose: _closeConflict,
      ),
    );
  }

  Future<void> _quickControl(EngineAgentRun run, String action) async {
    final subRunId = resolveSubRunId(run);
    if (!_busyIds.add(subRunId)) return;
    if (mounted) setState(() {});
    try {
      await widget.controller.gateway.controlSubagent(
        EngineSubagentControlRequest(subRunId: subRunId, action: action),
      );
      await widget.controller.refreshAgentRuns();
    } catch (e) {
      widget.controller.fail(e, threadId: run.threadId);
    } finally {
      _busyIds.remove(subRunId);
      if (mounted) setState(() {});
    }
  }

  List<ToolActivityEntry> _pendingApprovalsFor(EngineAgentRun run) {
    final subId = resolveSubRunId(run);
    final rows =
        widget.controller.session.toolActivitiesByThread[run.threadId] ??
        const <ToolActivityEntry>[];
    return rows
        .where(
          (e) =>
              e.status == 'awaiting_approval' &&
              (e.runId == run.id || e.runId == subId),
        )
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tree = buildSubagentTree(widget.subagents);
    final ceilingMicros =
        widget.controller.settings.walletDailyCeilingMicros ?? 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText.label(l10n.t(L10nKey.subagentTitle), color: theme.inkSecondary),
        const SizedBox(height: 8),
        if (tree.isEmpty)
          InkText.compact(l10n.t(L10nKey.subagentEmpty), color: theme.inkMuted)
        else
          for (final node in tree)
            ..._buildSubtree(theme, l10n, node, ceilingMicros),
      ],
    );
  }

  List<Widget> _buildSubtree(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    SubagentTreeNode node,
    int ceilingMicros,
  ) => <Widget>[
    _buildRow(theme, l10n, node, ceilingMicros),
    for (final child in node.children)
      ..._buildSubtree(theme, l10n, child, ceilingMicros),
  ];

  Widget _buildRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    SubagentTreeNode node,
    int ceilingMicros,
  ) {
    final run = node.run;
    final busy = _busyIds.contains(node.effectiveSubRunId);
    final statusColor = subagentStatusColor(theme, run.status);
    final approvals = _pendingApprovalsFor(run);
    final profileLabel = l10n.t(subagentProfileKey(run));

    return BistreSpacing.steb(
      (node.depth * 12.0).clamp(0.0, 36.0),
      0,
      0,
      10,
    ).pad(
      subagentSurfaceBox(
        theme,
        padding: BistreSpacing.xy(10, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildRowHeader(theme, l10n, node, profileLabel, statusColor),
            _buildRowMeta(theme, l10n, run, statusColor, ceilingMicros),
            for (final ap in approvals)
              _buildApprovalCard(theme, l10n, profileLabel, ap),
            const SizedBox(height: 8),
            _buildRowActions(l10n, run, busy),
          ],
        ),
      ),
    );
  }

  Widget _buildRowMeta(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
    Color statusColor,
    int ceilingMicros,
  ) {
    final rtl = l10n.textDirection == TextDirection.rtl;
    final heldByKey = subagentHeldByKey(run.heldBy);
    final elapsed = formatSubagentElapsed(run, widget.controller.now());
    final costStr = formatMicrosUsd(
      run.costMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );
    final costLabel = ceilingMicros > 0
        ? l10n.t(L10nKey.subagentCostOfCeiling, <String, Object?>{
            'cost': costStr,
            'limit': formatMicrosUsd(ceilingMicros, isolateLtr: rtl),
          })
        : costStr;
    final preview = run.partialThinkingBuffer.trim().isNotEmpty
        ? run.partialThinkingBuffer.trim()
        : run.partialTextBuffer.trim();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (preview.isNotEmpty) ...[
          const SizedBox(height: 4),
          InkText.compact(
            preview,
            color: theme.inkSecondary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 2,
          children: [
            InkText.caption(
              l10n.t(subagentStatusKey(run.status)),
              color: statusColor,
            ),
            if (heldByKey != null)
              InkText.caption(l10n.t(heldByKey), color: theme.accentBrass),
            InkText.caption(elapsed, color: theme.inkMuted),
            InkText.caption(costLabel, color: theme.inkSecondary),
          ],
        ),
      ],
    );
  }

  Widget _buildRowHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    SubagentTreeNode node,
    String profileLabel,
    Color statusColor,
  ) => Row(
    children: [
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
      ),
      const SizedBox(width: 8),
      Expanded(child: InkText.label(profileLabel, singleLine: true)),
      const SizedBox(width: 6),
      InkText.caption(
        l10n.t(L10nKey.subagentDepthBadge, <String, Object?>{
          'depth': node.run.spawnDepth > 0
              ? node.run.spawnDepth
              : node.depth + 1,
        }),
        color: theme.inkMuted,
      ),
    ],
  );

  Widget _buildApprovalCard(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String profileLabel,
    ToolActivityEntry ap,
  ) {
    final banner = l10n.t(L10nKey.subagentApprovalBanner, <String, Object?>{
      'name': profileLabel,
      'tool': bidiIsolateLtr(ap.toolName),
    });
    return BistreSpacing.only(t: 8).pad(
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BistreLiveStatus.announcer(announcement: banner),
          subagentSurfaceBox(
            theme,
            color: theme.bgElevated,
            radius: BistreRadius.tiny,
            borderColor: theme.statusWarn,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkText.caption(banner, color: theme.inkPrimary),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (key, decision, primary, destructive) in [
                      (L10nKey.toolApproveOnce, 'approve_once', true, false),
                      (L10nKey.toolDeny, 'deny', false, false),
                      (L10nKey.toolStop, 'stop', false, true),
                    ])
                      subagentActionBtn(
                        l10n,
                        key,
                        () => unawaited(
                          widget.controller.respondToolApproval(
                            ap.id,
                            decision,
                            threadId: ap.threadId,
                            runId: ap.runId,
                            scoped: true,
                          ),
                        ),
                        primary: primary,
                        destructive: destructive,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRowActions(
    BistreLocalizationController l10n,
    EngineAgentRun run,
    bool busy,
  ) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      subagentActionBtn(
        l10n,
        L10nKey.subagentActionInspect,
        () => _openDrawer(run),
      ),
      subagentActionBtn(
        l10n,
        run.isActive
            ? L10nKey.subagentActionStop
            : L10nKey.subagentActionContinue,
        busy
            ? null
            : () => unawaited(
                _quickControl(run, run.isActive ? 'stop' : 'continue'),
              ),
        destructive: run.isActive,
      ),
      if (run.isConflictPreserved)
        subagentActionBtn(
          l10n,
          L10nKey.subagentConflictOpen,
          () => unawaited(_openConflictSheet(run)),
          primary: true,
        ),
    ],
  );
}
