import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart';
import '../shared/settings_helpers.dart' show SettingsEntityTile;
import '../shared/settings_ledger_widgets.dart' show SettingsLedgerSearchField;
import '../shared/settings_rows.dart' show SettingsSubpageHeader;
import 'mcp_import_dialog.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';

/// Full-width single-column MCP server directory and tool inspector workspace.
///
/// Renders a clean single-column list of configured MCP servers with built-in
/// fuzzy search; tapping any server drills down into a full-width single-column
/// server configuration subpage (`Agent > MCP > <Server name>`) with a Back header.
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
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final Map<String, McpDiscoveryOutcome> outcomes;
  final Map<String, int> checkedAtMs;
  final bool discoveringBusy, registryOpen;
  final FocusNode addBtnFocus;
  final VoidCallback onOpenAdd, onToggleRegistry;
  final ValueChanged<EngineMcpServerConfig> onDiscoverServer;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<McpDirectoryWorkspace> createState() => _McpDirectoryWorkspaceState();
}

class _McpDirectoryWorkspaceState extends State<McpDirectoryWorkspace> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';
  String? _selectedServerId;
  FuzzySearchIndex<EngineMcpServerConfig>? _serverIndex;
  int _serverIndexSig = 0;

  @override
  void initState() {
    super.initState();
    widget.onRegisterBackHandler?.call(_handleSubpageBack);
  }

  @override
  void didUpdateWidget(covariant McpDirectoryWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(_handleSubpageBack);
    }
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  bool _handleSubpageBack() {
    if (!mounted || _selectedServerId == null) return false;
    setState(() => _selectedServerId = null);
    return true;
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

  Widget _buildServerListRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineMcpServerConfig server,
  ) {
    final ctrl = widget.controller;
    final outcome = widget.outcomes[server.id];
    final rawStatus = outcome?.failure != null
        ? theme.statusErr
        : (server.enabled ? theme.statusOk : theme.inkMuted);
    final statusInk = BistreAccentOption.readableInk(
      rawStatus,
      <Color>[theme.bgElevated, theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final endpoint = server.transport == 'http'
        ? server.url.trim()
        : <String>[
            server.command.trim(),
            ...server.args,
          ].where((p) => p.isNotEmpty).join(' ');
    final subtitle = endpoint.isNotEmpty
        ? '${server.transport.toUpperCase()} · $endpoint'
        : server.transport.toUpperCase();
    final toolCount =
        outcome?.report?.toolNames.length ??
        cachedMcpToolsFor(ctrl, server.id).length;
    return SettingsEntityTile(
      key: ValueKey<String>('mcp_row_${server.id}'),
      label: server.name,
      subtitle: subtitle,
      muted: !server.enabled,
      selected: false,
      cardRow: true,
      leading: bistreDot(statusInk, 7),
      trailing: (outcome?.report != null || toolCount > 0)
          ? InkText.caption(
              l10n.t(L10nKey.settingsAgentMcpToolsCount, {'count': toolCount}),
              color: theme.inkMuted,
              singleLine: true,
              tabularFigures: true,
            )
          : null,
      onTap: () => setState(() => _selectedServerId = server.id),
    );
  }

  Widget _buildSingleColumnList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineMcpServerConfig> filtered,
  ) => BistreSettingsSection(
    children: [
      for (final server in filtered) _buildServerListRow(theme, l10n, server),
    ],
  );

  Widget _buildServerSubpage(
    BistreLocalizationController l10n,
    EngineMcpServerConfig server,
  ) {
    final ctrl = widget.controller;
    return RepaintBoundary(
      child: FolioFadeSlide(
        key: ValueKey<String>('mcp_subpage_${server.id}'),
        beginOffset: const Offset(0, 0.014),
        fade: true,
        duration: BistreMotion.travelling,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: bistreColumn([
          SettingsSubpageHeader(
            onBack: () => setState(() => _selectedServerId = null),
            backLabel: l10n.t(L10nKey.settingsSubtabAgentMcp),
          ),
          McpServerRow(
            key: ValueKey<String>('mcp_row_${server.id}'),
            controller: ctrl,
            server: server,
            report: widget.outcomes[server.id]?.report,
            failure: widget.outcomes[server.id]?.failure,
            checkedAtMs: widget.checkedAtMs[server.id],
            onDiscover: widget.discoveringBusy
                ? null
                : () => widget.onDiscoverServer(server),
          ),
        ], spacing: BistreSpacing.s16),
      ),
    );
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
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = widget.controller;
    final servers = ctrl.mcpServers;
    final selected = _selectedServerId == null
        ? null
        : servers.where((s) => s.id == _selectedServerId).firstOrNull;
    if (selected != null) {
      return BistreSettingAnchor(
        anchorKey: 'agent.mcp',
        borderRadius: BistreRadius.surface,
        child: _buildServerSubpage(l10n, selected),
      );
    }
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
            _buildSingleColumnList(theme, l10n, filtered),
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
