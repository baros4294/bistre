import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitive_painters.dart'
    show FolioOverlayFade;
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

final RegExp _kUsageLtrTokenRe = RegExp(
  r'(?<!\u2066)(?:[↑↓]\s*~?\d[\d.,]*[kKmM]?|~?\d[\d.,]*[kKmM]?[↑↓]|~?-?\$\d[\d.,]*)(?!\u2069)',
);

/// Wraps inherently LTR numeric, arrow-count, and currency spans in LRI (`\u2066...\u2069`).
String isolateUsageLtrTokens(String text) => text.replaceAllMapped(
  _kUsageLtrTokenRe,
  (m) => bidiIsolateLtr(m.group(0)!),
);

/// Interactive per-turn token, timing, and cost summary pill.
/// Shows the compact meta summary at rest, a hover hint on pointer rest, and opens a
/// focusable breakdown card on tap/Enter/Space with model, input/output tokens, speed, and cost.
class UsageDetailsPill extends StatefulWidget {
  const UsageDetailsPill({
    super.key,
    required this.usage,
    required this.summaryText,
    this.turnUsage,
    this.spokenLabel,
    this.reduceMotionOverride = false,
  });

  final NodeUsageMeta usage;
  final String summaryText;

  /// Optional whole-turn aggregated metrics when this reply followed tool steps.
  final TurnUsageSummary? turnUsage;

  /// The line in words for screen readers (the visible line uses arrows).
  final String? spokenLabel;
  final bool reduceMotionOverride;

  @override
  State<UsageDetailsPill> createState() => _UsageDetailsPillState();
}

