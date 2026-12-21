import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'context_breakdown_skills_section.dart';
import 'context_mcp_page.dart';

/// Whole percent, the same on the ring and in this panel (40 for 39.8). A share that is
/// not empty never reads 0, and one that is not full never reads 100.
String contextPercent(int tokens, int limit) {
  if (tokens <= 0 || limit <= 0) return '0';
  if (tokens >= limit) return '${(tokens * 100 / limit).round()}';
  final pct = (tokens * 100 / limit).round();
  if (pct < 1) return '<1';
  return '${pct > 99 ? 99 : pct}';
}

/// The context window breakdown (DESIGN §8): what fills the next request, row by row,
/// with each share of the window, the reserve kept free for shortening, and free space; then
/// what is not sent (MCP schemas loaded on demand). The MCP row opens a second page listing
/// each server's tools. Esc goes back a page, then closes. Core owns every number.
class ContextBreakdownPanel extends StatefulWidget {
  const ContextBreakdownPanel({
    super.key,
    required this.breakdown,
    required this.limitTokens,
    required this.sessionSpendMicros,
    required this.uploadedFilesCount,
    required this.onClose,
    this.onShorten,
    this.onOpenPrices,
    this.skillsState = const <EngineSkillStateEntry>[],
  });

  final EngineContextBreakdown breakdown;
  final int? limitTokens;
  final int sessionSpendMicros;
  final int uploadedFilesCount;
  final VoidCallback onClose;
  final VoidCallback? onShorten;
  final VoidCallback? onOpenPrices;
  final List<EngineSkillStateEntry> skillsState;

  @override
  State<ContextBreakdownPanel> createState() => _ContextBreakdownPanelState();
}

