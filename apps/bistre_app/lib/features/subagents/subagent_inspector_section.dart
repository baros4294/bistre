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
  OverlayEntry? _drawerEntry;
  OverlayEntry? _conflictEntry;
  final Set<String> _busyIds = <String>{};

  @override
  void dispose() {
    _closeDrawer();
    _closeConflict();
    super.dispose();
  }

  void _closeDrawer() {
    _drawerEntry?.remove();
    _drawerEntry = null;
  }

  void _closeConflict() {
    _conflictEntry?.remove();
    _conflictEntry = null;
  }

  void _openDrawer(EngineAgentRun run) {
    _closeDrawer();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    _drawerEntry = OverlayEntry(
      builder: (_) => SubagentLiveDrawer(
        controller: widget.controller,
        run: run,
        onClose: _closeDrawer,
        onOpenConflict: run.isConflictPreserved
            ? () => unawaited(_openConflictSheet(run))
            : null,
      ),
    );
    overlay.insert(_drawerEntry!);
  }

  String _subId(EngineAgentRun r) =>
      (r.subRunId?.isNotEmpty ?? false) ? r.subRunId! : r.id;

  Future<void> _openConflictSheet(EngineAgentRun run) async {
    final subRunId = _subId(run);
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
    _closeConflict();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    final resolvePrompt = BistreLocalizations.of(context)
        .t(L10nKey.subagentConflictResolvePrompt);
    final details = SubagentConflictDetails(
      subRunId: subRunId,
      unifiedDiff: unifiedDiff,
      filesChanged: parseChangedFilesFromDiff(unifiedDiff),
      testStatus: run.stopReason ?? run.status,
      worktreePath: run.worktreePath,
    );
    _conflictEntry = OverlayEntry(
      builder: (_) => SubagentConflictSheet(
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
    overlay.insert(_conflictEntry!);
  }

  Future<void> _quickControl(EngineAgentRun run, String action) async {
    final subRunId = _subId(run);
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
    final subId = _subId(run);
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
        InkText(
          l10n.t(L10nKey.subagentTitle),
          role: InkTextRole.labelStrong,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: 8),
        if (tree.isEmpty)
          InkText(
            l10n.t(L10nKey.subagentEmpty),
            role: InkTextRole.bodyCompact,
            color: theme.inkMuted,
          )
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

    return BistreSpacing.only(
      s: (node.depth * 12.0).clamp(0.0, 36.0),
      b: 10,
    ).pad(
      bistrePanel(
        theme.bgSurface,
        border: theme.borderHairline,
        child: BistreSpacing.xy(10, 10).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildRowHeader(theme, l10n, node, profileLabel, statusColor),
              _buildRowMeta(theme, l10n, run, statusColor, ceilingMicros),
              for (final ap in approvals)
                _buildApprovalCard(theme, l10n, run, profileLabel, ap),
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

    return BistreSpacing.only(t: 4).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          if (preview.isNotEmpty)
            InkText.compact(
              preview,
              color: theme.inkSecondary,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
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
              InkText.caption(
                formatSubagentElapsed(run, widget.controller.now()),
                color: theme.inkMuted,
              ),
              InkText.caption(costLabel, color: theme.inkSecondary),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRowHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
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
    EngineAgentRun run,
    String profileLabel,
    ToolActivityEntry ap,
  ) => BistreSpacing.only(t: 8).pad(
    Semantics(
      liveRegion: true,
      container: true,
      child: bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.tiny,
        border: theme.statusWarn,
        child: BistreSpacing.xy(8, 8).pad(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Row(
                spacing: 6,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BistreUiIcon.shield.glyph(12, theme.statusWarn),
                  InkText.caption(
                    l10n.t(L10nKey.subagentApprovalBanner, <String, Object?>{
                      'name': profileLabel,
                      'tool': bidiIsolateLtr(ap.toolName),
                    }),
                    color: theme.inkPrimary,
                  ).exp,
                ],
              ),
              ToolApprovalPreview(
                entry: ap,
                diffMaxHeight: 140,
                shellMaxHeight: 96,
                argsMaxHeight: 110,
              ),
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
                label: l10n.t(L10nKey.subagentActionInspect),
                onPressed: () => _openDrawer(run),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    InkText.caption(
                      l10n.t(L10nKey.subagentActionInspect),
                      color: theme.accentWax,
                    ),
                    BistreUiIcon.chevronEnd.glyph(11, theme.accentWax),
                  ],
                ),
              ).align(AlignmentDirectional.centerEnd),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _buildRowActions(
    BistreLocalizationController l10n,
    EngineAgentRun run,
    bool busy,
  ) {
    Widget btn(L10nKey k, VoidCallback? tap, [int st = 0]) => EngravedButton(
      label: l10n.t(k),
      compact: true,
      primary: st == 1,
      destructive: st == 2,
      onPressed: tap,
    );
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        btn(L10nKey.subagentActionInspect, () => _openDrawer(run)),
        run.isActive
            ? btn(
                L10nKey.subagentActionStop,
                busy ? null : () => unawaited(_quickControl(run, 'stop')),
                2,
              )
            : btn(
                L10nKey.subagentActionContinue,
                busy ? null : () => unawaited(_quickControl(run, 'continue')),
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
