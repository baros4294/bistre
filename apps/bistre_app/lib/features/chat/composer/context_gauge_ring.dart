import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_popover_anchor.dart';
import 'context_breakdown_popover.dart';
import 'context_mcp_page.dart';

/// Semantic fill threshold tier shared between [ContextGaugeRing] and [ContextBreakdownPanel].
enum ContextFillLevel { calm, caution, critical }

/// Resolves the threshold tier for a normalized [fraction] (`0.0..1.0`) and [overLimit] flag.
ContextFillLevel contextFillLevelFor(
  double fraction, {
  bool overLimit = false,
}) {
  if (overLimit || fraction >= 0.90) return ContextFillLevel.critical;
  if (fraction >= 0.75) return ContextFillLevel.caution;
  return ContextFillLevel.calm;
}

/// Maps [ContextFillLevel] to WCAG AA semantic ink on elevated/composer surfaces.
Color contextThresholdInk(
  BistreThemeData theme,
  ContextFillLevel level, {
  required bool emphasized,
}) => switch (level) {
  ContextFillLevel.critical => theme.statusErr,
  ContextFillLevel.caution => theme.statusWarn,
  ContextFillLevel.calm => emphasized ? theme.inkSecondary : theme.inkMuted,
};

/// Compact radial conversation-limit gauge (`docs/UI_DESIGN.md`) that opens an editorial
/// breakdown inspector of what fills the conversation context window.
///
/// [usage] comes from core (`context_breakdown`): what the next request sends, after any
/// compaction or context pin, so the gauge never counts text the model will not see. Opening
/// the breakdown asks core again with the composer draft ([loadWithDraft]).
class ContextGaugeRing extends StatefulWidget {
  const ContextGaugeRing({
    super.key,
    required this.usage,
    this.limitTokens,
    this.size = 18,
    this.sessionSpendMicros = 0,
    this.uploadedFilesCount = 0,
    this.loadWithDraft,
    this.onShorten,
    this.onOpenPrices,
    this.onToggleMcpTool,
    this.showLabel = true,
    this.overLimit = false,
    this.skillsState = const <EngineSkillStateEntry>[],
  });

  /// The provider said this chat is over its limit: the ring is full and crimson whatever the
  /// local count says, so the ring and the error notice agree.
  final bool overLimit;

  /// Narrow windows and large text show only the ring; the numbers stay in its screen-reader
  /// label and the popover.
  final bool showLabel;

  final EngineContextBreakdown usage;
  final int? limitTokens;
  final double size;

  /// Total recorded session spend for the active chat in micro-USD (`SessionSpend.kt`).
  final int sessionSpendMicros;

  /// Number of files currently attached to the composer.
  final int uploadedFilesCount;
  final Future<EngineContextBreakdown> Function()? loadWithDraft;
  final VoidCallback? onShorten, onOpenPrices;
  final List<EngineSkillStateEntry> skillsState;
  final ContextMcpToolToggle? onToggleMcpTool;

  @override
  State<ContextGaugeRing> createState() => _ContextGaugeRingState();
}

