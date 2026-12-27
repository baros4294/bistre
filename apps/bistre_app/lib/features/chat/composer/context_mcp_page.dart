import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Callback fired when a user toggles an MCP tool on or off from the context panel.
typedef ContextMcpToolToggle = Future<void> Function(String, String, bool);

/// Second page of `ContextBreakdownPanel`: lists each MCP server and its tool schemas with
/// hairline-separated editorial rows, LTR `tabularFigures` token counts, instant fuzzy
/// search when tools grow, and quick enable/disable switches.
Widget buildContextMcpPage(
  BuildContext context,
  EngineContextBreakdown breakdown,
  VoidCallback onBack, {
  ContextMcpToolToggle? onToggleTool,
}) => ContextMcpPage(
  breakdown: breakdown,
  onBack: onBack,
  onToggleTool: onToggleTool,
);

typedef _IndexedMcpTool = ({
  EngineMcpServerUsage server,
  EngineMcpToolUsage tool,
});

/// Editorial MCP tools drill-down ledger with built-in fuzzy search for unlimited tools.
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
  bool _searchFocused = false;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onFocusChange);
    _rebuildIndex();
  }

  @override
  void didUpdateWidget(covariant ContextMcpPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.breakdown != widget.breakdown) _rebuildIndex();
  }

  @override
  void dispose() {
    _searchFocus
      ..removeListener(_onFocusChange)
      ..dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (_searchFocused != _searchFocus.hasFocus && mounted) {
      setState(() => _searchFocused = _searchFocus.hasFocus);
    }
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
    final matched = _index.search(trimmed);
    final byServer = <String, List<EngineMcpToolUsage>>{};
    final order = <EngineMcpServerUsage>[];
    for (final hit in matched) {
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
        _buildSearchField(theme, l10n.t(L10nKey.chatContextMcpPageTitle)),
      const FolioDivider(),
      ScrollEdgeFade.singleChild(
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
      ).constrain(maxHeight: 320.0 * math.max(1.0, textScaleOf(context))),
    ], spacing: BistreSpacing.s8);
  }

  Widget _buildSearchField(BistreThemeData theme, String label) => bistrePanel(
    theme.bgSurface,
    radius: BistreRadius.control,
    border: _searchFocused
        ? theme.accentBrass
        : (theme.reducedEffects ? theme.borderControl : theme.borderHairline),
    padding: BistreSpacing.xy(10, 6),
    child: bistreRow([
      BistreUiIcon.search.glyph(
        13,
        _searchFocused ? theme.accentBrass : theme.inkMuted,
      ),
      const SizedBox(width: 8),
      QuillInput(
        key: const Key('context_mcp_search_input'),
        controller: _searchCtrl,
        focusNode: _searchFocus,
        placeholder: label,
        semanticsLabel: label,
        maxLines: 1,
        submitOnEnter: false,
        frameless: true,
        compact: true,
        onChanged: (v) => setState(() => _query = v),
        onSubmitted: () {},
      ).exp,
    ], max: true),
  );
}

Widget _mcpTokenRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  String label,
  int tokens, {
  bool header = false,
  bool muted = false,
  bool activeRail = false,
  Widget? trailing,
}) {
  final tok = InkText.caption(
    l10n.t(L10nKey.chatContextTokens, {'tokens': l10n.compactCount(tokens)}),
    color: header ? theme.inkSecondary : theme.inkMuted,
    tabularFigures: true,
    textDirection: TextDirection.ltr,
  );
  final inner =
      (header
              ? BistreSpacing.only(t: 10, b: 4)
              : BistreSpacing.steb(activeRail ? 8 : 0, 5, 0, 5))
          .pad(
            LabelControlLayout(
              gap: 8,
              stackGap: 2,
              label: InkText(
                label,
                role: header
                    ? InkTextRole.sectionEyebrow
                    : InkTextRole.bodyCompact,
                color: muted ? theme.inkMuted : null,
                isHeader: header,
              ),
              control: trailing == null
                  ? tok
                  : bistreRow([tok, trailing], spacing: 8),
            ),
          );
  if (!activeRail) return inner;
  return Stack(
    children: [
      PositionedDirectional(
        start: 0,
        top: 6,
        bottom: 6,
        width: 2,
        child: ColoredBox(
          color: theme.reducedEffects
              ? theme.borderControl
              : theme.accentBrass.withValues(alpha: 0.72),
        ),
      ),
      inner,
    ],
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
  activeRail: !tool.deferred && !tool.disabled,
  trailing: onToggleTool == null
      ? null
      : BistreSwitch(
          key: ValueKey('context_mcp_toggle_${serverId}_${tool.name}'),
          value: !tool.disabled,
          semanticsLabel: tool.name,
          onChanged: (on) => unawaited(onToggleTool(serverId, tool.name, on)),
        ),
);
