import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'mcp_env_editor.dart';
import 'mcp_token_row.dart';

/// One MCP server in Settings > Agent: its name and what was found, on or off, Refresh
/// tools, and remove; an HTTP server's token sits below. The controls drop below the name
/// when they do not fit beside it (a phone, a long translation).
class McpServerRow extends StatelessWidget {
  const McpServerRow({
    super.key,
    required this.controller,
    required this.server,
    required this.report,
    required this.onDiscover,
  });

  final FolioController controller;
  final EngineMcpServerConfig server;

  /// The last discovery of this server, or null before one.
  final EngineMcpDiscoveryReport? report;

  /// Refresh tools; null while a discovery runs.
  final VoidCallback? onDiscover;

  static String _meta(
    BistreLocalizationController l10n,
    EngineMcpServerConfig server,
    EngineMcpDiscoveryReport? report,
  ) {
    final target = server.transport == 'http' ? server.url : server.command;
    if (report == null) {
      return l10n.joinMeta(<String>[server.transport.toUpperCase(), target]);
    }
    final tools = l10n.t(L10nKey.settingsAgentMcpToolsCount, <String, Object?>{
      'count': report.toolNames.length,
    });
    return l10n.joinMeta(<String>[
      server.transport.toUpperCase(),
      'MCP ${report.negotiatedProtocol}',
      tools,
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    return FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LabelControlLayout(
            label: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkText(server.name, role: InkTextRole.labelStrong),
                const SizedBox(height: 2),
                InkText(
                  _meta(l10n, server, report),
                  role: InkTextRole.captionMeta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
            control: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                BistreSwitch(
                  key: ValueKey<String>('mcp_enabled_${server.id}'),
                  value: server.enabled,
                  semanticsLabel: server.name,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  onChanged: (v) => unawaited(
                    updateMcpServerConfig(
                      ctrl,
                      server.copyWith(enabled: v),
                      quiet: true,
                    ),
                  ),
                ),
                EngravedButton(
                  label: l10n.t(L10nKey.settingsAgentMcpDiscover),
                  compact: true,
                  onPressed: onDiscover,
                ),
                BistreTwoPressConfirmButton.icon(
                  key: ValueKey<String>('mcp_remove_${server.id}'),
                  icon: BistreUiIcon.trash,
                  semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove, {
                    'name': server.name,
                  }),
                  confirmLabel: l10n.t(L10nKey.settingsAgentMcpRemoveConfirm),
                  onConfirmed: () => unawaited(ctrl.removeMcpServer(server.id)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          if (server.transport == 'stdio')
            McpEnvEditor(
              key: ValueKey<String>('mcp_env_${server.id}'),
              controller: ctrl,
              server: server,
            )
          else
            McpTokenRow(
              key: ValueKey<String>(server.id),
              controller: ctrl,
              serverId: server.id,
              authMode: server.authMode,
              onAuthModeChanged: (mode) => unawaited(
                updateMcpServerConfig(
                  ctrl,
                  server.copyWith(authMode: mode),
                  quiet: true,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
