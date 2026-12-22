import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/timeline/tool_approval_controls.dart';
import '../chat/timeline/tool_timeline_view.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_conflict_sheet.dart';
import 'subagent_live_drawer.dart';
import 'subagent_live_drawer_parts.dart';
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
  late BistreThemeData _t;
  late BistreLocalizationController _l;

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
    final subRunId = resolveSubRunId(run), gw = widget.controller.gateway;
    String unifiedDiff = run.partialTextBuffer;
    try {
      final slice = await gw.listSubagentTranscript(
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
    _t = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final tree = buildSubagentTree(widget.subagents);
    final cap = widget.controller.settings.walletDailyCeilingMicros ?? 0;
    return FolioOverlay(
      controller: _drawerCtrl,
      overlayBuilder: _buildDrawerOverlay,
      child: FolioOverlay(
        controller: _conflictCtrl,
        overlayBuilder: _buildConflictOverlay,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkText.label(_l.t(L10nKey.subagentTitle), color: _t.inkSecondary),
            const SizedBox(height: 8),
            if (tree.isEmpty)
              InkText.compact(_l.t(L10nKey.subagentEmpty), color: _t.inkMuted)
            else
              for (final node in tree) ..._buildSubtree(node, cap),
          ],
        ),
      ),
    );
  }

  Iterable<Widget> _buildSubtree(SubagentTreeNode n, int cap) sync* {
    yield _buildRow(n, cap);
    for (final c in n.children) yield* _buildSubtree(c, cap);
  }

  Widget _buildRow(SubagentTreeNode node, int cap) {
    final run = node.run;
    final busy = _busyIds.contains(node.effectiveSubRunId);
    final statusColor = subagentStatusColor(_t, run.status);
    final approvals = _pendingApprovalsFor(run);
    final profileLabel = _l.t(subagentProfileKey(run));
    return BistreSpacing.only(
      s: (node.depth * 12.0).clamp(0.0, 36.0),
      b: 10,
    ).pad(
      subagentSurfaceBox(
        _t,
        padding: const EdgeInsetsDirectional.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildRowHeader(node, profileLabel, statusColor),
            _buildRowMeta(run, statusColor, cap),
            for (final ap in approvals)
              _buildApprovalCard(run, profileLabel, ap),
            const SizedBox(height: 8),
            _buildRowActions(run, busy),
          ],
        ),
      ),
    );
  }

  Widget _buildRowMeta(EngineAgentRun run, Color statusColor, int cap) {
    final rtl = _l.textDirection == TextDirection.rtl;
    final heldByKey = subagentHeldByKey(run.heldBy);
    final costStr = formatMicrosUsd(
      run.costMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );
    final costLabel = cap > 0
        ? _l.t(L10nKey.subagentCostOfCeiling, {
            'cost': costStr,
            'limit': formatMicrosUsd(cap, isolateLtr: rtl),
          })
        : costStr;
    final preview = run.partialThinkingBuffer.trim().isNotEmpty
        ? run.partialThinkingBuffer.trim()
        : run.partialTextBuffer.trim();
    return BistreSpacing.only(t: 4).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          if (preview.isNotEmpty)
            InkText.compact(
              preview,
              color: _t.inkSecondary,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            children: [
              InkText.caption(
                _l.t(subagentStatusKey(run.status)),
                color: statusColor,
              ),
              if (heldByKey != null)
                InkText.caption(_l.t(heldByKey), color: _t.accentBrass),
              InkText.caption(
                formatSubagentElapsed(run, widget.controller.now()),
                color: _t.inkMuted,
              ),
              InkText.caption(costLabel, color: _t.inkSecondary),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRowHeader(
    SubagentTreeNode node,
    String profileLabel,
    Color statusColor,
  ) => Row(
    spacing: 8,
    children: [
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
      ),
      InkText.label(profileLabel, singleLine: true).exp,
      InkText.caption(
        _l.t(L10nKey.subagentDepthBadge, {
          'depth': node.run.spawnDepth > 0
              ? node.run.spawnDepth
              : node.depth + 1,
        }),
        color: _t.inkMuted,
      ),
    ],
  );

  Widget _buildApprovalCard(
    EngineAgentRun run,
    String profileLabel,
    ToolActivityEntry ap,
  ) {
    final inspectLbl = _l.t(L10nKey.subagentActionInspect);
    return BistreSpacing.only(t: 8).pad(
      Semantics(
        liveRegion: true,
        container: true,
        child: subagentSurfaceBox(
          _t,
          color: _t.bgElevated,
          radius: BistreRadius.tiny,
          borderColor: _t.statusWarn,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Row(
                spacing: 6,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BistreUiIcon.shield.glyph(12, _t.statusWarn),
                  InkText.caption(
                    _l.t(L10nKey.subagentApprovalBanner, {
                      'name': profileLabel,
                      'tool': bidiIsolateLtr(ap.toolName),
                    }),
                    color: _t.inkPrimary,
                  ).exp,
                ],
              ),
              ToolApprovalPreview(entry: ap, compact: true),
              ToolApprovalControls(
                entry: ap,
                isActiveApproval: false,
                onToolApproval: (id, d, {feedback, saveAllowlist = false}) =>
                    widget.controller.respondToolApproval(
                      id,
                      d,
                      threadId: ap.threadId,
                      runId: ap.runId,
                      scoped: true,
                      feedback: feedback,
                      saveAllowlist: saveAllowlist,
                    ),
              ),
              PressableArea(
                label: inspectLbl,
                onPressed: () => _openDrawer(run),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    InkText.caption(inspectLbl, color: _t.accentWax),
                    BistreUiIcon.chevronEnd.glyph(11, _t.accentWax),
                  ],
                ),
              ).align(AlignmentDirectional.centerEnd),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildRowActions(EngineAgentRun run, bool busy) {
    Widget btn(L10nKey k, VoidCallback? tap, [int st = 0]) => EngravedButton(
      label: _l.t(k),
      compact: true,
      primary: st == 1,
      destructive: st == 2,
      onPressed: tap,
    );
    final active = run.isActive;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        btn(L10nKey.subagentActionInspect, () => _openDrawer(run)),
        btn(
          active ? L10nKey.subagentActionStop : L10nKey.subagentActionContinue,
          busy
              ? null
              : () =>
                    unawaited(_quickControl(run, active ? 'stop' : 'continue')),
          active ? 2 : 0,
        ),
        if (run.isConflictPreserved)
          btn(
            L10nKey.subagentConflictOpen,
            () => unawaited(_openConflictSheet(run)),
            1,
          ),
      ],
    );
  }
}
