import 'dart:async';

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
/// approvals with sibling `BistreLiveStatus.announcer`, 1-click `Stop`/`Continue`,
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
    final ceilingMicros =
        widget.controller.settings.walletDailyCeilingMicros ?? 0;

    List<Widget> subtree(BuildContext ctx, SubagentTreeNode n) => [
      _buildRow(ctx, theme, l10n, n, ceilingMicros),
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
    BistreThemeData t,
    BistreLocalizationController l,
    SubagentTreeNode node,
    int ceilingMicros,
  ) {
    final r = node.run, c = subagentStatusColor(t, r.status);
    final profile = l.t(subagentProfileKey(r));
    final depth = r.spawnDepth > 0 ? r.spawnDepth : node.depth + 1;
    final padS = (node.depth * 12.0).clamp(0.0, 36.0);
    return BistreSpacing.only(s: padS, b: 2).pad(
      subagentSurfaceBox(
        t,
        padding: BistreSpacing.xy(10, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4,
          children: [
            Row(
              spacing: 8,
              children: [
                subagentStatusDot(c),
                InkText.label(profile, singleLine: true).exp,
                InkText.caption(
                  l.t(L10nKey.subagentDepthBadge, {'depth': depth}),
                  color: t.inkMuted,
                ),
              ],
            ),
            _buildRowMeta(t, l, r, c, ceilingMicros),
            for (final ap in pendingSubagentApprovalsFor(widget.controller, r))
              buildSubagentApprovalCard(ctx, widget.controller, profile, ap),
            BistreSpacing.only(t: 4).pad(
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ...buildSubagentRunButtons(
                    ctx,
                    widget.controller,
                    r,
                    conflictFirst: false,
                  ),
                  buildSubagentControlButton(
                    l,
                    r,
                    busy: isSubagentBusy(r),
                    onPressed: () => unawaited(
                      runSubagentControl(r, r.isActive ? 'stop' : 'continue'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRowMeta(
    BistreThemeData t,
    BistreLocalizationController l,
    EngineAgentRun r,
    Color statusColor,
    int ceilingMicros,
  ) {
    final rtl = l.textDirection == TextDirection.rtl;
    final costStr = formatMicrosUsd(
      r.costMicros,
      showSubCent: true,
      isolateLtr: rtl,
    );
    final costLabel = ceilingMicros > 0
        ? l.t(L10nKey.subagentCostOfCeiling, {
            'cost': costStr,
            'limit': formatMicrosUsd(ceilingMicros, isolateLtr: rtl),
          })
        : costStr;
    final p0 = r.partialThinkingBuffer.trim();
    final preview = p0.isNotEmpty ? p0 : r.partialTextBuffer.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4,
      children: [
        if (preview.isNotEmpty)
          InkText.compact(
            preview,
            color: t.inkSecondary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        Wrap(
          spacing: 8,
          runSpacing: 2,
          children: [
            for (final (text, color) in [
              (l.t(subagentStatusKey(r.status)), statusColor),
              if (subagentHeldByKey(r.heldBy) case final k?)
                (l.t(k), t.accentBrass),
              (formatSubagentElapsed(r, widget.controller.now()), t.inkMuted),
              (costLabel, t.inkSecondary),
            ])
              InkText.caption(text, color: color),
          ],
        ),
      ],
    );
  }
}
