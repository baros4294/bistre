import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Callback fired when a user toggles an MCP tool on or off from the context panel.
typedef ContextMcpToolToggle = Future<void> Function(String, String, bool);

Widget _mcpTokenRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String label,
  int tokens, {
  bool header = false,
  bool muted = false,
  Widget? trailing,
}) {
  final tok = InkText.caption(
    l10n.t(L10nKey.chatContextTokens, {'tokens': l10n.compactCount(tokens)}),
    color: header ? theme.inkSecondary : theme.inkMuted,
    tabularFigures: true,
  );
  return (header ? BistreSpacing.only(t: 10, b: 4) : BistreSpacing.symV(5)).pad(
    LabelControlLayout(
      gap: 8,
      stackGap: 2,
      label: InkText(
        label,
        role: header ? InkTextRole.sectionEyebrow : InkTextRole.bodyCompact,
        color: muted ? theme.inkMuted : null,
        isHeader: header,
      ),
      control: trailing == null ? tok : bistreRow([tok, trailing], spacing: 8),
    ),
  );
}

/// Second page of `ContextBreakdownPanel`: lists each MCP server and its tool schemas with
/// hairline-separated editorial rows, `tabularFigures` token counts, and quick enable/disable
/// switches that wrap cleanly at 200% text scale and narrow phone widths.
Widget buildContextMcpPage(
  BuildContext context,
  EngineContextBreakdown breakdown,
  VoidCallback onBack, {
  ContextMcpToolToggle? onToggleTool,
}) {
  final theme = BistreTheme.of(context), l10n = BistreLocalizations.of(context);
  return bistreColumn([
    bistreWrap(
      [
        EngravedButton(
          label: l10n.t(L10nKey.chatContextBack),
          compact: true,
          quiet: true,
          icon: BistreUiIcon.chevronStart,
          iconSize: 11,
          onPressed: onBack,
        ),
        BistrePanelHeader(title: l10n.t(L10nKey.chatContextMcpPageTitle)),
      ],
      spacing: 8,
      runSpacing: 6,
      center: true,
    ),
    const FolioDivider(),
    ScrollEdgeFade.singleChild(
      fadeColor: theme.bgElevated,
      child: bistreColumn([
        for (var sIdx = 0; sIdx < breakdown.mcp.length; sIdx++) ...[
          if (sIdx > 0) const FolioDivider(),
          _mcpTokenRow(
            theme,
            l10n,
            breakdown.mcp[sIdx].label,
            breakdown.mcp[sIdx].tokens,
            header: true,
          ),
          for (
            var tIdx = 0;
            tIdx < breakdown.mcp[sIdx].tools.length;
            tIdx++
          ) ...[
            if (tIdx > 0) const FolioDivider(),
            _mcpToolEntry(
              theme,
              l10n,
              breakdown.mcp[sIdx].serverId,
              breakdown.mcp[sIdx].tools[tIdx],
              onToggleTool,
            ),
          ],
        ],
        if (breakdown.mcpTruncated) ...[
          const FolioDivider(),
          BistreSpacing.only(t: 6)
              .pad(InkText.caption(l10n.t(L10nKey.chatContextMcpTruncated))),
        ],
      ]),
    ).constrain(maxHeight: 320.0 * math.max(1.0, textScaleOf(context))),
  ], spacing: BistreSpacing.s8);
}

Widget _mcpToolEntry(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String serverId,
  EngineMcpToolUsage tool,
  ContextMcpToolToggle? onToggleTool,
) => _mcpTokenRow(
  theme,
  l10n,
  tool.deferred
      ? l10n.t(L10nKey.chatContextToolOnDemand, {'name': tool.name})
      : tool.name,
  tool.tokens,
  muted: tool.deferred || tool.disabled,
  trailing: onToggleTool == null
      ? null
      : BistreSwitch(
          key: ValueKey('context_mcp_toggle_${serverId}_${tool.name}'),
          value: !tool.disabled,
          semanticsLabel: tool.name,
          onChanged: (on) => unawaited(onToggleTool(serverId, tool.name, on)),
        ),
);
