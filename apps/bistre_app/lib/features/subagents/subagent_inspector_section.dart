import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'subagent_live_drawer_parts.dart' show subagentSurfaceBox;
import 'subagent_overlay_coordinator.dart';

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
    this.showHeader = true,
  });

  final FolioController controller;
  final List<EngineAgentRun> subagents;
  final bool showHeader;

  @override
  State<SubagentInspectorSection> createState() =>
      _SubagentInspectorSectionState();
}

class _SubagentInspectorSectionState extends State<SubagentInspectorSection>
    with SubagentRunControlMixin<SubagentInspectorSection> {
  @override
  FolioController get subagentController => widget.controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final tree = buildSubagentTree(widget.subagents);
    final cap = widget.controller.settings.walletDailyCeilingMicros ?? 0;

    List<Widget> subtree(BuildContext ctx, SubagentTreeNode n) => [
      _buildRow(ctx, theme, l10n, n, cap),
      for (final c in n.children) ...subtree(ctx, c),
    ];

    return SubagentOverlayHost(
      controller: widget.controller,
      child: Builder(
        builder: (ctx) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            if (widget.showHeader)
              InkText(
                l10n.t(L10nKey.subagentTitle),
                role: InkTextRole.labelStrong,
                color: theme.inkSecondary,
              ),
            if (tree.isEmpty)
              InkText.compact(
                l10n.t(L10nKey.subagentEmpty),
                color: theme.inkMuted,
              )
            else
              for (final node in tree) ...subtree(ctx, node),
          ],
        ),
      ),
    );
  }

  Widget _buildRow(
    BuildContext ctx,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    SubagentTreeNode node,
    int cap,
  ) {
    final run = node.run, statusColor = subagentStatusColor(theme, run.status);
    final approvals = pendingSubagentApprovalsFor(widget.controller, run);
    final profile = l10n.t(subagentProfileKey(run));
    return BistreSpacing.only(
      s: (node.depth * 12.0).clamp(0.0, 36.0),
      b: 2,
    ).pad(
      subagentSurfaceBox(
        theme,
        padding: BistreSpacing.xy(10, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4,
          children: [
            Row(
              spacing: 8,
              children: [
                subagentStatusDot(statusColor),
                InkText.label(profile, singleLine: true).exp,
                InkText.caption(
                  l10n.t(L10nKey.subagentDepthBadge, {
                    'depth': run.spawnDepth > 0
                        ? run.spawnDepth
                        : node.depth + 1,
                  }),
                  color: theme.inkMuted,
                ),
              ],
            ),
            _buildRowMeta(theme, l10n, run, statusColor, cap),
            for (final ap in approvals)
              buildSubagentApprovalCard(
                ctx,
                widget.controller,
                profile,
                ap,
                onInspect: () =>
                    SubagentOverlayCoordinator.openDrawer(ctx, run),
              ),
            BistreSpacing.only(t: 4).pad(
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ...buildSubagentRunButtons(
                    ctx,
                    widget.controller,
                    run,
                    conflictFirst: false,
                  ),
                  subagentControlBtn(l10n, run),
                ],
              ),
            ),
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
    int cap,
  ) {
    final rtl = l10n.textDirection == TextDirection.rtl;
    final heldByKey = subagentHeldByKey(run.heldBy);
    final costStr = formatMicrosUsd(
      run.costMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );
    final costLabel = cap > 0
        ? l10n.t(L10nKey.subagentCostOfCeiling, {
            'cost': costStr,
            'limit': formatMicrosUsd(cap, isolateLtr: rtl),
          })
        : costStr;
    final preview = run.partialThinkingBuffer.trim().isNotEmpty
        ? run.partialThinkingBuffer.trim()
        : run.partialTextBuffer.trim();

    return Column(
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
    );
  }
}
