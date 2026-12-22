import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_conflict_sheet.dart';
import 'subagent_live_drawer.dart';
import 'subagent_models.dart';

/// Subagent Inspector UI (`4A-3`): renders active & completed `sub_run_id` trees,
/// lifecycle states, `held_by` attribution badges, `spawn_depth`, elapsed time,
/// per-subagent cost rolled up against the Wallet Shield ceiling, scoped Tier-2
/// approvals with `Semantics(liveRegion: true)`, 1-click `Stop`/`Continue`,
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
  final OverlayPortalController _drawerCtrl = OverlayPortalController();
  final OverlayPortalController _conflictCtrl = OverlayPortalController();
  EngineAgentRun? _drawerRun;
  ({EngineAgentRun run, SubagentConflictDetails details, String resolvePrompt})?
  _conflictState;
  final Set<String> _busyIds = <String>{};

  void _closeDrawer() {
    if (_drawerCtrl.isShowing) _drawerCtrl.hide();
    if (mounted && _drawerRun != null) setState(() => _drawerRun = null);
  }

  void _closeConflict() {
    if (_conflictCtrl.isShowing) _conflictCtrl.hide();
    if (mounted && _conflictState != null)
      setState(() => _conflictState = null);
  }

  void _openDrawer(EngineAgentRun run) {
    setState(() => _drawerRun = run);
    if (!_drawerCtrl.isShowing) _drawerCtrl.show();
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
    final prompt = BistreLocalizations.of(context)
        .t(L10nKey.subagentConflictResolvePrompt);
    final details = SubagentConflictDetails(
      subRunId: subRunId,
      unifiedDiff: unifiedDiff,
      filesChanged: parseChangedFilesFromDiff(unifiedDiff),
      testStatus: run.stopReason ?? run.status,
      worktreePath: run.worktreePath,
    );
    setState(
      () =>
          _conflictState = (run: run, details: details, resolvePrompt: prompt),
    );
    if (!_conflictCtrl.isShowing) _conflictCtrl.show();
  }

  Widget _buildDrawerOverlay(BuildContext _) {
    final run = _drawerRun;
    if (run == null) return const SizedBox.shrink();
    return SubagentLiveDrawer(
      controller: widget.controller,
      run: run,
      onClose: _closeDrawer,
      onOpenConflict: run.isConflictPreserved
          ? () => unawaited(_openConflictSheet(run))
          : null,
    );
  }

  Widget _buildConflictOverlay(BuildContext _) {
    final state = _conflictState;
    if (state == null) return const SizedBox.shrink();
    final id = state.details.subRunId;
    final ctrl = widget.controller, gw = ctrl.gateway;
    return SubagentConflictSheet(
      details: state.details,
      onApply: () async {
        final res = await gw.applySubagentWorktree(id);
        await ctrl.refreshAgentRuns();
        return res;
      },
      onInspect: () {
        _closeConflict();
        _openDrawer(state.run);
      },
      onContinueToResolve: () async {
        await gw.controlSubagent(
          EngineSubagentControlRequest(
            subRunId: id,
            action: 'continue',
            message: state.resolvePrompt,
          ),
        );
        await ctrl.refreshAgentRuns();
      },
      onDiscardAndGc: () async {
        await gw.discardSubagentWorktree(id);
        await gw.gcSubagentWorktrees();
        await ctrl.refreshAgentRuns();
      },
      onClose: _closeConflict,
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
    final rows = widget.controller.session.toolActivitiesByThread[run.threadId];
    if (rows == null) return const [];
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

    return FolioOverlay(
      controller: _drawerCtrl,
      overlayBuilder: _buildDrawerOverlay,
      child: FolioOverlay(
        controller: _conflictCtrl,
        overlayBuilder: _buildConflictOverlay,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkText.label(
              l10n.t(L10nKey.subagentTitle),
              color: theme.inkSecondary,
            ),
            const SizedBox(height: 8),
            if (tree.isEmpty)
              InkText.compact(
                l10n.t(L10nKey.subagentEmpty),
                color: theme.inkMuted,
              )
            else
              for (final node in tree)
                ..._buildSubtree(theme, l10n, node, ceilingMicros),
          ],
        ),
      ),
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

    return BistreSpacing.only(
      s: (node.depth * 12.0).clamp(0.0, 36.0),
      b: 10,
    ).pad(
      bistrePanel(
        theme.bgSurface,
        radius: BistreRadius.control,
        border: theme.borderHairline,
        child: const EdgeInsetsDirectional.all(10).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildRowHeader(theme, l10n, node, profileLabel, statusColor),
              _buildRowMeta(theme, l10n, run, statusColor, ceilingMicros),
              for (final ap in approvals)
                BistreSpacing.only(t: 8)
                    .pad(_buildApprovalCard(theme, l10n, profileLabel, ap)),
              const SizedBox(height: 8),
              _buildRowActions(l10n, run, busy),
            ],
          ),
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
        ? l10n.t(L10nKey.subagentCostOfCeiling, {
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
      SizedBox.square(
        dimension: 8,
        child: DecoratedBox(
          decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
        ),
      ),
      const SizedBox(width: 8),
      InkText.label(profileLabel, singleLine: true).exp,
      const SizedBox(width: 6),
      InkText.caption(
        l10n.t(L10nKey.subagentDepthBadge, {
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
  ) => Semantics(
    liveRegion: true,
    container: true,
    child: bistrePanel(
      theme.bgElevated,
      radius: BistreRadius.tiny,
      border: theme.statusWarn,
      child: const EdgeInsetsDirectional.all(8).pad(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6,
          children: [
            InkText.caption(
              l10n.t(L10nKey.subagentApprovalBanner, {
                'name': profileLabel,
                'tool': bidiIsolateLtr(ap.toolName),
              }),
              color: theme.inkPrimary,
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (key, decision, primary, destructive) in [
                  (L10nKey.toolApproveOnce, 'approve_once', true, false),
                  (L10nKey.toolDeny, 'deny', false, false),
                  (L10nKey.toolStop, 'stop', false, true),
                ])
                  EngravedButton(
                    label: l10n.t(key),
                    compact: true,
                    primary: primary,
                    destructive: destructive,
                    onPressed: () => unawaited(
                      widget.controller.respondToolApproval(
                        ap.id,
                        decision,
                        threadId: ap.threadId,
                        runId: ap.runId,
                        scoped: true,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
  );

  Widget _buildRowActions(
    BistreLocalizationController l10n,
    EngineAgentRun run,
    bool busy,
  ) {
    final active = run.isActive;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        EngravedButton(
          label: l10n.t(L10nKey.subagentActionInspect),
          compact: true,
          onPressed: () => _openDrawer(run),
        ),
        EngravedButton(
          label: l10n.t(
            active
                ? L10nKey.subagentActionStop
                : L10nKey.subagentActionContinue,
          ),
          compact: true,
          destructive: active,
          onPressed: busy
              ? null
              : () =>
                    unawaited(_quickControl(run, active ? 'stop' : 'continue')),
        ),
        if (run.isConflictPreserved)
          EngravedButton(
            label: l10n.t(L10nKey.subagentConflictOpen),
            compact: true,
            primary: true,
            onPressed: () => unawaited(_openConflictSheet(run)),
          ),
      ],
    );
  }
}
