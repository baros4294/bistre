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
    required this.onDiscover,
  });

  final FolioController controller;
  final EngineMcpServerConfig server;

  /// The last discovery of this server, or null before one.
  final EngineMcpDiscoveryReport? report;

  /// Refresh tools; null while a discovery runs.
  final VoidCallback? onDiscover;

  @override
  State<McpServerRow> createState() => _McpServerRowState();
}

class _McpServerRowState extends State<McpServerRow> {
  bool _toolsExpanded = false;

  static String _permModeLabel(
    BistreLocalizationController l10n,
    String mode,
  ) => switch (mode) {
    'allow' => l10n.t(L10nKey.settingsAgentPermAllow),
    'off' => l10n.t(L10nKey.settingsAgentPermOff),
    _ => l10n.t(L10nKey.settingsAgentPermAsk),
  };

  static List<BistreDropdownOption<String>> _permissionOptions(
    BistreLocalizationController l10n,
    String inheritedMode,
  ) => <BistreDropdownOption<String>>[
    BistreDropdownOption<String>(
      value: 'inherit',
      label: l10n.t(L10nKey.settingsAgentPermInheritEffective, {
        'mode': _permModeLabel(l10n, inheritedMode),
      }),
    ),
    for (final (v, k) in const [
      ('ask', L10nKey.settingsAgentPermAsk),
      ('allow', L10nKey.settingsAgentPermAllow),
      ('off', L10nKey.settingsAgentPermOff),
    ])
      BistreDropdownOption<String>(value: v, label: l10n.t(k)),
  ];

  static String _meta(
    BistreLocalizationController l10n,
    EngineMcpServerConfig server,
    EngineMcpDiscoveryReport? report,
    int cachedToolCount,
  ) {
    final count = report?.toolNames.length ?? cachedToolCount;
    return l10n.joinMeta([
      server.transport.toUpperCase(),
      report != null
          ? 'MCP ${report.negotiatedProtocol}'
          : (server.transport == 'http' ? server.url : server.command),
      if (report != null || count > 0)
        l10n.t(L10nKey.settingsAgentMcpToolsCount, {'count': count}),
    ]);
  }

  List<String> _discoveredTools() => widget.report?.toolNames.isNotEmpty == true
      ? (widget.report!.toolNames.toSet().toList()..sort())
      : cachedMcpToolsFor(widget.controller, widget.server.id);

  Widget _permissionRow(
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
      key: ValueKey<String>(key),
      semanticsLabel: label,
      selected: mcpPermissionOverrideFor(widget.controller, permKey),
      onSelected: (v) =>
          unawaited(setMcpPermissionOverride(widget.controller, permKey, v)),
      options: _permissionOptions(l10n, inherited),
    ),
  );

  Widget _buildToolOverrides(
    BistreLocalizationController l10n,
    List<String> tools,
  ) {
    final sid = widget.server.id;
    final inherited = effectiveMcpServerPermissionFor(widget.controller, sid);
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 6, start: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final toolName in tools)
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(vertical: 3),
              child: _permissionRow(
                l10n,
                'mcp_tool_perm_${sid}_$toolName',
                toolName,
                mcpToolPermissionKey(sid, toolName),
                inherited,
                isTool: true,
              ),
            ),
        ],
      ),
    );
  }

  void _updateServer(EngineMcpServerConfig next) =>
      unawaited(updateMcpServerConfig(widget.controller, next, quiet: true));

  Widget _buildHeader(BistreLocalizationController l10n, int toolCount) {
    final ctrl = widget.controller;
    final server = widget.server;
    return LabelControlLayout(
      label: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkText(server.name, role: InkTextRole.labelStrong),
          const SizedBox(height: 2),
          InkText(
            _meta(l10n, server, widget.report, toolCount),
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
            key: ValueKey('mcp_enabled_${server.id}'),
            value: server.enabled,
            semanticsLabel: server.name,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => _updateServer(server.copyWith(enabled: v)),
          ),
          EngravedButton(
            label: l10n.t(L10nKey.settingsAgentMcpDiscover),
            compact: true,
            onPressed: widget.onDiscover,
          ),
          BistreIconButton(
            icon: BistreUiIcon.trash,
            size: 14,
            dimension: 28,
            semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove, {
              'name': server.name,
            }),
            onPressed: () => unawaited(ctrl.removeMcpServer(server.id)),
          ),
        ],
      ),
    );
  }

  Widget _buildPermissionsSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> tools,
  ) {
    final sid = widget.server.id;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _permissionRow(
          l10n,
          'mcp_server_perm_$sid',
          l10n.t(L10nKey.settingsAgentMcpServerPerm),
          mcpServerPermissionKey(sid),
          widget.controller.toolPermissionFor('mcp'),
        ),
        if (tools.isNotEmpty) ...[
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
            childBuilder: (_) => _buildToolOverrides(l10n, tools),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final server = widget.server;
    final tools = _discoveredTools();
    return FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(l10n, tools.length),
          const SizedBox(height: 8),
          _buildPermissionsSection(BistreTheme.of(context), l10n, tools),
          const SizedBox(height: 8),
          if (server.transport == 'stdio')
            McpEnvEditor(
              key: ValueKey('mcp_env_${server.id}'),
              controller: widget.controller,
              server: server,
            )
          else
            McpTokenRow(
              key: ValueKey(server.id),
              controller: widget.controller,
              serverId: server.id,
              authMode: server.authMode,
              onAuthModeChanged: (m) =>
                  _updateServer(server.copyWith(authMode: m)),
            ),
        ],
      ),
    );
  }
}
