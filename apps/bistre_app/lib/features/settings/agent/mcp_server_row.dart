import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;
import '../shell/settings_rows.dart' show SettingsNoticeBox;
import 'mcp_env_editor.dart';
import 'mcp_permission_helpers.dart';
import 'mcp_token_row.dart';

/// One MCP server in Settings > Agent: its name and what was found, on or off, Refresh
/// tools, remove, server default permission, collapsible discovered tool overrides, and
/// env/token auth below. Controls drop below labels when narrow or at 200% text scale.
class McpServerRow extends StatefulWidget {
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

  @override
  State<McpServerRow> createState() => _McpServerRowState();
}

class _McpServerRowState extends State<McpServerRow> {
  bool _toolsExpanded = false;

  static List<BistreDropdownOption<String>> _permOptions(
    BistreLocalizationController l10n,
    String inherited,
  ) => [
    BistreDropdownOption(
      value: 'inherit',
      label: l10n.t(L10nKey.settingsAgentPermInheritEffective, {
        'mode': l10n.t(switch (inherited) {
          'allow' => L10nKey.settingsAgentPermAllow,
          'off' => L10nKey.settingsAgentPermOff,
          _ => L10nKey.settingsAgentPermAsk,
        }),
      }),
    ),
    for (final (v, k) in const [
      ('ask', L10nKey.settingsAgentPermAsk),
      ('allow', L10nKey.settingsAgentPermAllow),
      ('off', L10nKey.settingsAgentPermOff),
    ])
      BistreDropdownOption(value: v, label: l10n.t(k)),
  ];

  Future<void> _copyFailureDetails(McpDiscoveryFailure err) =>
      copyRedactedDiagnostic(
        widget.controller,
        err.diagnosticKey,
        extra: <String>[
          'server=${widget.server.name}',
          'transport=${widget.server.transport}',
          if (widget.server.transport == 'http' &&
              widget.server.url.trim().isNotEmpty)
            'url=${widget.server.url.trim()}',
        ],
        detail: err.detail,
        reason: err.reason,
      );

  Widget _buildInlineFailure(
    BuildContext context,
    BistreLocalizationController l10n,
    McpDiscoveryFailure err,
  ) {
    final theme = BistreTheme.of(context), reason = err.reason?.trim();
    final msg = l10n.hasKey(err.diagnosticKey)
        ? l10n.tRawKey(err.diagnosticKey)
        : l10n.t(L10nKey.diagMcpRequestFailed);
    return SettingsNoticeBox(
      key: ValueKey('mcp_error_${widget.server.id}'),
      isError: true,
      child: LabelControlLayout(
        gap: BistreSpacing.s8,
        label: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkText.caption(msg, color: theme.statusErr),
            if (reason != null && reason.isNotEmpty)
              InkText.caption(l10n.isolate(reason), color: theme.inkSecondary),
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
              onPressed: widget.onDiscover,
            ),
            EngravedButton(
              label: l10n.t(L10nKey.chatFixCopyDetails),
              semanticsLabel: l10n.t(L10nKey.chatFixCopyDetailsA11y),
              compact: true,
              icon: BistreUiIcon.copy,
              iconSize: 13,
              onPressed: () => unawaited(_copyFailureDetails(err)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _permRow(
    BistreLocalizationController l10n,
    String key,
    String label,
    String permKey,
    String inherited, {
    bool isTool = false,
  }) => LabelControlLayout(
    gap: 8,
    stackGap: 4,
    label: InkText(
      label,
      role: isTool ? InkTextRole.codeBlock : InkTextRole.bodyCompact,
      maxLines: isTool ? 2 : null,
      overflow: isTool ? TextOverflow.ellipsis : null,
    ),
    control: BistreDropdown<String>(
      key: ValueKey(key),
      semanticsLabel: label,
      selected: mcpPermissionOverrideFor(widget.controller, permKey),
      onSelected: (v) =>
          unawaited(setMcpPermissionOverride(widget.controller, permKey, v)),
      options: _permOptions(l10n, inherited),
    ),
  );

  void _updateServer(EngineMcpServerConfig next) =>
      unawaited(updateMcpServerConfig(widget.controller, next, quiet: true));

  Widget _buildHeader(BistreLocalizationController l10n, int count) {
    final s = widget.server;
    return LabelControlLayout(
      label: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkText(s.name, role: InkTextRole.labelStrong),
          const SizedBox(height: 2),
          InkText.caption(
            l10n.joinMeta([
              s.transport.toUpperCase(),
              widget.report != null
                  ? 'MCP ${widget.report!.negotiatedProtocol}'
                  : (s.transport == 'http' ? s.url : s.command),
              if (widget.report != null || count > 0)
                l10n.t(L10nKey.settingsAgentMcpToolsCount, {'count': count}),
            ]),
            singleLine: true,
          ),
        ],
      ),
      control: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 6,
        children: [
          BistreSwitch(
            key: ValueKey('mcp_enabled_${s.id}'),
            value: s.enabled,
            semanticsLabel: s.name,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onChanged: (v) => _updateServer(s.copyWith(enabled: v)),
          ),
          EngravedButton(
            label: l10n.t(L10nKey.settingsAgentMcpDiscover),
            compact: true,
            onPressed: widget.onDiscover,
          ),
          BistreTwoPressConfirmButton.icon(
            key: ValueKey<String>('mcp_remove_${s.id}'),
            icon: BistreUiIcon.trash,
            semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove, {
              'name': s.name,
            }),
            confirmLabel: l10n.t(L10nKey.settingsAgentMcpRemoveConfirm),
            onConfirmed: () =>
                unawaited(widget.controller.removeMcpServer(s.id)),
          ),
        ],
      ),
    );
  }

