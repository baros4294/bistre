import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLedgerSearchField;
import 'mcp_import_dialog.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';

/// Full-width single-column MCP server directory and tool inspector workspace.
///
/// Flows as one continuous hairline-separated vertical list with built-in
/// fuzzy search and single-expand per-server disclosures on desktop and mobile.
class McpDirectoryWorkspace extends StatefulWidget {
  const McpDirectoryWorkspace({
    super.key,
    required this.controller,
    required this.outcomes,
    required this.discoveringBusy,
    required this.registryOpen,
    required this.addBtnFocus,
    required this.onOpenAdd,
    required this.onToggleRegistry,
    required this.onDiscoverServer,
    this.checkedAtMs = const <String, int>{},
  });

  final FolioController controller;
  final Map<String, McpDiscoveryOutcome> outcomes;
  final Map<String, int> checkedAtMs;
  final bool discoveringBusy, registryOpen;
  final FocusNode addBtnFocus;
  final VoidCallback onOpenAdd, onToggleRegistry;
  final ValueChanged<EngineMcpServerConfig> onDiscoverServer;

  @override
  State<McpDirectoryWorkspace> createState() => _McpDirectoryWorkspaceState();
}

class _McpDirectoryWorkspaceState extends State<McpDirectoryWorkspace> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';
  FuzzySearchIndex<EngineMcpServerConfig>? _serverIndex;
  int _serverIndexSig = 0;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<EngineMcpServerConfig> _filterServers(
    FolioController ctrl,
    List<EngineMcpServerConfig> servers,
  ) {
    if (_query.trim().isEmpty) return servers;
    final sig = Object.hashAll([
      for (final s in servers)
        Object.hash(
          s.id,
          s.name,
          s.transport,
          s.url,
          s.command,
          cachedMcpToolsFor(ctrl, s.id).length,
        ),
    ]);
    if (_serverIndex == null || _serverIndexSig != sig) {
      _serverIndexSig = sig;
      _serverIndex = FuzzySearchIndex<EngineMcpServerConfig>(
        servers,
        fieldsOf: (s) => <String>[
          s.name,
          s.transport,
          s.url,
          s.command,
          ...cachedMcpToolsFor(ctrl, s.id),
        ],
      );
    }
    return _serverIndex!.search(_query);
  }

  Widget _buildSingleColumnList(List<EngineMcpServerConfig> filtered) {
    final ctrl = widget.controller;
    return bistreColumn([
      const FolioDivider(),
      for (var i = 0; i < filtered.length; i++) ...[
        if (i > 0) const FolioDivider(),
        BistreSpacing.xy(0, BistreSpacing.s12).pad(
          McpServerRow(
            key: ValueKey<String>('mcp_row_${filtered[i].id}'),
            controller: ctrl,
            server: filtered[i],
            report: widget.outcomes[filtered[i].id]?.report,
            failure: widget.outcomes[filtered[i].id]?.failure,
            checkedAtMs: widget.checkedAtMs[filtered[i].id],
            onDiscover: widget.discoveringBusy
                ? null
                : () => widget.onDiscoverServer(filtered[i]),
          ),
        ),
      ],
      const FolioDivider(),
    ]);
  }

  Widget _buildEmptyState(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => bistreColumn([
    const FolioDivider(),
    FolioEmptyState(
      key: const Key('mcp_servers_empty_state'),
      icon: BistreUiIcon.mcpPlug,
      title: l10n.t(L10nKey.settingsAgentMcpEmptyTitle),
      emphasizeRail: true,
    ),
    const FolioDivider(),
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = widget.controller;
    final servers = ctrl.mcpServers;
    final filtered = _filterServers(ctrl, servers);

    return BistreSettingAnchor(
      anchorKey: 'agent.mcp',
      borderRadius: BistreRadius.surface,
      child: bistreColumn([
        BistreActionBar(
          primary: EngravedButton(
            key: const Key('mcp_add_open_btn'),
            focusNode: widget.addBtnFocus,
            label: tr(L10nKey.settingsAgentMcpAdd),
            primary: true,
            compact: true,
            icon: BistreUiIcon.plus,
            iconColor: theme.onAccentWax,
            onPressed: widget.onOpenAdd,
          ),
          secondary: [
            EngravedButton(
              label: tr(L10nKey.settingsAgentMcpRegistryOpen),
              compact: true,
              expanded: widget.registryOpen,
              trailing: VSyncDisclosureChevron(
                open: widget.registryOpen,
                vertical: true,
                size: 11,
                color: widget.registryOpen
                    ? theme.accentBrass
                    : theme.inkSecondary,
                reduceMotionOverride: ctrl.reduceMotionOverride,
              ),
              onPressed: widget.onToggleRegistry,
            ),
            EngravedButton(
              label: tr(L10nKey.settingsAgentImportMcpJson),
              compact: true,
              onPressed: () =>
                  unawaited(showMcpImportDialog(context, controller: ctrl)),
            ),
          ],
        ),
        if (servers.isNotEmpty) ...[
          SettingsLedgerSearchField(
            controller: _searchCtrl,
            focusNode: _searchFocus,
            query: _query,
            inputKey: const Key('mcp_server_search_input'),
            countKey: const Key('mcp_directory_count'),
            placeholder: tr(L10nKey.settingsAgentMcpSearchServers),
            semanticsLabel: tr(L10nKey.settingsAgentMcpSearchServers),
            clearSemanticsLabel: tr(L10nKey.settingsClearSearch),
            visibleCount: filtered.length,
            totalCount: servers.length,
            onChanged: (v) => setState(() => _query = v),
            onClear: () {
              _searchCtrl.clear();
              setState(() => _query = '');
            },
          ),
          if (filtered.isEmpty)
            bistreColumn([
              const FolioDivider(),
              FolioEmptyState.compact(
                icon: BistreUiIcon.search,
                title: tr(L10nKey.commonNoMatches),
                actionLabel: tr(L10nKey.settingsClearSearch),
                onAction: () {
                  _searchCtrl.clear();
                  setState(() => _query = '');
                },
                padding: BistreSpacing.xy(BistreSpacing.s12, BistreSpacing.s16),
                announce: true,
              ),
              const FolioDivider(),
            ])
          else
            _buildSingleColumnList(filtered),
        ] else if (!widget.registryOpen)
          _buildEmptyState(theme, l10n),
        DisclosureReveal(
          open: widget.registryOpen,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          childBuilder: (_) => BistreSettingAnchor(
            anchorKey: 'agent.mcp.registry',
            borderRadius: BistreRadius.control,
            child: McpRegistryBrowser(controller: ctrl),
          ),
        ),
      ], spacing: BistreSpacing.s16),
    );
  }
}