class _ContextGaugeRingState extends State<ContextGaugeRing>
    with SingleTickerProviderStateMixin {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  late final AnimationController _arcController = AnimationController(
    vsync: this,
    duration: BistreMotion.travelling,
  );
  late Animation<double> _arcAnimation;
  EngineContextBreakdown? _withDraft;
  int _loadSeq = 0;

  double get _targetFraction {
    if (widget.overLimit) return 1.0;
    final limit = widget.usage.limitTokens ?? widget.limitTokens;
    return _fraction(widget.usage.totalSent, limit);
  }

  @override
  void initState() {
    super.initState();
    _arcAnimation = AlwaysStoppedAnimation<double>(_targetFraction);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BistreMotion.shouldReduceMotion(context) &&
        _arcController.isAnimating) {
      _arcController.stop();
      _arcAnimation = AlwaysStoppedAnimation<double>(_targetFraction);
    }
  }

  @override
  void didUpdateWidget(covariant ContextGaugeRing oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.usage != widget.usage) _withDraft = null;
    final next = _targetFraction;
    if ((next - _arcAnimation.value).abs() < 1e-5 &&
        !_arcController.isAnimating) {
      return;
    }
    if (BistreMotion.shouldReduceMotion(context)) {
      _arcController.stop();
      _arcAnimation = AlwaysStoppedAnimation<double>(next);
      return;
    }
    final begin = _arcAnimation.value;
    _arcAnimation = Tween<double>(begin: begin, end: next).animate(
      CurvedAnimation(parent: _arcController, curve: Curves.easeOutCubic),
    );
    _arcController.forward(from: 0);
  }

  @override
  void dispose() {
    _arcController.dispose();
    super.dispose();
  }

  void _hidePopover() => _popover.hide();

  void _refreshWithDraft() {
    final load = widget.loadWithDraft;
    if (load == null) return;
    final seq = ++_loadSeq;
    unawaited(
      load().then(
        (usage) {
          if (!mounted || seq != _loadSeq) return;
          setState(() => _withDraft = usage);
        },
        onError: (Object e, StackTrace st) {
          // The popover keeps showing the ring's own numbers (without the draft).
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: e,
              stack: st,
              library: 'context_gauge_ring',
            ),
          );
        },
      ),
    );
  }

  Future<void> _handleToggleMcpTool(String sid, String tool, bool on) async {
    if (widget.onToggleMcpTool case final toggle?) {
      await toggle(sid, tool, on);
      if (mounted) _refreshWithDraft();
    }
  }

  void _toggle() {
    if (_popover.isShowing) {
      _hidePopover();
      return;
    }
    _withDraft = null;
    _popover.show();
    _refreshWithDraft();
  }

  static double _fraction(int used, int? limit) =>
      (limit == null || limit <= 0) ? 0.0 : (used / limit).clamp(0.0, 1.0);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final used = widget.usage.totalSent;
    final limit = widget.usage.limitTokens ?? widget.limitTokens;
    final fraction = _targetFraction;
    final level = contextFillLevelFor(fraction, overLimit: widget.overLimit);
    final segments = contextSentSegments(theme, widget.usage);
    final fallbackFill = switch (level) {
      ContextFillLevel.critical => theme.statusErr,
      ContextFillLevel.caution => theme.statusWarn,
      ContextFillLevel.calm => theme.contextSegmentColor('messages'),
    };
    final usedStr = l10n.compactCount(used);
    final limitStr = limit == null ? null : l10n.compactCount(limit);
    final label = limitStr == null
        ? l10n.t(L10nKey.chatContextGaugeUsed, {'used': usedStr})
        : l10n.t(L10nKey.chatContextGaugeOfLimit, {
            'used': usedStr,
            'limit': limitStr,
          });
    final ring = RepaintBoundary(
      child: AnimatedBuilder(
        animation: _arcAnimation,
        builder: (_, _) => CustomPaint(
          size: Size.square(widget.size),
          painter: ContextGaugePainter(
            fraction: _arcAnimation.value,
            track: theme.contextRingTrack,
            fallbackFill: fallbackFill,
            overLimit: widget.overLimit,
            segments: segments,
          ),
        ),
      ),
    );
    final shortLabel = formatContextGaugeShort(
      l10n,
      used: used,
      limit: limit,
      usedLabel: usedStr,
      limitLabel: limitStr,
    );
    final estCost = widget.usage.estimatedRequestCostMicros;
    final costLabel = estCost == null
        ? null
        : formatLocalizedUsd(l10n, estCost);
    final displayLabel = shortLabel != null && costLabel != null
        ? l10n.joinMeta(<String>[shortLabel, costLabel])
        : shortLabel ?? costLabel;
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => TapTargetExpander(
        minSize: minTapTarget,
        child: HoverHint(
          message: l10n.t(L10nKey.chatContextOpen),
          child: BistreInteractive(
            onTap: _toggle,
            semanticsLabel: label,
            semanticsHint: l10n.t(L10nKey.chatContextOpen),
            expanded: isOpen,
            pressScale: 0.96,
            hoverScale: 1.012,
            builder: (_, hovered, _) {
              final bg = isOpen
                  ? theme.bgSurface
                  : hovered
                  ? theme.hoverTint
                  : null;
              final border = isOpen
                  ? (theme.reducedEffects
                        ? theme.borderControl
                        : theme.borderHairline)
                  : null;
              return bistrePanel(
                bg,
                radius: BistreRadius.control,
                border: border,
                padding: BistreSpacing.xy(4, 2),
                child: bistreRow([
                  ring,
                  if (widget.showLabel && displayLabel != null)
                    InkText.caption(
                      displayLabel,
                      color: contextThresholdInk(
                        theme,
                        level,
                        emphasized: hovered || isOpen,
                      ),
                      tabularFigures: true,
                    ),
                ], spacing: 6),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final scale = textScaleOf(context);
    return BistreAnchoredPopover(
      anchorContext: this.context,
      verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(this.context),
      link: _link,
      onDismiss: _hidePopover,
      preferredWidth: 360,
      minWidth: 300,
      preferredMaxHeight: 440 * scale.clamp(1.0, 1.45),
      minAboveBeforeFlip: 260,
      alignStart: false,
      scrollable: true,
      padding: EdgeInsetsDirectional.fromSTEB(
        16,
        14,
        16,
        scale >= 1.5 ? 18 : 14,
      ),
      child: ContextBreakdownPanel(
        breakdown: _withDraft ?? widget.usage,
        limitTokens: widget.limitTokens,
        sessionSpendMicros: widget.sessionSpendMicros,
        uploadedFilesCount: widget.uploadedFilesCount,
        overLimit: widget.overLimit,
        onClose: _hidePopover,
        onShorten: widget.onShorten,
        onOpenPrices: widget.onOpenPrices,
        skillsState: widget.skillsState,
        onToggleMcpTool: widget.onToggleMcpTool == null
            ? null
            : _handleToggleMcpTool,
      ),
    );
  }
}

/// Paints the segmented context gauge ring using a recessed track and the canonical category
/// colors shared with [ContextBreakdownPanel], with crisp antialiased cap geometry and zero
/// `saveLayer` or blur glow effects.
class ContextGaugePainter extends CustomPainter {
  const ContextGaugePainter({
    required this.fraction,
    required this.track,
    required this.fallbackFill,
    required this.overLimit,
    required this.segments,
  });

  final double fraction;
  final Color track, fallbackFill;
  final bool overLimit;
  final List<ContextGaugeSegment> segments;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final stroke = (size.width * 0.165).clamp(2.2, 2.9);
    final arcRect = (Offset.zero & size).deflate(stroke / 2);
    final radius = arcRect.width / 2;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..isAntiAlias = true;
    // Use drawCircle for full 360-degree rings to avoid Impeller/Skia drawArc seam artifacts.
    void ring(Color c) =>
        canvas.drawCircle(arcRect.center, radius, paint..color = c);
    ring(track);
    if (overLimit) {
      ring(fallbackFill);
      return;
    }
    if (fraction <= 0) return;
    final vis = math.max(fraction, 0.04).clamp(0.0, 1.0);
    final active = segments.isEmpty
        ? [(kind: '', tokens: 1, count: null, color: fallbackFill)]
        : segments;
    final total = active.fold<int>(0, (sum, s) => sum + s.tokens);
    if (total <= 0) return;
    if (active.length == 1 && vis >= 0.999) {
      ring(active.first.color);
      return;
    }
    paint.strokeCap = active.length == 1 ? StrokeCap.round : StrokeCap.butt;
    const microGap = 0.022;
    var start = -math.pi / 2;
    for (final s in active) {
      final rawSweep = math.pi * 2 * vis * (s.tokens / total);
      if (rawSweep <= 0) continue;
      final hasGap = active.length > 1 && rawSweep > microGap * 2.5;
      final drawSweep = hasGap ? rawSweep - microGap : rawSweep;
      canvas.drawArc(arcRect, start, drawSweep, false, paint..color = s.color);
      start += rawSweep;
    }
  }

  @override
  bool shouldRepaint(ContextGaugePainter old) =>
      old.fraction != fraction ||
      old.track != track ||
      old.fallbackFill != fallbackFill ||
      old.overLimit != overLimit ||
      !listEquals(old.segments, segments);
}
