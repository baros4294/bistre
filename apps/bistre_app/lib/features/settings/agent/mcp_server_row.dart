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
      label: l10n.t(
        L10nKey.settingsAgentPermInheritEffective,
        <String, Object?>{'mode': _permModeLabel(l10n, inheritedMode)},
      ),
    ),
    BistreDropdownOption<String>(
      value: 'ask',
      label: l10n.t(L10nKey.settingsAgentPermAsk),
    ),
    BistreDropdownOption<String>(
      value: 'allow',
      label: l10n.t(L10nKey.settingsAgentPermAllow),
    ),
    BistreDropdownOption<String>(
      value: 'off',
      label: l10n.t(L10nKey.settingsAgentPermOff),
    ),
  ];

  static String _meta(
    BistreLocalizationController l10n,
    EngineMcpServerConfig server,
    EngineMcpDiscoveryReport? report,
    int cachedToolCount,
  ) {
    final target = server.transport == 'http' ? server.url : server.command;
    if (report == null) {
      if (cachedToolCount > 0) {
        final tools = l10n.t(
          L10nKey.settingsAgentMcpToolsCount,
          <String, Object?>{'count': cachedToolCount},
        );
        return l10n.joinMeta(<String>[
          server.transport.toUpperCase(),
          target,
          tools,
        ]);
      }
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

  List<String> _discoveredTools() {
    final reportTools = widget.report?.toolNames;
    if (reportTools != null && reportTools.isNotEmpty) {
      return reportTools.toSet().toList()..sort();
    }
    return cachedMcpToolsFor(widget.controller, widget.server.id);
  }

  Widget _buildToolOverrides(
    BuildContext context,
    BistreLocalizationController l10n,
    List<String> tools,
  ) {
    final ctrl = widget.controller;
    final server = widget.server;
    final inheritedServer = effectiveMcpServerPermissionFor(ctrl, server.id);
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 6, start: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final toolName in tools) ...[
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(vertical: 3),
              child: LabelControlLayout(
                gap: 8,
                stackGap: 4,
                label: InkText(
                  toolName,
                  role: InkTextRole.codeBlock,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                control: BistreDropdown<String>(
                  key: ValueKey<String>('mcp_tool_perm_${server.id}_$toolName'),
                  semanticsLabel: toolName,
                  selected: mcpToolPermissionOverrideFor(
                    ctrl,
                    server.id,
                    toolName,
                  ),
                  onSelected: (v) => unawaited(
                    setMcpToolPermission(ctrl, server.id, toolName, v),
                  ),
                  options: _permissionOptions(l10n, inheritedServer),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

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
            onPressed: widget.onDiscover,
          ),
          BistreIconButton(
            icon: BistreUiIcon.trash,
            size: 14,
            dimension: 28,
            semanticsLabel: l10n.t(L10nKey.settingsAgentMcpRemove),
            onPressed: () => unawaited(ctrl.removeMcpServer(server.id)),
          ),
        ],
      ),
    );
  }

  Widget _buildPermissionsSection(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<String> tools,
  ) {
    final ctrl = widget.controller;
    final server = widget.server;
    final globalMcpMode = ctrl.toolPermissionFor('mcp');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LabelControlLayout(
          gap: 8,
          stackGap: 4,
          label: InkText(
            l10n.t(L10nKey.settingsAgentMcpServerPerm),
            role: InkTextRole.bodyCompact,
          ),
          control: BistreDropdown<String>(
            key: ValueKey<String>('mcp_server_perm_${server.id}'),
            semanticsLabel: l10n.t(L10nKey.settingsAgentMcpServerPerm),
            selected: mcpServerPermissionOverrideFor(ctrl, server.id),
            onSelected: (v) =>
                unawaited(setMcpServerPermission(ctrl, server.id, v)),
            options: _permissionOptions(l10n, globalMcpMode),
          ),
        ),
        if (tools.isNotEmpty) ...[
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: EngravedButton(
              key: ValueKey<String>('mcp_tools_toggle_${server.id}'),
              label: l10n.t(
                L10nKey.settingsAgentMcpToolsCount,
                <String, Object?>{'count': tools.length},
              ),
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
            child: _toolsExpanded
                ? _buildToolOverrides(context, l10n, tools)
                : const SizedBox.shrink(),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final server = widget.server;
    final tools = _discoveredTools();

    return FolioSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(l10n, tools.length),
          const SizedBox(height: 8),
          _buildPermissionsSection(context, theme, l10n, tools),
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
