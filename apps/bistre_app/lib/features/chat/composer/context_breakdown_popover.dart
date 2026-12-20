import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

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
  });

  final EngineContextBreakdown breakdown;
  final int? limitTokens;
  final int sessionSpendMicros;
  final int uploadedFilesCount;
  final VoidCallback onClose;
  final VoidCallback? onShorten;
  final VoidCallback? onOpenPrices;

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
    'workspace_instructions' => theme.inkMuted,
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
            ? KeyedSubtree(key: const ValueKey('mcp'), child: _buildMcpPage())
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
    final reserveColor = theme.inkMuted;
    final hasDrill = b.mcp.isNotEmpty;
    final bar = <(int, Color)>[
      for (final c in sent) (c.tokens, _colorFor(theme, c.kind)),
      if (reserve > 0) (reserve, reserveColor),
      if (free > 0) (free, theme.bgSurface),
    ];
    final barTotal = bar.fold<int>(0, (sum, r) => sum + r.$1);
    String pct(int tokens) => limit == null || limit <= 0
        ? l10n.t(L10nKey.chatContextNoPercent)
        : l10n.t(L10nKey.chatContextPercent, <String, Object?>{
            'percent': contextPercent(tokens, limit),
          });

    Widget row(
      String label,
      int tokens,
      Color dot, {
      String? percent,
      bool borderedDot = false,
      VoidCallback? onTap,
    }) {
      final pctText = percent ?? pct(tokens);
      final tokensText = _tokensLabel(l10n, tokens);
      final content = Padding(
        padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 8,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: dot,
                  borderRadius: BistreRadius.tiny,
                  border: borderedDot
                      ? Border.all(color: theme.borderControl)
                      : null,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(child: InkText(label, role: InkTextRole.bodyCompact)),
            const SizedBox(width: 6),
            _metaCell(tokensText, theme.inkMuted, minWidth: 56),
            const SizedBox(width: 8),
            _metaCell(pctText, theme.inkSecondary, minWidth: 42),
            if (hasDrill)
              SizedBox(
                width: 15,
                child: onTap == null
                    ? null
                    : Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: BistreIcon(
                          BistreUiIcon.chevronEnd,
                          size: 11,
                          color: theme.inkMuted,
                        ),
                      ),
              ),
          ],
        ),
      );
      return Semantics(
        container: true,
        excludeSemantics: true,
        label: l10n.t(L10nKey.chatContextRowSemantics, {
          'label': label,
          'tokens': tokensText,
          'percent': pctText,
        }),
        button: onTap != null,
        child: onTap == null
            ? content
            : BistreInteractive(
                onTap: onTap,
                builder: (_, _, _) => ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: content,
                ),
              ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: InkText(
                l10n.t(L10nKey.chatContextTitle),
                role: InkTextRole.labelStrong,
              ),
            ),
            if (limit != null && limit > 0)
              InkText(
                l10n.t(L10nKey.chatContextPercentUsed, <String, Object?>{
                  'percent': contextPercent(used, limit),
                }),
                role: InkTextRole.labelStrong,
                color: theme.accentBrass,
              ),
          ],
        ),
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
                    if (r.$1 > 0 && barTotal > 0)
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
          limit == null
              ? l10n.t(L10nKey.chatContextTokens, <String, Object?>{
                  'tokens': l10n.compactCount(used),
                })
              : l10n.t(L10nKey.chatContextGaugeOfLimit, <String, Object?>{
                  'used': l10n.compactCount(used),
                  'limit': l10n.compactCount(limit),
                }),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
        const SizedBox(height: BistreSpacing.s8),
        for (final c in sent)
          row(
            l10n.t(_labelFor(c.kind), <String, Object?>{'count': c.count ?? 0}),
            c.tokens,
            _colorFor(theme, c.kind),
            onTap: c.kind == 'mcp_tools' && b.mcp.isNotEmpty
                ? () => _setPage(true)
                : null,
          ),
        if (reserve > 0)
          row(l10n.t(L10nKey.chatContextCatReserve), reserve, reserveColor),
        if (limit != null)
          row(
            l10n.t(L10nKey.chatContextCatFree),
            free,
            theme.bgSurface,
            borderedDot: true,
          ),
        if (notSent.isNotEmpty) ...[
          const SizedBox(height: 6),
          const FolioDivider(),
          const SizedBox(height: 6),
          InkText(
            l10n.t(L10nKey.chatContextNotSent),
            role: InkTextRole.captionMeta,
            color: theme.inkMuted,
          ),
          for (final c in notSent)
            row(
              l10n.t(_labelFor(c.kind), <String, Object?>{
                'count': c.count ?? 0,
              }),
              c.tokens,
              theme.inkMuted,
              percent: l10n.t(L10nKey.chatContextNoPercent),
              onTap: b.mcp.isNotEmpty ? () => _setPage(true) : null,
            ),
        ],
        if (widget.uploadedFilesCount > 0)
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(vertical: 3),
            child: InkText(
              l10n.t(L10nKey.chatContextFiles, <String, Object?>{
                'count': widget.uploadedFilesCount,
              }),
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            ),
          ),
        const SizedBox(height: BistreSpacing.s8),
        ..._buildFooter(theme, l10n, b),
      ],
    );
  }

  List<Widget> _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineContextBreakdown b,
  ) {
    Widget closeAndRun(L10nKey key, VoidCallback cb) => EngravedButton(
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
      l10n.joinMeta(<String>[
        if (widget.sessionSpendMicros > 0)
          l10n.t(L10nKey.chatContextSessionCost, <String, Object?>{
            'cost': formatMicrosUsd(
              widget.sessionSpendMicros,
              showSubCent: true,
              isolateLtr: l10n.textDirection == TextDirection.rtl,
            ),
          }),
        l10n.t(L10nKey.chatContextEstimateHint),
      ]),
      role: InkTextRole.captionMeta,
      color: theme.inkMuted,
    );
    final actions = <Widget>[
      if (showShorten)
        closeAndRun(L10nKey.chatCompactAction, widget.onShorten!),
      if (widget.onOpenPrices case final openPrices?)
        closeAndRun(L10nKey.chatContextPrices, openPrices),
    ];
    if (!showShorten) {
      return <Widget>[
        Row(
          children: [
            Expanded(child: estimate),
            if (actions.isNotEmpty) ...[
              const SizedBox(width: 8),
              actions.first,
            ],
          ],
        ),
      ];
    }
    return <Widget>[
      estimate,
      const SizedBox(height: BistreSpacing.s8),
      Wrap(spacing: 8, runSpacing: 6, children: actions),
    ];
  }

  Widget _metaCell(String text, Color color, {required double minWidth}) =>
      ConstrainedBox(
        constraints: BoxConstraints(minWidth: minWidth),
        child: InkText(
          text,
          role: InkTextRole.captionMeta,
          color: color,
          textAlign: TextAlign.end,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );

  Widget _tokenRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String label,
    int tokens, {
    bool header = false,
    bool muted = false,
  }) => Padding(
    padding: header
        ? const EdgeInsetsDirectional.only(top: 6)
        : const EdgeInsetsDirectional.fromSTEB(12, 3, 0, 3),
    child: Row(
      children: [
        Expanded(
          child: InkText(
            label,
            role: header ? InkTextRole.labelStrong : InkTextRole.bodyCompact,
            color: muted ? theme.inkMuted : null,
          ),
        ),
        InkText(
          _tokensLabel(l10n, tokens),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
      ],
    ),
  );

  Widget _buildMcpPage() {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            EngravedButton(
              label: l10n.t(L10nKey.chatContextBack),
              compact: true,
              leading: BistreIcon(
                BistreUiIcon.chevronStart,
                size: 11,
                color: theme.inkSecondary,
              ),
              onPressed: () => _setPage(false),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: InkText(
                l10n.t(L10nKey.chatContextMcpPageTitle),
                role: InkTextRole.labelStrong,
              ),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: ScrollEdgeFade(
            fadeColor: theme.bgElevated,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final srv in widget.breakdown.mcp) ...[
                    _tokenRow(theme, l10n, srv.label, srv.tokens, header: true),
                    for (final tool in srv.tools)
                      _tokenRow(
                        theme,
                        l10n,
                        tool.deferred
                            ? l10n.t(L10nKey.chatContextToolOnDemand, {
                                'name': tool.name,
                              })
                            : tool.name,
                        tool.tokens,
                        muted: tool.deferred,
                      ),
                  ],
                  if (widget.breakdown.mcpTruncated)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(top: 6),
                      child: InkText(
                        l10n.t(L10nKey.chatContextMcpTruncated),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
