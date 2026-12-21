import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

Widget _mcpTokenRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String label,
  int tokens, {
  bool header = false,
  bool muted = false,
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
    control: InkText(
      l10n.t(L10nKey.chatContextTokens, {'tokens': l10n.compactCount(tokens)}),
      role: InkTextRole.captionMeta,
    ),
  ),
);

/// Second page of `ContextBreakdownPanel`: lists each MCP server and its tool schemas with
/// responsive label/token rows that wrap cleanly at 200% text scale and narrow phone widths.
Widget buildContextMcpPage(
  BuildContext context,
  EngineContextBreakdown breakdown,
  VoidCallback onBack,
) {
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
                    muted: tool.deferred,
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
