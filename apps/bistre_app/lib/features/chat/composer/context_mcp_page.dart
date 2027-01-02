import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Callback fired when a user toggles an MCP tool on or off from the context panel.
typedef ContextMcpToolToggle = Future<void> Function(String, String, bool);

typedef _IndexedMcpTool = ({
  EngineMcpServerUsage server,
  EngineMcpToolUsage tool,
});

/// MCP tools drill-down ledger with built-in fuzzy search for unlimited tools.
class ContextMcpPage extends StatefulWidget {
  const ContextMcpPage({
    super.key,
    required this.breakdown,
    required this.onBack,
    this.onToggleTool,
  });

  final EngineContextBreakdown breakdown;
  final VoidCallback onBack;
  final ContextMcpToolToggle? onToggleTool;

  @override
  State<ContextMcpPage> createState() => _ContextMcpPageState();
}

class _ContextMcpPageState extends State<ContextMcpPage> {
  static const int _kSearchThreshold = 4;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'context_mcp_search');
  late List<_IndexedMcpTool> _allTools;
  late FuzzySearchIndex<_IndexedMcpTool> _index;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _rebuildIndex();
  }

  @override
  void didUpdateWidget(covariant ContextMcpPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.breakdown != widget.breakdown) _rebuildIndex();
  }

  @override
  void dispose() {
    _searchFocus.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _rebuildIndex() {
    _allTools = <_IndexedMcpTool>[
      for (final s in widget.breakdown.mcp)
        for (final t in s.tools) (server: s, tool: t),
    ];
    _index = FuzzySearchIndex<_IndexedMcpTool>(
      _allTools,
      fieldsOf: (e) => <String>[e.tool.name, e.server.label],
    );
  }

  List<({EngineMcpServerUsage server, List<EngineMcpToolUsage> tools})>
  _filteredGroups() {
    final trimmed = _query.trim();
    if (trimmed.isEmpty) {
      return [
        for (final s in widget.breakdown.mcp) (server: s, tools: s.tools),
      ];
    }
    final byServer = <String, List<EngineMcpToolUsage>>{};
    final order = <EngineMcpServerUsage>[];
    for (final hit in _index.search(trimmed)) {
      final sid = hit.server.serverId;
      if (!byServer.containsKey(sid)) {
        order.add(hit.server);
        byServer[sid] = <EngineMcpToolUsage>[];
      }
      byServer[sid]!.add(hit.tool);
    }
    return [for (final s in order) (server: s, tools: byServer[s.serverId]!)];
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final showSearch =
        _allTools.length >= _kSearchThreshold || _query.isNotEmpty;
    final groups = _filteredGroups();
    return LayoutBuilder(
      builder: (_, constraints) {
        final list = ScrollEdgeFade.singleChild(
          fadeColor: theme.bgElevated,
          child: groups.isEmpty
              ? BistreSpacing.symV(16).pad(
                  Center(
                    child: InkText.caption(
                      l10n.t(L10nKey.commonNoMatches),
                      color: theme.inkMuted,
                    ),
                  ),
                )
              : bistreColumn([
                  for (var sIdx = 0; sIdx < groups.length; sIdx++) ...[
                    if (sIdx > 0) const FolioDivider(),
                    _mcpTokenRow(
                      theme,
                      l10n,
                      groups[sIdx].server.label,
                      groups[sIdx].server.tokens,
                      header: true,
                    ),
                    for (
                      var tIdx = 0;
                      tIdx < groups[sIdx].tools.length;
                      tIdx++
                    ) ...[
                      if (tIdx > 0) const FolioDivider(),
                      _mcpToolEntry(
                        theme,
                        l10n,
                        groups[sIdx].server.serverId,
                        groups[sIdx].tools[tIdx],
                        widget.onToggleTool,
                      ),
                    ],
                  ],
                  if (widget.breakdown.mcpTruncated) ...[
                    const FolioDivider(),
                    BistreSpacing.only(t: 6).pad(
                      InkText.caption(l10n.t(L10nKey.chatContextMcpTruncated)),
                    ),
                  ],
                ]),
        );
        return bistreColumn([
          bistreWrap(
            [
              EngravedButton(
                label: l10n.t(L10nKey.chatContextBack),
                compact: true,
                quiet: true,
                icon: BistreUiIcon.chevronStart,
                iconSize: 11,
                onPressed: widget.onBack,
              ),
              BistrePanelHeader(title: l10n.t(L10nKey.chatContextMcpPageTitle)),
            ],
            spacing: 8,
            runSpacing: 6,
            center: true,
          ),
          if (showSearch)
            BistreSearchField(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              inputKey: const Key('context_mcp_search_input'),
              placeholder: l10n.t(L10nKey.chatContextMcpPageTitle),
              compact: true,
              canvasBase: false,
              onChanged: (v) => setState(() => _query = v),
            ),
          const FolioDivider(),
          if (constraints.hasBoundedHeight)
            Flexible(child: list)
          else
            list.constrain(maxHeight: 320.0),
        ], spacing: BistreSpacing.s8);
      },
    );
  }
}

Widget _mcpTokenRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String label,
  int tokens, {
  bool header = false,
  bool muted = false,
  bool active = false,
  Widget? trailing,
}) {
  final tok = InkText.caption(
    l10n.t(L10nKey.chatContextTokens, {'tokens': l10n.compactCount(tokens)}),
    color: header ? theme.inkSecondary : theme.inkMuted,
    tabularFigures: true,
    textDirection: TextDirection.ltr,
  );
  return (header ? BistreSpacing.only(t: 10, b: 4) : BistreSpacing.xy(4, 5))
      .pad(
        LabelControlLayout(
          gap: 8,
          stackGap: 2,
          label: InkText(
            label,
            role: header ? InkTextRole.sectionEyebrow : InkTextRole.bodyCompact,
            color: muted ? theme.inkMuted : null,
            fontWeight: active ? FontWeight.w500 : null,
            isHeader: header,
          ),
          control: trailing == null
              ? tok
              : bistreRow([tok, trailing], spacing: 8),
        ),
      );
}

Widget _mcpToolEntry(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String serverId,
  EngineMcpToolUsage tool,
  ContextMcpToolToggle? onToggleTool,
) => _mcpTokenRow(
  theme,
  l10n,
  tool.deferred
      ? l10n.t(L10nKey.chatContextToolOnDemand, {'name': tool.name})
      : tool.name,
  tool.tokens,
  muted: tool.deferred || tool.disabled,
  active: !tool.deferred && !tool.disabled,
  trailing: onToggleTool == null
      ? null
      : BistreSwitch(
          key: ValueKey('context_mcp_toggle_${serverId}_${tool.name}'),
          value: !tool.disabled,
          semanticsLabel: tool.name,
          onChanged: (on) => unawaited(onToggleTool(serverId, tool.name, on)),
        ),
);
