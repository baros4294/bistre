import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/tap_target_expander.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLedgerSearchField;

/// Expandable, fuzzy-searchable, virtualized list of MCP server tools.
class McpToolsDisclosureSection extends StatefulWidget {
  const McpToolsDisclosureSection({
    super.key,
    required this.serverId,
    required this.tools,
    required this.reduceMotionOverride,
    required this.rowBuilder,
  });

  final String serverId;
  final List<String> tools;
  final bool reduceMotionOverride;
  final Widget Function(String tool) rowBuilder;

  @override
  State<McpToolsDisclosureSection> createState() =>
      _McpToolsDisclosureSectionState();
}

class _McpToolsDisclosureSectionState extends State<McpToolsDisclosureSection> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  bool _expanded = false;
  String _query = '';
  FuzzySearchIndex<String>? _index;
  int _indexSig = 0;

  @override
  void didUpdateWidget(covariant McpToolsDisclosureSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId) {
      _searchCtrl.clear();
      _query = '';
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<String> _filter(List<String> tools) {
    if (_query.trim().isEmpty) return tools;
    final sig = Object.hashAll(tools);
    if (_index == null || _indexSig != sig) {
      _indexSig = sig;
      _index = FuzzySearchIndex<String>(tools, fieldsOf: (t) => [t]);
    }
    return _index!.search(_query);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final sid = widget.serverId;
    final tools = widget.tools;
    final filtered = _filter(tools);
    final label = l10n.t(L10nKey.settingsAgentMcpToolsCount, {
      'count': tools.length,
    });

    return bistreColumn([
      AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: ValueKey('mcp_tools_toggle_$sid'),
          expanded: _expanded,
          semanticsLabel: label,
          onTap: () => setState(() => _expanded = !_expanded),
          builder: (_, hovered, focused) => EaseDecoration(
            decoration: bistreBox(
              color: hovered ? theme.hoverTint : null,
              radius: BistreRadius.chip,
              borderColor: focused
                  ? theme.accentBrass
                  : (theme.reducedEffects ? theme.borderControl : null),
              borderWidth: focused ? 1.5 : 1,
            ),
            child: BistreSpacing.xy(4, 6).pad(
              bistreRow(
                [
                  InkText.label(
                    label,
                    color: theme.inkPrimary,
                    tabularFigures: true,
                    singleLine: true,
                  ).exp,
                  VSyncDisclosureChevron(
                    key: ValueKey<String>('mcp_tools_chevron_$sid'),
                    open: _expanded,
                    vertical: true,
                    size: 11,
                    color: _expanded ? theme.accentBrass : theme.inkSecondary,
                    reduceMotionOverride: widget.reduceMotionOverride,
                  ),
                ],
                spacing: 6,
                max: true,
              ),
            ),
          ),
        ),
      ),
      DisclosureReveal(
        open: _expanded,
        reduceMotionOverride: widget.reduceMotionOverride,
        childBuilder: (_) => BistreSpacing.only(t: 8).pad(
          bistreColumn([
            if (tools.length > 3)
              SettingsLedgerSearchField(
                controller: _searchCtrl,
                focusNode: _searchFocus,
                query: _query,
                inputKey: ValueKey<String>('mcp_tool_search_$sid'),
                countKey: ValueKey<String>('mcp_tool_count_$sid'),
                placeholder: l10n.t(L10nKey.settingsAgentMcpSearchTools),
                semanticsLabel: l10n.t(L10nKey.settingsAgentMcpSearchTools),
                clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                visibleCount: filtered.length,
                totalCount: tools.length,
                compact: true,
                onChanged: (v) => setState(() => _query = v),
                onClear: () {
                  _searchCtrl.clear();
                  setState(() => _query = '');
                },
              ),
            if (filtered.isEmpty)
              BistreLiveStatus.text(
                l10n.t(L10nKey.commonNoMatches),
                color: theme.inkMuted,
                padding: BistreSpacing.xy(4, 8),
                debounce: BistreLiveStatus.defaultDebounce,
              )
            else if (filtered.length > 8)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: ScrollEdgeFade(
                  fadeColor: theme.bgCanvas,
                  child: ListView.separated(
                    key: ValueKey<String>('mcp_tool_list_$sid'),
                    padding: EdgeInsets.zero,
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) => const FolioDivider(),
                    itemBuilder: (_, index) =>
                        widget.rowBuilder(filtered[index]),
                  ),
                ),
              )
            else
              bistreColumn([
                for (var i = 0; i < filtered.length; i++) ...[
                  if (i > 0) const FolioDivider(),
                  widget.rowBuilder(filtered[i]),
                ],
              ]),
          ], spacing: BistreSpacing.s8),
        ),
      ),
    ]);
  }
}
