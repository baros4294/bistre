part of 'context_breakdown_popover.dart';

/// Pure row model for the context-window breakdown ledger.
typedef ContextBreakdownRow = ({
  String label,
  String tokensText,
  String percentText,
  Color swatch,
  bool borderedSwatch,
  int? barIndex,
  VoidCallback? onTap,
});

/// Measured tabular column layout for [ContextBreakdownLedger].
typedef ContextBreakdownRowLayout = ({bool stack, double tokW, double pctW});

/// Maps a core context category kind string to its localized label key.
L10nKey contextCategoryLabelKey(String kind) => switch (kind) {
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

/// Projects sent, free, and deferred context categories into ordered ledger rows.
({List<ContextBreakdownRow> primary, List<ContextBreakdownRow> deferred})
collectContextBreakdownRows(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<ContextGaugeSegment> sent,
  required List<EngineContextCategory> notSent,
  required int? limit,
  required int free,
  required bool hasDrill,
  required VoidCallback onOpenMcpDrilldown,
}) {
  final tr = l10n.t, noPct = tr(L10nKey.chatContextNoPercent);
  ContextBreakdownRow mk(
    String label,
    int tokens,
    Color swatch, {
    String? percentText,
    bool bordered = false,
    int? barIndex,
    VoidCallback? onTap,
  }) => (
    label: label,
    tokensText: tr(L10nKey.chatContextTokens, {
      'tokens': l10n.compactCount(tokens),
    }),
    percentText:
        percentText ??
        (limit == null || limit <= 0
            ? noPct
            : formatContextPercent(
                l10n,
                L10nKey.chatContextPercent,
                tokens,
                limit,
              )),
    swatch: swatch,
    borderedSwatch: bordered,
    barIndex: barIndex,
    onTap: onTap,
  );
  String categoryLabel(String kind, int? count) =>
      kind == 'messages' && (count == null || count <= 0)
      ? tr(L10nKey.chatContextCatMessagesPlain)
      : tr(contextCategoryLabelKey(kind), {'count': count ?? 0});

  var nextBarIdx = 0;
  return (
    primary: [
      for (final s in sent)
        mk(
          categoryLabel(s.kind, s.count),
          s.tokens,
          s.color,
          barIndex: nextBarIdx++,
          onTap: s.kind == 'mcp_tools' && hasDrill ? onOpenMcpDrilldown : null,
        ),
      if (limit != null)
        mk(
          tr(L10nKey.chatContextCatFree),
          free,
          theme.bgSurface,
          bordered: true,
          barIndex: free > 0 ? nextBarIdx++ : null,
        ),
    ],
    deferred: [
      for (final c in notSent)
        mk(
          tr(contextCategoryLabelKey(c.kind), {'count': c.count ?? 0}),
          c.tokens,
          theme.contextSegmentColor(c.kind),
          percentText: noPct,
          onTap:
              hasDrill &&
                  (c.kind == 'deferred_mcp_tools' || c.kind == 'mcp_tools')
              ? onOpenMcpDrilldown
              : null,
        ),
    ],
  );
}

/// Measures aligned tabular token and percentage columns and decides whether to stack rows.
ContextBreakdownRowLayout measureContextBreakdownRows(
  BuildContext context,
  BistreThemeData theme,
  List<ContextBreakdownRow> rows,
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
    tokW = math.max(tokW, w(r.tokensText, metaSt));
    pctW = math.max(pctW, w(r.percentText, metaSt));
  }
  final minLbl = 100.0 * textScaleOf(context);
  final meta = tokW + 8.0 + pctW + (hasDrill ? 15.0 : 0.0);
  final stack =
      maxWidth.isFinite &&
      rows.any(
        (r) => 22.0 + math.min(w(r.label, lblSt), minLbl) + meta > maxWidth,
      );
  return (stack: stack, tokW: tokW, pctW: pctW);
}

