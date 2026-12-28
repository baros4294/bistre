import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart';
import '../shared/settings_ledger_widgets.dart'
    show
        SettingsLedgerSearchField,
        SettingsLtrMetricText,
        kSettingsLedgerRubricWidth;
import 'mcp_import_dialog.dart';
import 'mcp_registry_browser.dart';
import 'mcp_server_row.dart';

/// Full-width responsive MCP server directory and tool inspector workspace.
///
/// Splits into an architectural Master-Detail view (`1 px` hairline vertical
/// divider, `2.5 px` `accentBrass` active rail, built-in fuzzy search, tabular
/// counts) on desktop (`>= 820 dp` effective width) and collapses cleanly to a
/// hairline-separated single column on narrow viewports, 320 dp phones, and
/// 200% text scale.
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
  String? _selectedServerId;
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

  Widget _buildMasterDetail(
    BistreThemeData theme,
    List<EngineMcpServerConfig> filtered,
  ) {
    final ctrl = widget.controller;
    final selected =
        filtered.where((s) => s.id == _selectedServerId).firstOrNull ??
        filtered.first;
    final useBoundedList = filtered.length > 10;
    Widget buildRow(int index) {
      final srv = filtered[index];
      final outcome = widget.outcomes[srv.id];
      final count =
          outcome?.report?.toolNames.length ??
          cachedMcpToolsFor(ctrl, srv.id).length;
      return _McpDirectoryRow(
        server: srv,
        selected: srv.id == selected.id,
        toolCount: count,
        hasError: outcome?.failure != null,
        onSelect: () => setState(() => _selectedServerId = srv.id),
      );
    }

    final directoryList = useBoundedList
        ? ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 520),
            child: ListView.separated(
              key: const Key('mcp_master_directory_list'),
              padding: EdgeInsets.zero,
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const FolioDivider(),
              itemBuilder: (_, index) => buildRow(index),
            ),
          )
        : bistreColumn([
            for (var i = 0; i < filtered.length; i++) ...[
              if (i > 0) const FolioDivider(),
              buildRow(i),
            ],
          ]);

    final inspector = RepaintBoundary(
      child: FolioSwitchTransition(
        transitionKey: selected.id,
        beginOffset: const Offset(0, 0.015),
        beginOpacity: 0.25,
        duration: BistreMotion.micro,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: McpServerRow(
          key: ValueKey<String>('mcp_inspector_${selected.id}'),
          controller: ctrl,
          server: selected,
          report: widget.outcomes[selected.id]?.report,
          failure: widget.outcomes[selected.id]?.failure,
          checkedAtMs: widget.checkedAtMs[selected.id],
          onDiscover: widget.discoveringBusy
              ? null
              : () => widget.onDiscoverServer(selected),
        ),
      ),
    );

    return bistreColumn([
      const FolioDivider(),
      BistreSpacing.xy(0, BistreSpacing.s12).pad(
        Row(
          key: const Key('mcp_master_detail_split'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 4,
              child: KeyedSubtree(
                key: const Key('mcp_master_directory'),
                child: directoryList,
              ),
            ),
            const SizedBox(width: 20),
            Expanded(
              flex: 7,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: BorderDirectional(
                    start: BorderSide(
                      color: theme.reducedEffects
                          ? theme.borderControl
                          : theme.borderHairline,
                    ),
                  ),
                ),
                child: BistreSpacing.only(s: 20).pad(
                  KeyedSubtree(
                    key: const Key('mcp_detail_inspector'),
                    child: inspector,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      const FolioDivider(),
    ]);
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
            LayoutBuilder(
              builder: (context, constraints) {
                final effectiveW = constraints.maxWidth / textScaleOf(context);
                final masterDetail =
                    servers.length > 1 &&
                    effectiveW >= 820 &&
                    !isPhoneWidth(context) &&
                    textScaleOf(context) < kHeaderStackTextScale;
                return masterDetail
                    ? _buildMasterDetail(theme, filtered)
                    : _buildSingleColumnList(filtered);
              },
            ),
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

class _McpDirectoryRow extends StatelessWidget {
  const _McpDirectoryRow({
    required this.server,
    required this.selected,
    required this.toolCount,
    required this.hasError,
    required this.onSelect,
  });

  final EngineMcpServerConfig server;
  final bool selected, hasError;
  final int toolCount;
  final VoidCallback onSelect;

  Color _railColor(BistreThemeData theme) {
    if (selected) {
      return theme.reducedEffects ? theme.borderControl : theme.accentBrass;
    }
    if (hasError) {
      return theme.reducedEffects ? theme.borderControl : theme.statusErr;
    }
    return theme.accentBrass.withValues(alpha: 0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final rawStatus = hasError
        ? theme.statusErr
        : (server.enabled ? theme.statusOk : theme.inkMuted);
    final selectedFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgCanvas,
          );
    final statusColor = BistreAccentOption.readableInk(
      rawStatus,
      <Color>[selected ? selectedFill : theme.bgCanvas],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final endpoint = server.transport == 'http'
        ? server.url.trim()
        : server.command.trim();
    return AdaptiveTapTarget(
      compact: true,
      child: BistreInteractive(
        key: ValueKey<String>('mcp_dir_row_${server.id}'),
        selected: selected,
        semanticsLabel: server.name,
        onTap: onSelect,
        builder: (_, hovered, focused) => Stack(
          children: [
            EaseDecoration(
              decoration: BoxDecoration(
                color: selected
                    ? selectedFill
                    : (hovered ? theme.hoverTint : null),
                border: focused
                    ? Border.all(
                        color: theme.reducedEffects
                            ? theme.borderControl
                            : theme.accentBrass,
                        width: 1.5,
                      )
                    : (selected && theme.reducedEffects
                          ? Border.all(color: theme.borderControl)
                          : null),
              ),
              child: BistreSpacing.steb(12, 10, 10, 10).pad(
                bistreColumn(
                  [
                    bistreRow(
                      [
                        bistreDot(statusColor, 6),
                        InkText(
                          server.name,
                          role: selected
                              ? InkTextRole.labelStrong
                              : InkTextRole.bodyCompact,
                          color: theme.inkPrimary,
                          singleLine: true,
                        ).exp,
                        if (toolCount > 0)
                          SettingsLtrMetricText(
                            '$toolCount',
                            color: selected ? statusColor : theme.inkMuted,
                          ),
                      ],
                      spacing: 8,
                      max: true,
                    ),
                    BistreSpacing.only(s: 14).pad(
                      bistreRow(
                        [
                          SettingsLtrMetricText(
                            server.transport.toUpperCase(),
                            color: hasError ? statusColor : theme.inkMuted,
                          ),
                          if (endpoint.isNotEmpty)
                            Directionality(
                              textDirection: TextDirection.ltr,
                              child: InkText.caption(
                                endpoint,
                                color: theme.inkMuted,
                                singleLine: true,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ).exp,
                        ],
                        spacing: 8,
                        max: true,
                      ),
                    ),
                  ],
                  spacing: 2,
                  start: true,
                ),
              ),
            ),
            PositionedDirectional(
              start: 0,
              top: 6,
              bottom: 6,
              width: kSettingsLedgerRubricWidth,
              child: EaseDecoration(
                key: selected
                    ? ValueKey<String>('mcp_dir_active_rail_${server.id}')
                    : null,
                decoration: BoxDecoration(color: _railColor(theme)),
                child: const SizedBox.expand(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
