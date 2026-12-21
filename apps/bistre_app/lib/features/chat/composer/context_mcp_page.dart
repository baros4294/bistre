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
typedef ContextMcpToolToggle = Future<void> Function(
  String serverId,
  String toolName,
  bool enabled,
);

Widget _mcpTokenRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String label,
  int tokens, {
  bool header = false,
  bool muted = false,
  Widget? trailing,
}) => Padding(
  padding: header
      ? const EdgeInsetsDirectional.only(top: 6)
      : const EdgeInsetsDirectional.fromSTEB(12, 3, 0, 3),
  child: LabelControlLayout(
    gap: 8,
    stackGap: 2,
    label: InkText(
      label,
      role: header ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
      color: muted ? theme.inkMuted : null,
    ),
    control: trailing == null
        ? InkText(
            l10n.t(L10nKey.chatContextTokens, {
              'tokens': l10n.compactCount(tokens),
            }),
            role: InkTextRole.captionMeta,
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              InkText(
                l10n.t(L10nKey.chatContextTokens, {
                  'tokens': l10n.compactCount(tokens),
                }),
                role: InkTextRole.captionMeta,
              ),
              const SizedBox(width: 8),
              trailing,
            ],
          ),
  ),
);

/// Second page of `ContextBreakdownPanel`: lists each MCP server and its tool schemas with
/// responsive label/token rows and quick enable/disable switches that wrap cleanly at 200%
/// text scale and narrow phone widths.
Widget buildContextMcpPage(
  BuildContext context,
  EngineContextBreakdown breakdown,
  VoidCallback onBack, {
  ContextMcpToolToggle? onToggleTool,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          EngravedButton(
            label: l10n.t(L10nKey.chatContextBack),
            compact: true,
            leading: BistreIcon(
              BistreUiIcon.chevronStart,
              size: 11,
              color: theme.inkSecondary,
            ),
            onPressed: onBack,
          ),
          InkText(
            l10n.t(L10nKey.chatContextMcpPageTitle),
            role: InkTextRole.labelStrong,
          ),
        ],
      ),
      const SizedBox(height: BistreSpacing.s8),
      ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: 320.0 * math.max(1.0, textScaleOf(context)),
        ),
        child: ScrollEdgeFade.singleChild(
          fadeColor: theme.bgElevated,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final srv in breakdown.mcp) ...[
                _mcpTokenRow(theme, l10n, srv.label, srv.tokens, header: true),
                for (final tool in srv.tools)
                  _mcpTokenRow(
                    theme,
                    l10n,
                    tool.deferred
                        ? l10n.t(L10nKey.chatContextToolOnDemand, {
                            'name': tool.name,
                          })
                        : tool.name,
                    tool.tokens,
                    muted: tool.deferred || tool.disabled,
                    trailing: onToggleTool == null
                        ? null
                        : BistreSwitch(
                            key: ValueKey<String>(
                              'context_mcp_toggle_${srv.serverId}_${tool.name}',
                            ),
                            value: !tool.disabled,
                            semanticsLabel: tool.name,
                            onChanged: (enabled) => unawaited(
                              onToggleTool(srv.serverId, tool.name, enabled),
                            ),
                          ),
                  ),
              ],
              if (breakdown.mcpTruncated)
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: 6),
                  child: InkText(
                    l10n.t(L10nKey.chatContextMcpTruncated),
                    role: InkTextRole.captionMeta,
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );
}