class _ContextBreakdownPanelState extends State<ContextBreakdownPanel> {
  bool _mcpPage = false;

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
    setState(() => _mcpPage = mcp);
    _focus.requestFocus();
  }

  String _tokensLabel(BistreLocalizationController l10n, int tokens) => l10n.t(
    L10nKey.chatContextTokens,
    <String, Object?>{'tokens': l10n.compactCount(tokens)},
  );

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

  Color _colorFor(BistreThemeData theme, String kind) => switch (kind) {
    'messages' => theme.inkSecondary,
    'built_in_tools' => theme.statusWarn,
    'mcp_tools' => theme.accentWax,
    'system_prompt' => theme.accentBrass,
    'project_instructions' => theme.inkPrimary,
    'workspace_instructions' || 'workspace_rules' => theme.inkMuted,
    'skills_index' => theme.accentBrass,
    'loaded_skills' => theme.statusOk,
    'saved_memory' => theme.accentWax,
    'attachments' => theme.accentWax,
    'draft' => theme.statusOk,
    _ => theme.inkMuted,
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
  Widget build(BuildContext context) {
    final reduce = BistreMotion.shouldReduceMotion(context);
    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKey,
      child: AnimatedSwitcher(
        duration: reduce ? Duration.zero : BistreMotion.arriving,
        child: _mcpPage
            ? KeyedSubtree(
                key: const ValueKey('mcp'),
                child: buildContextMcpPage(
                  context,
                  widget.breakdown,
                  () => _setPage(false),
                ),
              )
            : KeyedSubtree(key: const ValueKey('main'), child: _buildMain()),
      ),
    );
  }

  Widget _buildMain() {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final b = widget.breakdown;
    final limit = b.limitTokens ?? widget.limitTokens;
    final used = b.totalSent;
    final sent = b.categories.where((c) => c.sent && c.tokens > 0).toList();
    final notSent = b.categories.where((c) => !c.sent && c.tokens > 0).toList();
    final reserve = limit == null ? 0 : math.min(b.reserveTokens, limit);
    final free = limit == null ? 0 : math.max(0, limit - used - reserve);
    final hasDrill = b.mcp.isNotEmpty;
    final bar = [
      for (final c in sent) (c.tokens, _colorFor(theme, c.kind)),
      if (reserve > 0) (reserve, theme.inkMuted),
      if (free > 0) (free, theme.bgSurface),
    ];
    final barTotal = bar.fold<int>(0, (sum, r) => sum + r.$1);
    final noPct = l10n.t(L10nKey.chatContextNoPercent);
    String pct(int t) => limit == null || limit <= 0
        ? noPct
        : l10n.t(L10nKey.chatContextPercent, {
            'percent': contextPercent(t, limit),
          });
    _Row mk(
      String l,
      int t,
      Color d, {
      String? p,
      bool brd = false,
      VoidCallback? tap,
    }) => (
      l: l,
      t: _tokensLabel(l10n, t),
      p: p ?? pct(t),
      d: d,
      brd: brd,
      tap: tap,
    );
    final primary = [
      for (final c in sent)
        mk(
          l10n.t(_labelFor(c.kind), {'count': c.count ?? 0}),
          c.tokens,
          _colorFor(theme, c.kind),
          tap: c.kind == 'mcp_tools' && hasDrill ? () => _setPage(true) : null,
        ),
      if (reserve > 0)
        mk(l10n.t(L10nKey.chatContextCatReserve), reserve, theme.inkMuted),
      if (limit != null)
        mk(
          l10n.t(L10nKey.chatContextCatFree),
          free,
          theme.bgSurface,
          brd: true,
        ),
    ];
    final deferred = [
      for (final c in notSent)
        mk(
          l10n.t(_labelFor(c.kind), {'count': c.count ?? 0}),
          c.tokens,
          theme.inkMuted,
          p: noPct,
          tap: hasDrill ? () => _setPage(true) : null,
        ),
    ];
    final title = InkText(
      l10n.t(L10nKey.chatContextTitle),
      role: InkTextRole.labelStrong,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (limit != null && limit > 0)
          LabelControlLayout(
            gap: 8,
            stackGap: 2,
            minLabelWidth: 140,
            label: title,
            control: InkText(
              l10n.t(L10nKey.chatContextPercentUsed, {
                'percent': contextPercent(used, limit),
              }),
              role: InkTextRole.labelStrong,
              color: theme.accentBrass,
            ),
          )
        else
          title,
        const SizedBox(height: BistreSpacing.s8),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgSurface,
            borderRadius: BistreRadius.tiny,
            border: Border.all(color: theme.borderControl),
          ),
          child: ClipRRect(
            borderRadius: BistreRadius.tiny,
            child: SizedBox(
              height: 8,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final r in bar)
                    if (r.$1 > 0)
                      Expanded(
                        flex: math.max(1, r.$1 * 1000 ~/ barTotal),
                        child: ColoredBox(color: r.$2),
                      ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        InkText(
          l10n.joinMeta([
            limit == null
                ? _tokensLabel(l10n, used)
                : l10n.t(L10nKey.chatContextGaugeOfLimit, {
                    'used': l10n.compactCount(used),
                    'limit': l10n.compactCount(limit),
                  }),
            if (b.promptCacheHitPct case final hitPct?)
              l10n.t(L10nKey.chatContextPromptCacheHit, {'percent': hitPct}),
          ]),
          role: InkTextRole.captionMeta,
        ),
        const SizedBox(height: BistreSpacing.s8),
        LayoutBuilder(
          builder: (ctx, c) {
            final lo = _measureRows(
              ctx,
              theme,
              [...primary, ...deferred],
              c.maxWidth,
              hasDrill,
            );
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final r in primary)
                  _buildRow(theme, l10n, r, lo, hasDrill),
                if (deferred.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  const FolioDivider(),
                  const SizedBox(height: 6),
                  InkText(
                    l10n.t(L10nKey.chatContextNotSent),
                    role: InkTextRole.captionMeta,
                  ),
                  for (final r in deferred)
                    _buildRow(theme, l10n, r, lo, hasDrill),
                ],
              ],
            );
          },
        ),
        if (widget.skillsState.isNotEmpty)
          ContextNotSentSkillsSection(skillsState: widget.skillsState),
        if (widget.uploadedFilesCount > 0)
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 3),
            child: InkText(
              l10n.t(L10nKey.chatContextFiles, {
                'count': widget.uploadedFilesCount,
              }),
              role: InkTextRole.captionMeta,
            ),
          ),
        const SizedBox(height: BistreSpacing.s8),
        ..._buildFooter(l10n, b),
      ],
    );
  }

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
    );
    double w(String s, TextStyle st) =>
        measureSingleLineWidth(s, st, textDirection: dir, textScaler: scaler);
    var tokW = 56.0;
    var pctW = 42.0;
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
          : Align(
              alignment: AlignmentDirectional.centerEnd,
              child: BistreIcon(
                BistreUiIcon.chevronEnd,
                size: 11,
                color: theme.inkMuted,
              ),
            ),
    );
    Widget meta(String text, Color color, double minW) {
      final t = InkText(
        text,
        role: InkTextRole.captionMeta,
        color: color,
        textAlign: lo.stack ? TextAlign.start : TextAlign.end,
        maxLines: lo.stack ? null : 1,
        overflow: lo.stack ? null : TextOverflow.ellipsis,
      );
      return lo.stack
          ? t
          : ConstrainedBox(
              constraints: BoxConstraints(minWidth: minW),
              child: t,
            );
    }

    final tokW = meta(r.t, theme.inkMuted, lo.tokW);
    final pctW = meta(r.p, theme.inkSecondary, lo.pctW);
    final content = Padding(
      padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
      child: LabelControlLayout(
        gap: 6,
        stackGap: 2,
        forceStacked: lo.stack,
        label: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: r.d,
                borderRadius: BistreRadius.tiny,
                border: r.brd ? Border.all(color: theme.borderControl) : null,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(child: InkText(r.l, role: InkTextRole.bodyCompact)),
            if (lo.stack && hasDrill && r.tap != null) chevron,
          ],
        ),
        control: lo.stack
            ? Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: Wrap(spacing: 8, runSpacing: 2, children: [tokW, pctW]),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  tokW,
                  const SizedBox(width: 8),
                  pctW,
                  if (hasDrill) chevron,
                ],
              ),
      ),
    );
    final rowLabel = l10n.t(L10nKey.chatContextRowSemantics, {
      'label': r.l,
      'tokens': r.t,
      'percent': r.p,
    });
    return r.tap == null
        ? Semantics(
            container: true,
            excludeSemantics: true,
            label: rowLabel,
            child: content,
          )
        : BistreInteractive(
            onTap: r.tap,
            semanticsLabel: rowLabel,
            builder: (_, _, _) => ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 40),
              child: ExcludeSemantics(child: content),
            ),
          );
  }

  List<Widget> _buildFooter(
    BistreLocalizationController l10n,
    EngineContextBreakdown b,
  ) {
    Widget button(L10nKey key, VoidCallback cb) => EngravedButton(
      label: l10n.t(key),
      compact: true,
      onPressed: () {
        widget.onClose();
        cb();
      },
    );
    final showShorten =
        widget.onShorten != null && (b.countOf('messages') ?? 0) > 2;
    final estimate = InkText(
      l10n.joinMeta([
        if (widget.sessionSpendMicros > 0)
          l10n.t(L10nKey.chatContextSessionCost, {
            'cost': formatMicrosUsd(
              widget.sessionSpendMicros,
              showSubCent: true,
              isolateLtr: l10n.textDirection == TextDirection.rtl,
            ),
          }),
        l10n.t(L10nKey.chatContextEstimateHint),
      ]),
      role: InkTextRole.captionMeta,
    );
    final actions = [
      if (showShorten) button(L10nKey.chatCompactAction, widget.onShorten!),
      if (widget.onOpenPrices case final openPrices?)
        button(L10nKey.chatContextPrices, openPrices),
    ];
    if (!showShorten) {
      return [
        actions.isEmpty
            ? estimate
            : LabelControlLayout(
                gap: 8,
                label: estimate,
                control: actions.first,
              ),
      ];
    }
    return [
      estimate,
      const SizedBox(height: BistreSpacing.s8),
      Wrap(spacing: 8, runSpacing: 6, children: actions),
    ];
  }
}

typedef _Row = ({
  String l,
  String t,
  String p,
  Color d,
  bool brd,
  VoidCallback? tap,
});
typedef _RowLayout = ({bool stack, double tokW, double pctW});
