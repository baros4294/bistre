import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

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
  bool _hovered = false;
  bool _focused = false;
  bool _open = false;
  bool _showWholeTurn = false;

  /// Hover opens the breakdown after a short rest; a click or Enter pins it open.
  static const Duration _hoverDelay = Duration(milliseconds: 500);
  Timer? _hoverTimer;
  bool _pinned = false;
  bool _openedByHover = false;

  void _onHover(bool inside) {
    _hoverTimer?.cancel();
    if (inside) {
      if (_open) return;
      _hoverTimer = Timer(_hoverDelay, () {
        if (!mounted || _open) return;
        _openedByHover = true;
        _open = true;
        _popover.show();
        AnchoredPopoverRegistry.register(_dismissPopover);
        setState(() {});
      });
    } else if (_openedByHover && !_pinned) {
      _hoverTimer = Timer(const Duration(milliseconds: 150), () {
        if (!mounted || _pinned) return;
        _dismissPopover();
      });
    }
  }

  void _dismissPopover() {
    _hoverTimer?.cancel();
    AnchoredPopoverRegistry.unregister(_dismissPopover);
    _pinned = false;
    _openedByHover = false;
    _open = false;
    _popover.hide();
    if (mounted) setState(() {});
  }

  void _toggle() {
    _hoverTimer?.cancel();
    if (_open && (_pinned || !_openedByHover)) {
      _dismissPopover();
    } else {
      _pinned = true;
      _openedByHover = false;
      _open = true;
      _popover.show();
      AnchoredPopoverRegistry.register(_dismissPopover);
      setState(() {});
    }
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    AnchoredPopoverRegistry.unregister(_dismissPopover);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hint = l10n.t(L10nKey.chatUsageDetailsHint);

    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(
        link: _link,
        child: MouseRegion(
          onEnter: (_) => _onHover(true),
          onExit: (_) => _onHover(false),
          child: PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: Semantics(
              button: true,
              label: widget.spokenLabel ?? widget.summaryText,
              hint: hint,
              child: FocusableActionDetector(
                mouseCursor: SystemMouseCursors.click,
                onShowHoverHighlight: (v) => setState(() => _hovered = v),
                onShowFocusHighlight: (v) => setState(() => _focused = v),
                shortcuts: const <ShortcutActivator, Intent>{
                  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                },
                actions: <Type, Action<Intent>>{
                  ActivateIntent: CallbackAction<ActivateIntent>(
                    onInvoke: (_) {
                      _toggle();
                      return null;
                    },
                  ),
                },
                child: TapTargetExpander(
                  minSize: minTapTarget,
                  child: DefaultSelectionStyle.merge(
                    mouseCursor: MouseCursor.defer,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _toggle,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: _hovered || _open ? theme.hoverTint : null,
                          borderRadius: BistreRadius.chip,
                          border: _focused
                              ? Border.all(color: theme.accentBrass, width: 1.5)
                              : null,
                        ),
                        child: InkText(
                          widget.summaryText,
                          role: InkTextRole.captionMeta,
                          color: _hovered || _open
                              ? theme.accentBrass
                              : theme.inkMuted,
                          // Wraps rather than hiding the cost at large text.
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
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
    final dir = Directionality.of(context);
    final phone = isPhoneWidth(context);
    final maxW = PopoverPlacement.popoverWidthFor(context, 310);
    final minW = maxW < 220 ? maxW : 220.0;
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: maxW,
      alignStart: true,
    );
    final vertical = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: 360,
      minAboveBeforeFlip: 220,
    );
    final turn = widget.turnUsage;
    final hasMulti = turn != null && turn.isMultiRequest;
    final displayed = hasMulti && _showWholeTurn
        ? turn.asNodeMeta(base: widget.usage)
        : widget.usage;

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _dismissPopover,
            child: phone
                ? ColoredBox(color: theme.scrim.withValues(alpha: 0.35))
                : const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.bottomStart
                      : AlignmentDirectional.topStart)
                  .resolve(dir),
          followerAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.topStart
                      : AlignmentDirectional.bottomStart)
                  .resolve(dir),
          offset: Offset(shift, vertical.openBelow ? 6 : -6),
          child: FolioFadeSlide(
            beginOffset: Offset(0, vertical.openBelow ? -0.05 : 0.05),
            fade: false,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: minW,
                maxWidth: maxW,
                maxHeight: vertical.maxHeight,
              ),
              child: FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 10),
                borderRadius: 10,
                boxShadow: theme.floatingShadow,
                child: SingleChildScrollView(
                  child: StatefulBuilder(
                    builder: (ctx, setPopoverState) {
                      final u = hasMulti && _showWholeTurn
                          ? turn.asNodeMeta(base: widget.usage)
                          : displayed;
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: InkText(
                                  u.modelId.isNotEmpty
                                      ? u.modelId
                                      : l10n.t(L10nKey.shellRoleAssistant),
                                  role: InkTextRole.labelStrong,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              BistreIconButton(
                                icon: BistreUiIcon.close,
                                size: 11,
                                dimension: 22,
                                semanticsLabel: l10n.t(L10nKey.shellClose),
                                onPressed: _dismissPopover,
                              ),
                            ],
                          ),
                          if (u.providerName.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            InkText(
                              u.providerName,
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
                                    <String, Object?>{
                                      'count': turn.requestCount,
                                    },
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
          ),
        ),
      ],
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
    final u = usage;
    final prefix = u.usageEstimated ? '~' : '';
    final costValue = u.costKnown
        ? FolioController.formatMicrosUsd(u.costMicros, showSubCent: true)
        : l10n.t(L10nKey.chatCostUnavailableTitle);
    final showFirstVisible =
        u.firstVisibleMs > 0 &&
        (u.firstVisibleMs - u.firstTokenMs).abs() >= 100;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (u.hasTokens) ...[
          _DetailRow(
            label: l10n.t(L10nKey.chatUsageInputTokens),
            value: '$prefix${u.inputTokens}',
          ),
          if (u.cachedInputTokens > 0) ...[
            const SizedBox(height: 3),
            _DetailRow(
              label: l10n.t(L10nKey.chatUsageCachedTokens),
              value: '${u.cachedInputTokens}',
            ),
          ],
          if (u.cacheCreationInputTokens > 0) ...[
            const SizedBox(height: 3),
            _DetailRow(
              label: l10n.t(L10nKey.chatUsageCacheWriteTokens),
              value: '${u.cacheCreationInputTokens}',
            ),
          ],
          if (u.reasoningTokens > 0) ...[
            const SizedBox(height: 3),
            _DetailRow(
              label: l10n.t(L10nKey.chatUsageReasoningTokens),
              value: '${u.reasoningTokens}',
            ),
          ],
          const SizedBox(height: 3),
          _DetailRow(
            label: l10n.t(L10nKey.chatUsageOutputTokens),
            value: '$prefix${u.outputTokens}',
          ),
          const SizedBox(height: 3),
        ],
        if (u.firstTokenMs > 0) ...[
          _DetailRow(
            label: l10n.t(
              showFirstVisible
                  ? L10nKey.usageFirstResponse
                  : L10nKey.chatUsageTtftLabel,
            ),
            value: l10n.formatDuration(u.firstTokenMs, subSecondDecimals: true),
          ),
          const SizedBox(height: 3),
        ],
        if (showFirstVisible) ...[
          _DetailRow(
            label: l10n.t(L10nKey.usageFirstWord),
            value: l10n.formatDuration(
              u.firstVisibleMs,
              subSecondDecimals: true,
            ),
          ),
          const SizedBox(height: 3),
        ],
        if (u.elapsedMs > 0) ...[
          _DetailRow(
            label: l10n.t(L10nKey.chatUsageDurationLabel),
            value: l10n.formatDuration(u.elapsedMs, subSecondDecimals: true),
          ),
          const SizedBox(height: 3),
        ],
        if (u.tokensPerSecond case final tps?) ...[
          _DetailRow(
            label: l10n.t(L10nKey.chatUsageSpeedLabel),
            value:
                '$prefix${l10n.t(L10nKey.usageUnitTokPerSec, <String, Object?>{'value': tps.toStringAsFixed(1)})}',
          ),
          const SizedBox(height: 3),
        ],
        _DetailRow(
          label: l10n.t(L10nKey.chatUsageCostLabel),
          value: costValue,
          accent: u.costKnown && u.costMicros > 0,
        ),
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
