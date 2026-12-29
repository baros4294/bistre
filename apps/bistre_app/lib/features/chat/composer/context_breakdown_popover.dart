import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'context_breakdown_ledger.dart';
import 'context_breakdown_skills_section.dart';
import 'context_budget_bar.dart';
import 'context_gauge_ring.dart';
import 'context_mcp_page.dart';

export '../../../design/layout/formatters.dart' show contextPercent;

/// Context-window and cost breakdown inspector (`docs/UI_DESIGN.md`).
///
/// Renders a flush 3 px borderless segmented hairline meter, hairline-separated typographic
/// ledger rows with right-aligned `tabularFigures` numerals, optional deferred MCP and
/// not-sent skill sections, and a quiet cost & compaction footer. Esc steps back from the
/// MCP drill-down page before closing the popover. Core owns every number.
class ContextBreakdownPanel extends StatefulWidget {
  const ContextBreakdownPanel({
    super.key,
    required this.breakdown,
    required this.limitTokens,
    required this.sessionSpendMicros,
    required this.uploadedFilesCount,
    required this.onClose,
    this.overLimit = false,
    this.onShorten,
    this.onOpenPrices,
    this.skillsState = const <EngineSkillStateEntry>[],
    this.onToggleMcpTool,
  });

  final EngineContextBreakdown breakdown;
  final int? limitTokens;
  final int sessionSpendMicros, uploadedFilesCount;
  final bool overLimit;
  final VoidCallback onClose;
  final VoidCallback? onShorten, onOpenPrices;
  final List<EngineSkillStateEntry> skillsState;
  final ContextMcpToolToggle? onToggleMcpTool;

  @override
  State<ContextBreakdownPanel> createState() => _ContextBreakdownPanelState();
}

class _ContextBreakdownPanelState extends State<ContextBreakdownPanel> {
  bool _mcpPage = false;
  int? _hoveredBarIndex;
  final FocusNode _focus = FocusNode(debugLabel: 'context-breakdown');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _setPage(bool mcp) {
    setState(() {
      _mcpPage = mcp;
      _hoveredBarIndex = null;
    });
    _focus.requestFocus();
  }

  void _setHoveredBar(int? index) {
    if (_hoveredBarIndex != index) setState(() => _hoveredBarIndex = index);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        _mcpPage) {
      _setPage(false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focus,
    onKeyEvent: _onKey,
    child: FolioSwitchTransition(
      transitionKey: _mcpPage,
      beginOffset: _mcpPage ? const Offset(0.06, 0) : const Offset(-0.06, 0),
      beginOpacity: 1.0,
      child: _mcpPage
          ? buildContextMcpPage(
              context,
              widget.breakdown,
              () => _setPage(false),
              onToggleTool: widget.onToggleMcpTool,
            )
          : _buildMain(),
    ),
  );

  Widget _buildMain() {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final b = widget.breakdown;
    final limit = b.limitTokens ?? widget.limitTokens;
    final used = b.totalSent;
    final fraction = widget.overLimit
        ? 1.0
        : (limit == null || limit <= 0)
        ? 0.0
        : (used / limit).clamp(0.0, 1.0);
    final level = contextFillLevelFor(fraction, overLimit: widget.overLimit);
    final sent = contextSentSegments(theme, b);
    final notSent = b.categories.where((c) => !c.sent && c.tokens > 0).toList();
    final reserve = limit == null ? 0 : math.min(b.reserveTokens, limit);
    final free = limit == null ? 0 : math.max(0, limit - used - reserve);
    final reserveColor = theme.contextSegmentColor('reserve');
    final hasDrill = b.mcp.isNotEmpty;
    final trackColor = theme.reducedEffects
        ? theme.borderControl
        : theme.contextRingTrack;
    final bar = <ContextBudgetSegment>[
      for (final s in sent) (tokens: s.tokens, color: s.color),
      if (reserve > 0) (tokens: reserve, color: reserveColor),
      if (free > 0) (tokens: free, color: trackColor),
    ];
    final rows = collectContextBreakdownRows(
      theme,
      l10n,
      sent: sent,
      notSent: notSent,
      limit: limit,
      reserve: reserve,
      free: free,
      reserveColor: reserveColor,
      hasDrill: hasDrill,
      onOpenMcpDrilldown: () => _setPage(true),
    );
    final footer = _buildFooter(theme, l10n, b, level);

    return bistreColumn([
      _buildHeader(theme, l10n, used: used, limit: limit, level: level),
      const SizedBox(height: BistreSpacing.s8),
      ContextBudgetMeter(
        segments: bar,
        trackColor: trackColor,
        highContrast: theme.reducedEffects,
        highlightedIndex: _hoveredBarIndex,
      ),
      const SizedBox(height: 6),
      _buildTelemetrySubrow(theme, l10n, used: used, limit: limit, b: b),
      const SizedBox(height: BistreSpacing.s8),
      const FolioDivider(),
      buildContextBreakdownLedger(
        theme,
        l10n,
        primary: rows.primary,
        deferred: rows.deferred,
        hasDrill: hasDrill,
        hoveredBarIndex: _hoveredBarIndex,
        onHoverBarIndex: _setHoveredBar,
      ),
      if (widget.skillsState.isNotEmpty)
        buildContextNotSentSkillsSection(context, widget.skillsState),
      if (widget.uploadedFilesCount > 0) ...[
        const FolioDivider(),
        BistreSpacing.symV(6).pad(
          InkText.caption(
            l10n.t(L10nKey.chatContextFiles, {
              'count': widget.uploadedFilesCount,
            }),
            color: theme.inkSecondary,
            tabularFigures: true,
          ),
        ),
      ],
      if (footer.isNotEmpty) ...[
        const FolioDivider(),
        const SizedBox(height: BistreSpacing.s8),
        ...footer,
      ],
    ]);
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int used,
    required int? limit,
    required ContextFillLevel level,
  }) {
    final title = BistrePanelHeader(title: l10n.t(L10nKey.chatContextTitle));
    if (limit == null || limit <= 0) return title;
    final pctColor = switch (level) {
      ContextFillLevel.critical => theme.statusErr,
      ContextFillLevel.caution => theme.statusWarn,
      ContextFillLevel.calm => theme.accentBrass,
    };
    return LabelControlLayout(
      gap: 8,
      stackGap: 2,
      minLabelWidth: 140,
      label: title,
      control: InkText(
        formatContextPercent(l10n, L10nKey.chatContextPercentUsed, used, limit),
        role: InkTextRole.labelStrong,
        color: pctColor,
        tabularFigures: true,
      ),
    );
  }