class _UsageDetailsPillState extends State<UsageDetailsPill> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  bool _open = false;
  bool _showWholeTurn = false;

  /// Hover opens the breakdown after a short rest; a click or Enter pins it open.
  static const Duration _hoverDelay = Duration(milliseconds: 500);
  static const Duration _exitGrace = Duration(milliseconds: 150);
  Timer? _hoverTimer;
  bool _pinned = false;
  bool _openedByHover = false;
  bool _pillHovered = false;
  bool _surfaceHovered = false;

  bool get _shouldTrapFocus => _pinned;

  void _scheduleHoverDismiss() {
    _hoverTimer?.cancel();
    _hoverTimer = Timer(_exitGrace, () {
      _hoverTimer = null;
      if (!mounted || _pinned || _pillHovered || _surfaceHovered) return;
      _dismissPopover();
    });
  }

  void _onHover(bool inside) {
    _pillHovered = inside;
    _hoverTimer?.cancel();
    _hoverTimer = null;
    if (inside) {
      if (_open) return;
      _hoverTimer = Timer(_hoverDelay, () {
        _hoverTimer = null;
        if (!mounted || _open || !_pillHovered) return;
        _openedByHover = true;
        _open = true;
        _popover.show();
        setState(() {});
      });
    } else if (_openedByHover && !_pinned && !_surfaceHovered) {
      _scheduleHoverDismiss();
    }
  }

  void _onSurfaceHoverChanged(bool inside) {
    _surfaceHovered = inside;
    if (inside) {
      _hoverTimer?.cancel();
      _hoverTimer = null;
    } else if (_openedByHover && !_pinned && !_pillHovered) {
      _scheduleHoverDismiss();
    }
  }

  void _pinIfHoverOpened() {
    if (!_open || _pinned || !_openedByHover) return;
    _hoverTimer?.cancel();
    _hoverTimer = null;
    _pinned = true;
    _openedByHover = false;
    setState(() {});
  }

  void _dismissPopover() {
    _hoverTimer?.cancel();
    _hoverTimer = null;
    _pinned = false;
    _openedByHover = false;
    _surfaceHovered = false;
    _open = false;
    _popover.hide();
    if (mounted) setState(() {});
  }

  void _toggle() {
    _hoverTimer?.cancel();
    _hoverTimer = null;
    if (_open && (_pinned || !_openedByHover)) {
      _dismissPopover();
    } else {
      _pinned = true;
      _openedByHover = false;
      _open = true;
      _popover.show();
      setState(() {});
    }
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hint = l10n.t(L10nKey.chatUsageDetailsHint);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final visibleSummary = isRtl
        ? isolateUsageLtrTokens(widget.summaryText)
        : widget.summaryText;

    return OverlayPortal(
      controller: _popover,
      overlayChildBuilder: (ctx) =>
          FolioOverlayFade(controller: _popover, child: _buildPopover(ctx)),
      child: CompositedTransformTarget(
        link: _link,
        child: TapTargetExpander(
          minSize: minTapTarget,
          child: MouseRegion(
            opaque: false,
            onEnter: (_) => _onHover(true),
            onExit: (_) => _onHover(false),
            child: BistreInteractive(
              onTap: _toggle,
              semanticsLabel: widget.spokenLabel ?? widget.summaryText,
              semanticsHint: hint,
              builder: (_, hovered, focused) => DecoratedBox(
                decoration: BoxDecoration(
                  color: hovered || _open ? theme.hoverTint : null,
                  borderRadius: BistreRadius.chip,
                  border: focused
                      ? Border.all(color: theme.accentBrass, width: 1.5)
                      : null,
                ),
                child: InkText(
                  visibleSummary,
                  role: InkTextRole.captionMeta,
                  color: hovered || _open ? theme.accentBrass : theme.inkMuted,
                  // Wraps rather than hiding the cost at large text.
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final turn = widget.turnUsage;
    final hasMulti = turn != null && turn.isMultiRequest;

    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: _dismissPopover,
      autofocus: _shouldTrapFocus,
      onSurfaceHoverChanged: _onSurfaceHoverChanged,
      preferredWidth: 310,
      minWidth: 220,
      preferredMaxHeight: 360,
      minAboveBeforeFlip: 220,
      reduceMotionOverride: widget.reduceMotionOverride,
      padding: EdgeInsetsDirectional.zero,
      borderRadius: 10,
      verticalGap: 6,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _pinIfHoverOpened(),
        child: ScrollEdgeFade(
          child: SingleChildScrollView(
            padding: BistreAnchoredPopover.defaultPadding,
            child: StatefulBuilder(
              builder: (ctx, setPopoverState) {
                final rtl = Directionality.of(ctx) == TextDirection.rtl;
                final u = hasMulti && _showWholeTurn
                    ? turn.asNodeMeta(base: widget.usage)
                    : widget.usage;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: InkText(
                            u.modelId.isNotEmpty
                                ? (rtl ? l10n.isolateLtr(u.modelId) : u.modelId)
                                : l10n.t(L10nKey.shellRoleAssistant),
                            role: InkTextRole.labelStrong,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        BistreIconButton(
                          icon: BistreUiIcon.close,
                          size: 11,
                          dimension: 24,
                          semanticsLabel: l10n.t(L10nKey.shellClose),
                          onPressed: _dismissPopover,
                        ),
                      ],
                    ),
                    if (u.providerName.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      InkText(
                        rtl ? l10n.isolate(u.providerName) : u.providerName,
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                    if (hasMulti) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          InkChip(
                            label: l10n.t(L10nKey.usageScopeLastRequest),
                            selected: !_showWholeTurn,
                            onSelected: () {
                              _showWholeTurn = false;
                              setPopoverState(() {});
                            },
                          ),
                          InkChip(
                            label: l10n.t(
                              L10nKey.usageScopeWholeTurn,
                              <String, Object?>{'count': turn.requestCount},
                            ),
                            selected: _showWholeTurn,
                            onSelected: () {
                              _showWholeTurn = true;
                              setPopoverState(() {});
                            },
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 6),
                    const FolioDivider(),
                    const SizedBox(height: 6),
                    UsageBreakdownRows(usage: u),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({
    required this.label,
    required this.value,
    this.accent = false,
  });

  final String label;
  final String value;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Row(
      children: [
        Expanded(
          child: InkText(
            label,
            role: InkTextRole.captionMeta,
            color: theme.inkSecondary,
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: InkText(
              value,
              role: InkTextRole.captionMeta,
              color: accent ? theme.accentBrass : theme.inkPrimary,
              textAlign: TextAlign.end,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
    );
  }
}

/// The reply's usage in plain rows: sent, reused and saved cache, thinking, received, time to
/// first response / word, total time, speed, and cost. Shared by the usage popover and Turn details.
class UsageBreakdownRows extends StatelessWidget {
  const UsageBreakdownRows({super.key, required this.usage});

  final NodeUsageMeta usage;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    String ltr(String v) => isRtl ? l10n.isolateLtr(v) : v;
    final u = usage;
    final prefix = u.usageEstimated ? '~' : '';
    final costValue = u.costKnown
        ? formatMicrosUsd(u.costMicros, showSubCent: true, isolateLtr: isRtl)
        : l10n.t(L10nKey.chatCostUnavailableTitle);
    final showFirstVisible =
        u.firstVisibleMs > 0 &&
        (u.firstVisibleMs - u.firstTokenMs).abs() >= 100;
    final rows = <(L10nKey, String, bool)>[
      if (u.hasTokens) ...[
        (L10nKey.chatUsageInputTokens, ltr('$prefix${u.inputTokens}'), false),
        for (final (k, n) in <(L10nKey, int)>[
          (L10nKey.chatUsageCachedTokens, u.cachedInputTokens),
          (L10nKey.chatUsageCacheWriteTokens, u.cacheCreationInputTokens),
          (L10nKey.chatUsageReasoningTokens, u.reasoningTokens),
        ])
          if (n > 0) (k, ltr('$n'), false),
        (L10nKey.chatUsageOutputTokens, ltr('$prefix${u.outputTokens}'), false),
      ],
      if (u.firstTokenMs > 0)
        (
          showFirstVisible
              ? L10nKey.usageFirstResponse
              : L10nKey.chatUsageTtftLabel,
          l10n.formatDuration(u.firstTokenMs, subSecondDecimals: true),
          false,
        ),
      if (showFirstVisible)
        (
          L10nKey.usageFirstWord,
          l10n.formatDuration(u.firstVisibleMs, subSecondDecimals: true),
          false,
        ),
      if (u.elapsedMs > 0)
        (
          L10nKey.chatUsageDurationLabel,
          l10n.formatDuration(u.elapsedMs, subSecondDecimals: true),
          false,
        ),
      if (u.tokensPerSecond case final tps?)
        (
          L10nKey.chatUsageSpeedLabel,
          '$prefix${l10n.t(L10nKey.usageUnitTokPerSec, {'value': tps.toStringAsFixed(1)})}',
          false,
        ),
      (L10nKey.chatUsageCostLabel, costValue, u.costKnown && u.costMicros > 0),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const SizedBox(height: 3),
          _DetailRow(
            label: l10n.t(rows[i].$1),
            value: rows[i].$2,
            accent: rows[i].$3,
          ),
        ],
        if (u.usageEstimated) ...[
          const SizedBox(height: 4),
          InkText(
            l10n.t(L10nKey.usageEstimatedNote),
            role: InkTextRole.captionMeta,
            color: theme.inkMuted,
          ),
        ],
      ],
    );
  }
}
