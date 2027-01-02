import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'context_breakdown_skills_section.dart';
import 'context_budget_bar.dart';
import 'context_gauge_ring.dart';
import 'context_mcp_page.dart';

export '../../../design/layout/formatters.dart' show contextPercent;

part 'context_breakdown_ledger.dart';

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
    this.reduceMotionOverride = false,
    this.keepRecentTurns = 4,
    this.onShorten,
    this.onOpenPrices,
    this.skillsState = const <EngineSkillStateEntry>[],
    this.onToggleMcpTool,
    this.onToggleSkill,
  });

  final EngineContextBreakdown breakdown;
  final int? limitTokens;
  final int sessionSpendMicros, uploadedFilesCount, keepRecentTurns;
  final bool overLimit, reduceMotionOverride;
  final VoidCallback onClose;
  final FutureOr<void> Function()? onShorten;
  final VoidCallback? onOpenPrices;
  final List<EngineSkillStateEntry> skillsState;
  final ContextMcpToolToggle? onToggleMcpTool;
  final ContextSkillToggle? onToggleSkill;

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
    child: FolioSurfaceDeck.indexed(
      index: _mcpPage ? 1 : 0,
      itemCount: 2,
      keepAlive: false,
      slidePixels: 8.0,
      reduceMotionOverride: widget.reduceMotionOverride,
      itemBuilder: (_, i) => i == 1
          ? ContextMcpPage(
              breakdown: widget.breakdown,
              onBack: () => _setPage(false),
              onToggleTool: widget.onToggleMcpTool,
            )
          : _buildMain(),
    ),
  );

  Widget _buildMain() {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final b = widget.breakdown, limit = b.limitTokens ?? widget.limitTokens;
    final used = b.totalSent;
    final fraction = widget.overLimit
        ? 1.0
        : (limit == null || limit <= 0 ? 0.0 : (used / limit).clamp(0.0, 1.0));
    final level = contextFillLevelFor(fraction, overLimit: widget.overLimit);
    final sent = contextSentSegments(theme, b);
    final free = limit == null ? 0 : math.max(0, limit - used);
    final trackColor = theme.reducedEffects
        ? theme.borderControl
        : theme.contextRingTrack;
    final rows = collectContextBreakdownRows(
      theme,
      l10n,
      sent: sent,
      notSent: b.categories.where((c) => !c.sent && c.tokens > 0).toList(),
      limit: limit,
      free: free,
      hasDrill: b.mcp.isNotEmpty,
      onOpenMcpDrilldown: () => _setPage(true),
    );
    final footer = _buildFooter(theme, l10n, b, level);
    final compactScale = textScaleOf(context) >= 1.5;
    final gap = compactScale ? 4.0 : BistreSpacing.s8;

    final middleBody = bistreColumn([
      buildContextBreakdownLedger(
        theme,
        l10n,
        primary: rows.primary,
        deferred: rows.deferred,
        hasDrill: b.mcp.isNotEmpty,
        compact: compactScale,
        hoveredBarIndex: _hoveredBarIndex,
        onHoverBarIndex: _setHoveredBar,
      ),
      if (widget.skillsState.isNotEmpty)
        ContextNotSentSkillsSection(
          skillsState: widget.skillsState,
          onToggleSkill: widget.onToggleSkill,
          reduceMotionOverride: widget.reduceMotionOverride,
        ),
      if (widget.uploadedFilesCount > 0) ...[
        const FolioDivider(),
        BistreSpacing.symV(compactScale ? 4 : 6).pad(
          InkText.caption(
            l10n.t(L10nKey.chatContextFiles, {
              'count': widget.uploadedFilesCount,
            }),
            color: theme.inkSecondary,
            tabularFigures: true,
          ),
        ),
      ],
    ]);

    return LayoutBuilder(
      builder: (_, constraints) {
        final scrollableMiddle = constraints.hasBoundedHeight
            ? Flexible(
                child: ScrollEdgeFade.singleChild(
                  fadeColor: theme.bgElevated,
                  child: middleBody,
                ),
              )
            : middleBody;
        return bistreColumn([
          _buildHeader(theme, l10n, used, limit, level),
          SizedBox(height: gap),
          ContextBudgetMeter(
            segments: [
              for (final s in sent) (tokens: s.tokens, color: s.color),
              if (free > 0) (tokens: free, color: const Color(0x00000000)),
            ],
            trackColor: trackColor,
            highContrast: theme.reducedEffects,
            reduceMotionOverride: widget.reduceMotionOverride,
            highlightedIndex: _hoveredBarIndex,
          ),
          SizedBox(height: compactScale ? 4 : 6),
          _buildTelemetrySubrow(theme, l10n, used, limit, b),
          SizedBox(height: gap),
          const FolioDivider(),
          scrollableMiddle,
          if (footer.isNotEmpty) ...[
            const FolioDivider(),
            SizedBox(height: gap),
            ...footer,
          ],
        ]);
      },
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int used,
    int? limit,
    ContextFillLevel level,
  ) {
    final title = BistrePanelHeader(title: l10n.t(L10nKey.chatContextTitle));
    if (limit == null || limit <= 0) return title;
    return LabelControlLayout(
      gap: 8,
      stackGap: 2,
      minLabelWidth: 140,
      label: title,
      control: InkText(
        formatContextPercent(l10n, L10nKey.chatContextPercentUsed, used, limit),
        role: InkTextRole.labelStrong,
        color: switch (level) {
          ContextFillLevel.critical => theme.statusErr,
          ContextFillLevel.caution => theme.statusWarn,
          ContextFillLevel.calm => theme.accentBrass,
        },
        tabularFigures: true,
      ),
    );
  }

  Widget _buildTelemetrySubrow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int used,
    int? limit,
    EngineContextBreakdown b,
  ) {
    final usage = InkText.caption(
      limit == null
          ? l10n.t(L10nKey.chatContextTokens, {
              'tokens': l10n.compactCount(used),
            })
          : l10n.t(L10nKey.chatContextGaugeOfLimit, {
              'used': l10n.compactCount(used),
              'limit': l10n.compactCount(limit),
            }),
      color: theme.inkSecondary,
      tabularFigures: true,
    );
    final hitPct = b.promptCacheHitPct;
    if (hitPct == null) return usage;
    final cacheText = isolateRtlPercent(
      l10n,
      l10n
          .t(L10nKey.chatContextPromptCacheHit, {'percent': hitPct})
          .replaceAll(RegExp(r'\s+(?=\d)'), '\u00A0'),
      '$hitPct',
    );
    final cacheBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.surfaceWash(
            theme.statusOk,
            darkAlpha: 0.16,
            lightAlpha: 0.10,
            blendOver: theme.bgElevated,
          );
    final cacheInk = BistreAccentOption.readableInk(
      theme.statusOk,
      <Color>[cacheBg, theme.bgElevated],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return LabelControlLayout(
      gap: 12,
      stackGap: 4,
      minLabelWidth: 140,
      label: usage,
      control: folioTonePill(
        theme,
        tone: theme.statusOk,
        padding: BistreSpacing.xy(8, 2),
        child: bistreRow([
          bistreDot(cacheInk, 5),
          InkText.caption(
            cacheText,
            color: cacheInk,
            fontWeight: FontWeight.w500,
            tabularFigures: true,
          ),
        ], spacing: 5),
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
        widget.onShorten != null &&
        (b.countOf('messages') ?? 0) > widget.keepRecentTurns * 2;
    final costItems = [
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
    void runAfterClose(FutureOr<void> Function() fn) {
      widget.onClose();
      unawaited(Future<void>.sync(fn));
    }

    final actions = [
      if (showShorten)
        EngravedButton(
          label: l10n.t(L10nKey.chatCompactAction),
          compact: true,
          primary: isHighFill,
          tonal: !isHighFill,
          onPressed: () => runAfterClose(widget.onShorten!),
        ),
      if (widget.onOpenPrices case final openPrices?)
        EngravedButton(
          label: l10n.t(L10nKey.chatContextPrices),
          compact: true,
          quiet: true,
          onPressed: () => runAfterClose(openPrices),
        ),
    ];
    if (costWidget == null && actions.isEmpty) return const [];
    final footerContent =
        !showShorten && costWidget != null && actions.length == 1
        ? LabelControlLayout(
            gap: BistreSpacing.s12,
            label: costWidget,
            control: actions.first,
          )
        : bistreColumn([
            ?costWidget,
            if (costWidget != null && actions.isNotEmpty)
              const SizedBox(height: BistreSpacing.s8),
            if (actions.isNotEmpty)
              bistreWrap(actions, spacing: 8, runSpacing: 6, center: true),
          ]);
    return [
      FolioCarvedWell(
        radius: BistreRadius.control,
        fill: folioRecessedFill(theme, host: theme.bgElevated),
        borderColor: folioBorderColor(theme),
        depth: 0.65,
        child: BistreSpacing.xy(10, 8).pad(footerContent),
      ),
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