  Widget _buildToolsSection(
    BistreLocalizationController l10n,
    BistreThemeData theme,
    List<String> tools,
  ) {
    final sid = widget.server.id;
    final inherited = effectiveMcpServerPermissionFor(widget.controller, sid);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: EngravedButton(
            key: ValueKey('mcp_tools_toggle_$sid'),
            label: l10n.t(L10nKey.settingsAgentMcpToolsCount, {
              'count': tools.length,
            }),
            compact: true,
            leading: BistreIcon(
              _toolsExpanded
                  ? BistreUiIcon.chevronDown
                  : BistreUiIcon.chevronEnd,
              size: 11,
              color: theme.inkSecondary,
            ),
            onPressed: () => setState(() => _toolsExpanded = !_toolsExpanded),
          ),
        ),
        DisclosureReveal(
          open: _toolsExpanded,
          childBuilder: (_) => Padding(
            padding: BistreSpacing.steb(8, 6, 0, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final tool in tools)
                  Padding(
                    padding: BistreSpacing.xy(0, 3),
                    child: _permRow(
                      l10n,
                      'mcp_tool_perm_${sid}_$tool',
                      tool,
                      mcpToolPermissionKey(sid, tool),
                      inherited,
                      isTool: true,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final s = widget.server;
    final tools = widget.report?.toolNames.isNotEmpty == true
        ? (widget.report!.toolNames.toSet().toList()..sort())
        : cachedMcpToolsFor(ctrl, s.id);
    return FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(l10n, widget.report?.toolNames.length ?? tools.length),
          const SizedBox(height: 8),
          if (widget.failure case final err?) ...[
            _buildInlineFailure(context, l10n, err),
            const SizedBox(height: 8),
          ],
          _permRow(
            l10n,
            'mcp_server_perm_${s.id}',
            l10n.t(L10nKey.settingsAgentMcpServerPerm),
            mcpServerPermissionKey(s.id),
            ctrl.toolPermissionFor('mcp'),
          ),
          if (tools.isNotEmpty)
            _buildToolsSection(l10n, BistreTheme.of(context), tools),
          const SizedBox(height: 8),
          if (s.transport == 'stdio')
            McpEnvEditor(
              key: ValueKey('mcp_env_${s.id}'),
              controller: ctrl,
              server: s,
            )
          else
            McpTokenRow(
              key: ValueKey(s.id),
              controller: ctrl,
              serverId: s.id,
              authMode: s.authMode,
              onAuthModeChanged: (m) => _updateServer(s.copyWith(authMode: m)),
            ),
        ],
      ),
    );
  }
}