  Widget _buildTelemetrySubrow(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int used,
    required int? limit,
    required EngineContextBreakdown b,
  }) {
    final usageText = limit == null
        ? l10n.t(L10nKey.chatContextTokens, {'tokens': l10n.compactCount(used)})
        : l10n.t(L10nKey.chatContextGaugeOfLimit, {
            'used': l10n.compactCount(used),
            'limit': l10n.compactCount(limit),
          });
    final hitPct = b.promptCacheHitPct;
    if (hitPct == null) {
      return InkText.caption(
        usageText,
        color: theme.inkSecondary,
        tabularFigures: true,
      );
    }
    final cacheText = isolateRtlPercent(
      l10n,
      l10n
          .t(L10nKey.chatContextPromptCacheHit, {'percent': hitPct})
          .replaceAll(RegExp(r'\s+(?=\d)'), '\u00A0'),
      '$hitPct',
    );
    return LabelControlLayout(
      gap: 8,
      stackGap: 2,
      minLabelWidth: 120,
      label: InkText.caption(
        usageText,
        color: theme.inkSecondary,
        tabularFigures: true,
      ),
      control: InkText.caption(
        cacheText,
        color: theme.statusOk,
        tabularFigures: true,
      ),
    );
  }

  List<Widget> _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineContextBreakdown b,
    ContextFillLevel level,
  ) {
    final isHighFill = level != ContextFillLevel.calm;
    final showShorten =
        widget.onShorten != null && (b.countOf('messages') ?? 0) > 2;
    final costItems = <String>[
      if (b.estimatedRequestCostMicros case final est?)
        l10n.t(L10nKey.chatContextEstRequestCost, {
          'cost': formatLocalizedUsd(l10n, est),
        }),
      if (widget.sessionSpendMicros > 0)
        l10n.t(L10nKey.chatContextSessionCost, {
          'cost': formatLocalizedUsd(l10n, widget.sessionSpendMicros),
        }),
    ];
    final costWidget = costItems.isEmpty
        ? null
        : InkText.caption(
            l10n.joinMeta(costItems),
            color: theme.inkSecondary,
            tabularFigures: true,
          );
    final actions = <Widget>[
      if (showShorten)
        EngravedButton(
          label: l10n.t(L10nKey.chatCompactAction),
          compact: true,
          primary: isHighFill,
          tonal: !isHighFill,
          onPressed: () {
            widget.onClose();
            widget.onShorten!();
          },
        ),
      if (widget.onOpenPrices case final openPrices?)
        EngravedButton(
          label: l10n.t(L10nKey.chatContextPrices),
          compact: true,
          quiet: true,
          onPressed: () {
            widget.onClose();
            openPrices();
          },
        ),
    ];
    if (costWidget == null && actions.isEmpty) return const <Widget>[];
    if (!showShorten && costWidget != null && actions.length == 1) {
      return [
        LabelControlLayout(
          gap: BistreSpacing.s12,
          label: costWidget,
          control: actions.first,
        ),
      ];
    }
    return [
      if (costWidget != null) costWidget,
      if (costWidget != null && actions.isNotEmpty)
        const SizedBox(height: BistreSpacing.s8),
      if (actions.isNotEmpty)
        bistreWrap(actions, spacing: 8, runSpacing: 6, center: true),
    ];
  }
}

/// Canonical segment entry shared by [ContextGaugeRing] and [ContextBreakdownPanel].
typedef ContextGaugeSegment = ({
  String kind,
  int tokens,
  int? count,
  Color color,
});

/// Builds ordered sent segments with canonical colors from [BistreThemeData.contextSegmentColor].
List<ContextGaugeSegment> contextSentSegments(
  BistreThemeData theme,
  EngineContextBreakdown b,
) => [
  for (final c in b.categories)
    if (c.sent && c.tokens > 0)
      (
        kind: c.kind,
        tokens: c.tokens,
        count: c.count,
        color: theme.contextSegmentColor(c.kind),
      ),
];