Widget _buildLedgerRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ContextBreakdownRow r,
  ContextBreakdownRowLayout lo,
  bool hasDrill,
  bool compact,
  int? hoveredBarIndex,
  ValueChanged<int?> onHoverBarIndex,
) {
  void setHover(bool hov) {
    final idx = r.barIndex;
    if (idx == null) return;
    if (hov) {
      onHoverBarIndex(idx);
    } else if (hoveredBarIndex == idx) {
      onHoverBarIndex(null);
    }
  }

  final chevron = SizedBox(
    width: 15,
    child: r.onTap == null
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

  final tokW = meta(r.tokensText, theme.inkMuted, lo.tokW);
  final pctW = meta(r.percentText, theme.inkSecondary, lo.pctW, ltr: true);
  final content = BistreSpacing.symV(compact ? 4 : 6).pad(
    LabelControlLayout(
      gap: 6,
      stackGap: 2,
      forceStacked: lo.stack,
      label: bistreRow(
        [
          DecoratedBox(
            decoration: BoxDecoration(
              color: r.swatch,
              borderRadius: BorderRadius.circular(2),
              border: r.borderedSwatch
                  ? Border.all(color: theme.borderControl)
                  : null,
            ),
            child: const SizedBox.square(dimension: 8),
          ),
          InkText.compact(r.label).exp,
          if (lo.stack && hasDrill && r.onTap != null) chevron,
        ],
        spacing: 8,
        max: true,
      ),
      control: lo.stack
          ? BistreSpacing.only(s: 16).pad(
              bistreWrap([tokW, pctW], spacing: 8, runSpacing: 2, center: true),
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
    'label': r.label,
    'tokens': r.tokensText,
    'percent': r.percentText,
  });
  if (r.onTap != null) {
    return BistreInteractive(
      onTap: r.onTap,
      onHoverChanged: setHover,
      semanticsLabel: rowLabel,
      builder: (_, hov, _) => bistrePanel(
        hov ? theme.hoverTint : null,
        radius: BistreRadius.control,
        child: content.constrain(minHeight: 40),
      ),
    );
  }
  final panel = bistrePanel(
    r.barIndex != null && hoveredBarIndex == r.barIndex
        ? theme.hoverTint
        : null,
    radius: BistreRadius.control,
    child: content,
  );
  return Semantics(
    container: true,
    excludeSemantics: true,
    label: rowLabel,
    child: r.barIndex == null
        ? panel
        : MouseRegion(
            opaque: false,
            onEnter: (_) => setHover(true),
            onExit: (_) => setHover(false),
            child: panel,
          ),
  );
}

/// Builds the hairline-separated typographic ledger for [ContextBreakdownPanel].
Widget buildContextBreakdownLedger(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<ContextBreakdownRow> primary,
  required List<ContextBreakdownRow> deferred,
  required bool hasDrill,
  bool compact = false,
  required int? hoveredBarIndex,
  required ValueChanged<int?> onHoverBarIndex,
}) => LayoutBuilder(
  builder: (ctx, c) {
    final lo = measureContextBreakdownRows(
      ctx,
      theme,
      [...primary, ...deferred],
      c.maxWidth,
      hasDrill,
    );
    List<Widget> rowsOf(List<ContextBreakdownRow> list) => [
      for (var i = 0; i < list.length; i++) ...[
        if (i > 0) const FolioDivider(),
        _buildLedgerRow(
          theme,
          l10n,
          list[i],
          lo,
          hasDrill,
          compact,
          hoveredBarIndex,
          onHoverBarIndex,
        ),
      ],
    ];
    return bistreColumn([
      ...rowsOf(primary),
      if (deferred.isNotEmpty) ...[
        const FolioDivider(),
        BistreSpacing.only(t: compact ? 6 : 10, b: compact ? 2 : 4).pad(
          InkText(
            l10n.t(L10nKey.chatContextNotSent),
            role: InkTextRole.sectionEyebrow,
            color: theme.inkMuted,
            isHeader: true,
          ),
        ),
        ...rowsOf(deferred),
      ],
    ]);
  },
);
