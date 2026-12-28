import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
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
import '../shared/settings_helpers.dart' show buildSettingsHoverTile;
import '../shared/settings_ledger_widgets.dart'
    show SettingsLedgerSearchField, SettingsLtrMetricText, SettingsRubricRow;
import '../shared/settings_rows.dart' show SettingsSubpageHeader;
import 'mcp_import_dialog.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';

/// Full-width single-column MCP server directory and drill-down inspector.
///
/// Renders configured servers as a hairline-separated vertical list with fuzzy
/// search, and drills into a single-column `Agent > MCP > <Server name>`
/// subpage with a borderless `< Back` header for per-server settings.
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
    widget.onRegisterBackHandler?.call(_handleBack);
  }

  @override
  void didUpdateWidget(covariant McpDirectoryWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(_handleBack);
    }
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  bool _handleBack() {
    if (!mounted || _selectedServerId == null) return false;
    setState(() => _selectedServerId = null);
    return true;
  }

  void _openServerDetail(String serverId) {
    setState(() => _selectedServerId = serverId);
  }

  void _closeServerDetail() {
    if (_selectedServerId == null) return;
    setState(() => _selectedServerId = null);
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
    EngineMcpServerConfig s,
  ) {
    final ctrl = widget.controller;
    final outcome = widget.outcomes[s.id];
    final report = outcome?.report;
    final failure = outcome?.failure;
    final toolsCount =
        report?.toolNames.length ?? cachedMcpToolsFor(ctrl, s.id).length;
    final rawStatus = failure != null
        ? theme.statusErr
        : (s.enabled ? theme.statusOk : theme.inkMuted);
    final statusInk = BistreAccentOption.readableInk(
      rawStatus,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final railColor = theme.reducedEffects ? theme.borderControl : rawStatus;
    final endpoint = s.transport == 'http'
        ? s.url.trim()
        : <String>[
            s.command.trim(),
            ...s.args,
          ].where((p) => p.isNotEmpty).join(' ');
    final checkedMs = widget.checkedAtMs[s.id];
    final checkedClock = checkedMs == null
        ? null
        : l10n.formatClockTime(DateTime.fromMillisecondsSinceEpoch(checkedMs));
    return buildSettingsHoverTile(
      key: ValueKey<String>('mcp_list_row_${s.id}'),
      label: s.name,
      borderRadius: BorderRadius.zero,
      repaintBoundary: true,
      onTap: () => _openServerDetail(s.id),
      builder: (_, hovered) => bistrePanel(
        hovered ? theme.hoverTint : null,
        padding: BistreSpacing.xy(0, BistreSpacing.s12),
        child: SettingsRubricRow(
          rubricKey: ValueKey<String>('mcp_server_rail_${s.id}'),
          rubricColor: railColor,
          rubricInset: 4,
          padding: const EdgeInsetsDirectional.fromSTEB(12, 2, 4, 2),
          child: LabelControlLayout(
            label: bistreColumn(
              [
                bistreRow(
                  [
                    bistreDot(statusInk, 6),
                    InkText(s.name, role: InkTextRole.labelStrong).exp,
                  ],
                  spacing: 8,
                  max: true,
                ),
                bistreWrap(
                  [
                    SettingsLtrMetricText(
                      s.transport.toUpperCase(),
                      color: statusInk,
                      fontWeight: FontWeight.w500,
                    ),
                    if (report != null)
                      SettingsLtrMetricText(
                        'MCP ${report.negotiatedProtocol}',
                        color: theme.inkMuted,
                      ),
                    if (report != null || toolsCount > 0)
                      InkText.caption(
                        l10n.t(L10nKey.settingsAgentMcpToolsCount, {
                          'count': toolsCount,
                        }),
                        color: theme.inkMuted,
                        singleLine: true,
                        tabularFigures: true,
                      ),
                    if (checkedClock != null)
                      SettingsLtrMetricText(
                        checkedClock,
                        key: ValueKey<String>('mcp_checked_at_${s.id}'),
                        color: theme.inkMuted,
                      ),
                  ],
                  spacing: 10,
                  runSpacing: 2,
                  center: true,
                ),
                if (endpoint.isNotEmpty)
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: InkText(
                      endpoint,
                      key: ValueKey<String>('mcp_endpoint_readout_${s.id}'),
                      role: InkTextRole.codeBlock,
                      color: theme.inkMuted,
                      singleLine: true,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              spacing: 3,
              start: true,
            ),
            control: bistreRow([
              BistreSwitch(
                key: ValueKey('mcp_enabled_${s.id}'),
                value: s.enabled,
                semanticsLabel: s.name,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onChanged: (v) => unawaited(
                  updateMcpServerConfig(
                    ctrl,
                    s.copyWith(enabled: v),
                    quiet: true,
                  ),
                ),
              ),
              BistreUiIcon.chevronEnd.glyph(13, theme.inkMuted),
            ], spacing: 10),
          ),
        ),
      ),
    );
  }

  Widget _buildSingleColumnList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineMcpServerConfig> filtered,
  ) {
    return bistreColumn([
      const FolioDivider(),
      for (var i = 0; i < filtered.length; i++) ...[
        if (i > 0) const FolioDivider(),
        _buildServerListRow(theme, l10n, filtered[i]),
      ],
      const FolioDivider(),
    ]);
  }

  Widget _buildServerDetailSubpage(
    BistreLocalizationController l10n,
    EngineMcpServerConfig selected,
  ) {
    final ctrl = widget.controller;
    final tr = l10n.t;
    final breadcrumb =
        '${tr(L10nKey.settingsTabAgent)} > '
        '${tr(L10nKey.settingsSubtabAgentMcp)} > ${selected.name}';
    return RepaintBoundary(
      child: FolioFadeSlide(
        key: ValueKey<String>('mcp_detail_${selected.id}'),
        beginOffset: const Offset(0, 0.014),
        fade: true,
        duration: BistreMotion.travelling,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: bistreColumn([
          SettingsSubpageHeader(
            key: ValueKey<String>('mcp_server_subpage_header_${selected.id}'),
            onBack: _closeServerDetail,
            title: breadcrumb,
          ),
          const FolioDivider(),
          McpServerRow(
            key: ValueKey<String>('mcp_row_${selected.id}'),
            controller: ctrl,
            server: selected,
            report: widget.outcomes[selected.id]?.report,
            failure: widget.outcomes[selected.id]?.failure,
            checkedAtMs: widget.checkedAtMs[selected.id],
            onDiscover: widget.discoveringBusy
                ? null
                : () => widget.onDiscoverServer(selected),
          ),
          const FolioDivider(),
        ], spacing: BistreSpacing.s12),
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
        child: _buildServerDetailSubpage(l10n, selected),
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
