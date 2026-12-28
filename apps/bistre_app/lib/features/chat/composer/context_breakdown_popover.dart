import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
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

/// Editorial context-window and cost breakdown inspector (`docs/UI_DESIGN.md`).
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

  /// Holds focus inside the popover so Esc reaches this panel first (back a page, then the
  /// overlay closes).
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
    if (_hoveredBarIndex != index) {
      setState(() => _hoveredBarIndex = index);
    }
  }

  String _tokensLabel(BistreLocalizationController l10n, int tokens) =>
      l10n.t(L10nKey.chatContextTokens, {'tokens': l10n.compactCount(tokens)});

  L10nKey _labelFor(String kind) => switch (kind) {
    'messages' => L10nKey.chatContextCatMessages,
    'built_in_tools' => L10nKey.chatContextCatBuiltInTools,
    'mcp_tools' => L10nKey.chatContextCatMcpTools,
    'system_prompt' => L10nKey.chatContextCatSystemPrompt,
    'project_instructions' => L10nKey.chatContextCatProjectInstructions,
    'workspace_instructions' => L10nKey.chatContextCatWorkspaceInstructions,
    'workspace_rules' => L10nKey.chatContextCatWorkspaceRules,
    'skills_index' => L10nKey.chatContextCatSkillsIndex,
    'loaded_skills' => L10nKey.chatContextCatLoadedSkills,
    'saved_memory' => L10nKey.chatContextCatSavedMemory,
    'attachments' => L10nKey.chatContextCatAttachments,
    'draft' => L10nKey.chatContextCatDraft,
    'deferred_mcp_tools' => L10nKey.chatContextCatDeferredMcpTools,
    _ => L10nKey.chatContextCatOther,
  };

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
    final bar = <ContextBudgetSegment>[
      for (final s in sent) (tokens: s.tokens, color: s.color),
      if (reserve > 0) (tokens: reserve, color: reserveColor),
      if (free > 0)
        (
          tokens: free,
          color: theme.reducedEffects
              ? theme.borderControl.withValues(alpha: 0.35)
              : theme.contextRingTrack.withValues(alpha: 0.42),
        ),
    ];
    final rows = _collectRows(
      theme,
      l10n,
      sent: sent,
      notSent: notSent,
      limit: limit,
      reserve: reserve,
      free: free,
      reserveColor: reserveColor,
      hasDrill: hasDrill,
    );
    final footer = _buildFooter(theme, l10n, b, level);

    return bistreColumn([
      _buildHeader(theme, l10n, used: used, limit: limit, level: level),
      const SizedBox(height: BistreSpacing.s8),
      _buildHairlineMeter(theme, bar),
      const SizedBox(height: 6),
      _buildTelemetrySubrow(theme, l10n, used: used, limit: limit, b: b),
      const SizedBox(height: BistreSpacing.s8),
      const FolioDivider(),
      _buildLedger(theme, l10n, rows.primary, rows.deferred, hasDrill),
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

  /// Flush 3 px borderless segmented hairline meter with 60 fps VSYNC interpolation.
  Widget _buildHairlineMeter(
    BistreThemeData theme,
    List<ContextBudgetSegment> bar,
  ) => ContextBudgetMeter(
    segments: bar,
    trackColor: theme.reducedEffects
        ? theme.borderControl.withValues(alpha: 0.35)
        : theme.contextRingTrack.withValues(alpha: 0.42),
    highContrast: theme.reducedEffects,
    highlightedIndex: _hoveredBarIndex,
  );

  Widget _buildTelemetrySubrow(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int used,
    required int? limit,
    required EngineContextBreakdown b,
  }) {
    final usageText = limit == null
        ? _tokensLabel(l10n, used)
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

  ({List<_Row> primary, List<_Row> deferred}) _collectRows(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required List<ContextGaugeSegment> sent,
    required List<EngineContextCategory> notSent,
    required int? limit,
    required int reserve,
    required int free,
    required Color reserveColor,
    required bool hasDrill,
  }) {
    final noPct = l10n.t(L10nKey.chatContextNoPercent);
    String pct(int t) => limit == null || limit <= 0
        ? noPct
        : formatContextPercent(l10n, L10nKey.chatContextPercent, t, limit);
    _Row mk(
      String l,
      int t,
      Color d, {
      String? p,
      bool brd = false,
      int? barIndex,
      VoidCallback? tap,
    }) => (
      l: l,
      t: _tokensLabel(l10n, t),
      p: p ?? pct(t),
      d: d,
      brd: brd,
      barIndex: barIndex,
      tap: tap,
    );
    final tr = l10n.t;
    var nextBarIdx = 0;
    final primary = <_Row>[
      for (final s in sent)
        mk(
          tr(_labelFor(s.kind), {'count': s.count ?? 0}),
          s.tokens,
          s.color,
          barIndex: nextBarIdx++,
          tap: s.kind == 'mcp_tools' && hasDrill ? () => _setPage(true) : null,
        ),
      if (reserve > 0)
        mk(
          tr(L10nKey.chatContextCatReserve),
          reserve,
          reserveColor,
          barIndex: nextBarIdx++,
        ),
      if (limit != null)
        mk(
          tr(L10nKey.chatContextCatFree),
          free,
          theme.bgSurface,
          brd: true,
          barIndex: free > 0 ? nextBarIdx++ : null,
        ),
    ];
    return (
      primary: primary,
      deferred: [
        for (final c in notSent)
          mk(
            tr(_labelFor(c.kind), {'count': c.count ?? 0}),
            c.tokens,
            theme.contextSegmentColor(c.kind),
            p: noPct,
            tap: hasDrill ? () => _setPage(true) : null,
          ),
      ],
    );
  }

  Widget _buildLedger(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<_Row> primary,
    List<_Row> deferred,
    bool hasDrill,
  ) => LayoutBuilder(
    builder: (ctx, c) {
      final lo = _measureRows(
        ctx,
        theme,
        [...primary, ...deferred],
        c.maxWidth,
        hasDrill,
      );
      return bistreColumn([
        for (var i = 0; i < primary.length; i++) ...[
          if (i > 0) const FolioDivider(),
          _buildRow(theme, l10n, primary[i], lo, hasDrill),
        ],
        if (deferred.isNotEmpty) ...[
          const FolioDivider(),
          BistreSpacing.only(t: 10, b: 4).pad(
            InkText(
              l10n.t(L10nKey.chatContextNotSent),
              role: InkTextRole.sectionEyebrow,
              color: theme.inkMuted,
              isHeader: true,
            ),
          ),
          for (var i = 0; i < deferred.length; i++) ...[
            if (i > 0) const FolioDivider(),
            _buildRow(theme, l10n, deferred[i], lo, hasDrill),
          ],
        ],
      ]);
    },
  );

  _RowLayout _measureRows(
    BuildContext context,
    BistreThemeData theme,
    List<_Row> rows,
    double maxWidth,
    bool hasDrill,
  ) {
    final dir = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final lblSt = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
    );
    final metaSt = BistreTypography.captionMeta(
      theme.inkSecondary,
      config: theme.typography,
      tabularFigures: true,
    );
    double w(String s, TextStyle st) =>
        measureSingleLineWidth(s, st, textDirection: dir, textScaler: scaler);
    var tokW = 56.0, pctW = 42.0;
    for (final r in rows) {
      tokW = math.max(tokW, w(r.t, metaSt));
      pctW = math.max(pctW, w(r.p, metaSt));
    }
    final minLbl = 100.0 * textScaleOf(context);
    final meta = tokW + 8.0 + pctW + (hasDrill ? 15.0 : 0.0);
    final stack =
        maxWidth.isFinite &&
        rows.any(
          (r) => 22.0 + math.min(w(r.l, lblSt), minLbl) + meta > maxWidth,
        );
    return (stack: stack, tokW: tokW, pctW: pctW);
  }

  Widget _buildRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    _Row r,
    _RowLayout lo,
    bool hasDrill,
  ) {
    final chevron = SizedBox(
      width: 15,
      child: r.tap == null
          ? null
          : BistreUiIcon.chevronEnd
                .glyph(11, theme.inkMuted)
                .align(AlignmentDirectional.centerEnd),
    );
    Widget meta(String text, Color color, double minW, {bool ltr = false}) {
      final t = InkText.caption(
        text,
        color: color,
        textAlign: lo.stack ? TextAlign.start : TextAlign.end,
        singleLine: !lo.stack,
        tabularFigures: true,
        textDirection: ltr ? TextDirection.ltr : null,
      );
      return lo.stack ? t : t.constrain(minWidth: minW);
    }

    final tokW = meta(r.t, theme.inkMuted, lo.tokW);
    final pctW = meta(r.p, theme.inkSecondary, lo.pctW, ltr: true);
    final swatch = DecoratedBox(
      decoration: BoxDecoration(
        color: r.d,
        borderRadius: BorderRadius.circular(2),
        border: r.brd ? Border.all(color: theme.borderControl) : null,
      ),
      child: const SizedBox.square(dimension: 8),
    );
    final isHighlighted = r.barIndex != null && _hoveredBarIndex == r.barIndex;
    final rubricColor = theme.reducedEffects
        ? theme.borderControl
        : (r.brd ? theme.inkMuted : r.d);
    final content = BistreSpacing.symV(6).pad(
      LabelControlLayout(
        gap: 6,
        stackGap: 2,
        forceStacked: lo.stack,
        label: bistreRow([
          swatch,
          const SizedBox(width: 8),
          InkText.compact(r.l).exp,
          if (lo.stack && hasDrill && r.tap != null) chevron,
        ], max: true),
        control: lo.stack
            ? BistreSpacing.only(s: 16).pad(
                bistreWrap(
                  [tokW, pctW],
                  spacing: 8,
                  runSpacing: 2,
                  center: true,
                ),
              )
            : bistreRow([
                tokW,
                const SizedBox(width: 8),
                pctW,
                if (hasDrill) chevron,
              ]),
      ),
    );
    final rowLabel = l10n.t(L10nKey.chatContextRowSemantics, {
      'label': r.l,
      'tokens': r.t,
      'percent': r.p,
    });
    if (r.tap == null) {
      Widget staticRow = Stack(
        children: [
          bistrePanel(
            isHighlighted ? theme.hoverTint : null,
            radius: BistreRadius.tiny,
            child: content,
          ),
          if (isHighlighted)
            PositionedDirectional(
              start: 0,
              top: 5,
              bottom: 5,
              width: 2,
              child: ColoredBox(color: rubricColor),
            ),
        ],
      );
      if (r.barIndex case final barIdx?) {
        staticRow = MouseRegion(
          opaque: false,
          onEnter: (_) => _setHoveredBar(barIdx),
          onExit: (_) {
            if (_hoveredBarIndex == barIdx) _setHoveredBar(null);
          },
          child: staticRow,
        );
      }
      return Semantics(
        container: true,
        excludeSemantics: true,
        label: rowLabel,
        child: staticRow,
      );
    }
    return BistreInteractive(
      onTap: r.tap,
      onHoverChanged: (hovered) {
        if (r.barIndex case final barIdx?) {
          if (hovered) {
            _setHoveredBar(barIdx);
          } else if (_hoveredBarIndex == barIdx) {
            _setHoveredBar(null);
          }
        }
      },
      semanticsLabel: rowLabel,
      builder: (_, hovered, _) => Stack(
        children: [
          bistrePanel(
            hovered ? theme.hoverTint : null,
            radius: BistreRadius.tiny,
            child: content.constrain(minHeight: 40),
          ),
          if (hovered)
            PositionedDirectional(
              start: 0,
              top: 6,
              bottom: 6,
              width: 2,
              child: ColoredBox(color: rubricColor),
            ),
        ],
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

typedef _Row = ({
  String l,
  String t,
  String p,
  Color d,
  bool brd,
  int? barIndex,
  VoidCallback? tap,
});
typedef _RowLayout = ({bool stack, double tokW, double pctW});
