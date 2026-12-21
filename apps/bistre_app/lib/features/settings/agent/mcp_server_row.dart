import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_rows.dart' show SettingsNoticeBox;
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
    this.failure,
    required this.onDiscover,
  });

  final FolioController controller;
  final EngineMcpServerConfig server;

  /// The last discovery of this server, or null before one.
  final EngineMcpDiscoveryReport? report;

  /// The latest discovery failure for this server, shown inline on the row.
  final McpDiscoveryFailure? failure;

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

  Future<void> _copyFailureDetails(McpDiscoveryFailure err) =>
      controller.copyText(
        CrashRecorder.redactSecrets(
          <String>[
            'diagnostic=${err.diagnosticKey}',
            'server=${server.name}',
            'transport=${server.transport}',
            if (server.transport == 'http' && server.url.trim().isNotEmpty)
              'url=${server.url.trim()}',
            if (err.detail?.trim() case final d? when d.isNotEmpty) 'detail=$d',
            if (err.reason?.trim() case final r? when r.isNotEmpty) 'reason=$r',
          ].join('\n'),
        ),
      );

  Widget _buildInlineFailure(
    BuildContext context,
    BistreLocalizationController l10n,
    McpDiscoveryFailure err,
  ) {
    final theme = BistreTheme.of(context);
    final msg = l10n.hasKey(err.diagnosticKey)
        ? l10n.tRawKey(err.diagnosticKey)
        : l10n.t(L10nKey.diagMcpRequestFailed);
    final reason = err.reason?.trim();
    return SettingsNoticeBox(
      key: ValueKey<String>('mcp_error_${server.id}'),
      isError: true,
      child: LabelControlLayout(
        gap: BistreSpacing.s8,
        label: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkText(msg, role: InkTextRole.captionMeta, color: theme.statusErr),
            if (reason != null && reason.isNotEmpty)
              InkText(
                l10n.isolate(reason),
                role: InkTextRole.captionMeta,
                color: theme.inkSecondary,
              ),
          ],
        ),
        control: Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            EngravedButton(
              label: l10n.t(L10nKey.settingsAgentMcpRetry),
              compact: true,
              onPressed: onDiscover,
            ),
            EngravedButton(
              label: l10n.t(L10nKey.chatFixCopyDetails),
              semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
              compact: true,
              leading: BistreIcon(
                BistreUiIcon.copy,
                size: 13,
                color: theme.inkSecondary,
              ),
              onPressed: () => unawaited(_copyFailureDetails(err)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderRow(BistreLocalizationController l10n) =>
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
              reduceMotionOverride: controller.reduceMotionOverride,
              onChanged: (v) => unawaited(
                updateMcpServerConfig(
                  controller,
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
            BistreIconButton(
              icon: BistreUiIcon.trash,
              size: 14,
              dimension: 28,
              semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove),
              onPressed: () => unawaited(controller.removeMcpServer(server.id)),
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    return FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeaderRow(l10n),
          const SizedBox(height: 8),
          if (failure case final err?) ...[
            _buildInlineFailure(context, l10n, err),
            const SizedBox(height: 8),
          ],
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
