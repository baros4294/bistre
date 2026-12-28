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

/// Compact radial conversation-limit gauge (`docs/UI_DESIGN.md`) that opens a hairline-framed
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
    with TickerProviderStateMixin {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  late final AnimationController _arcController = AnimationController(
    vsync: this,
    duration: BistreMotion.travelling,
  );
  late final CurvedAnimation _arcCurve = CurvedAnimation(
    parent: _arcController,
    curve: Curves.easeOutCubic,
  );
  late final AnimationController _activeController = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
  );
  late Animation<double> _arcAnimation;
  EngineContextBreakdown? _withDraft;
  int _loadSeq = 0;
  bool _hovered = false;

  double get _targetFraction {
    if (widget.overLimit) return 1.0;
    final limit = widget.usage.limitTokens ?? widget.limitTokens;
    return _fraction(widget.usage.totalSent, limit);
  }

  double get _targetActive =>
      _popover.openListenable.value ? 1.0 : (_hovered ? 0.45 : 0.0);

  void _syncActiveMorph() {
    if (!mounted) return;
    final target = _targetActive;
    if (BistreMotion.shouldReduceMotion(context)) {
      _activeController.value = target;
      return;
    }
    unawaited(_activeController.animateTo(target, curve: Curves.easeOutCubic));
  }

  @override
  void initState() {
    super.initState();
    _arcAnimation = AlwaysStoppedAnimation<double>(_targetFraction);
    _popover.openListenable.addListener(_syncActiveMorph);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BistreMotion.shouldReduceMotion(context)) {
      if (_arcController.isAnimating) {
        _arcController.stop();
        _arcAnimation = AlwaysStoppedAnimation<double>(_targetFraction);
      }
      if (_activeController.isAnimating) {
        _activeController.value = _targetActive;
      }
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
    _arcAnimation = Tween<double>(begin: begin, end: next).animate(_arcCurve);
    _arcController.forward(from: 0);
  }

  @override
  void dispose() {
    _popover.openListenable.removeListener(_syncActiveMorph);
    _activeController.dispose();
    _arcCurve.dispose();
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
    final activeAccent = switch (level) {
      ContextFillLevel.critical => theme.statusErr,
      ContextFillLevel.caution => theme.statusWarn,
      ContextFillLevel.calm => theme.accentBrass,
    };
    final ring = RepaintBoundary(
      child: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[
          _arcAnimation,
          _activeController,
        ]),
        builder: (_, _) => CustomPaint(
          size: Size.square(widget.size),
          painter: ContextGaugePainter(
            fraction: _arcAnimation.value,
            track: theme.contextRingTrack,
            fallbackFill: fallbackFill,
            overLimit: widget.overLimit,
            segments: segments,
            activeProgress: _activeController.value,
            level: level,
            activeAccent: activeAccent,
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
      reduceMotionOverride: theme.reducedEffects,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => TapTargetExpander(
        minSize: minTapTarget,
        child: HoverHint(
          message: l10n.t(L10nKey.chatContextOpen),
          child: BistreInteractive(
            onTap: _toggle,
            onHoverChanged: (v) {
              if (_hovered != v) {
                _hovered = v;
                _syncActiveMorph();
              }
            },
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
                      singleLine: true,
                    ).flexible,
                ], spacing: 6),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final scale = textScaleOf(context);
    final phone = isPhoneWidth(context);
    return BistreAnchoredPopover(
      surfaceKey: const Key('context_breakdown_popover_surface'),
      anchorContext: this.context,
      verticalAnchorContext: phone
          ? null
          : ComposerPopoverAnchorScope.maybeOf(this.context),
      link: _link,
      onDismiss: _hidePopover,
      reduceMotionOverride: theme.reducedEffects,
      preferredWidth: 360,
      minWidth: 300,
      preferredMaxHeight: (phone ? 480 : 440) * scale.clamp(1.0, 1.45),
      minAboveBeforeFlip: 260,
      alignStart: false,
      scrollable: true,
      padding: EdgeInsetsDirectional.fromSTEB(
        16,
        14,
        16,
        scale >= 1.5 ? 18 : (phone ? 16 : 14),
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

/// Paints the segmented context gauge ring using a finer recessed track, pixel-locked
/// optical stroke weights, radial micro-gaps between multi-category arcs, and a purposeful
/// center aperture morph for active/open and critical states (zero `saveLayer` or glow).
class ContextGaugePainter extends CustomPainter {
  const ContextGaugePainter({
    required this.fraction,
    required this.track,
    required this.fallbackFill,
    required this.overLimit,
    required this.segments,
    this.activeProgress = 0.0,
    this.level = ContextFillLevel.calm,
    this.activeAccent,
  });

  final double fraction, activeProgress;
  final Color track, fallbackFill;
  final Color? activeAccent;
  final bool overLimit;
  final ContextFillLevel level;
  final List<ContextGaugeSegment> segments;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final side = size.shortestSide;
    final active = activeProgress.clamp(0.0, 1.0);
    final baseStroke = (side * 0.125).clamp(1.75, 2.5);
    const activeStrokeDelta = 0.35;
    final stroke = baseStroke + activeStrokeDelta * active;
    final trackStroke = (baseStroke * 0.72).clamp(1.4, baseStroke);
    final center = size.center(Offset.zero);
    final radius = (side - (baseStroke + activeStrokeDelta)) / 2;
    if (radius <= 0) return;
    final arcRect = Rect.fromCircle(center: center, radius: radius);

    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = trackStroke
      ..isAntiAlias = true
      ..color = track;
    canvas.drawCircle(center, radius, trackPaint);

    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..isAntiAlias = true;
    _paintArcs(canvas, center, radius, arcRect, arcPaint);
    _paintApertureMark(canvas, center, radius, active);
  }

  void _paintArcs(
    Canvas canvas,
    Offset center,
    double radius,
    Rect arcRect,
    Paint paint,
  ) {
    // Use drawCircle for full 360-degree rings to avoid Impeller/Skia drawArc seam artifacts.
    if (overLimit) {
      canvas.drawCircle(center, radius, paint..color = fallbackFill);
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
      canvas.drawCircle(center, radius, paint..color = active.first.color);
      return;
    }
    paint.strokeCap = active.length == 1 ? StrokeCap.round : StrokeCap.butt;
    final gapRad = (1.15 / radius).clamp(0.08, 0.18);
    var start = -math.pi / 2;
    for (var i = 0; i < active.length; i++) {
      final s = active[i];
      final rawSweep = math.pi * 2 * vis * (s.tokens / total);
      if (rawSweep <= 0) continue;
      final needsGap =
          active.length > 1 && (vis >= 0.98 || i < active.length - 1);
      final drawSweep = (needsGap && rawSweep > gapRad * 2.0)
          ? rawSweep - gapRad
          : rawSweep;
      canvas.drawArc(arcRect, start, drawSweep, false, paint..color = s.color);
      start += rawSweep;
    }
  }

  void _paintApertureMark(
    Canvas canvas,
    Offset center,
    double radius,
    double active,
  ) {
    final isCritical = overLimit || level == ContextFillLevel.critical;
    final pipStrength = isCritical ? math.max(active, 0.85) : active;
    if (pipStrength <= 0.01) return;
    final pipRadius = radius * 0.27 * pipStrength;
    final baseColor = isCritical
        ? fallbackFill
        : (activeAccent ?? fallbackFill);
    final alpha = isCritical
        ? baseColor.a
        : (baseColor.a * (0.35 + 0.65 * pipStrength)).clamp(0.0, 1.0);
    final dotPaint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true
      ..color = baseColor.withValues(alpha: alpha);
    canvas.drawCircle(center, pipRadius, dotPaint);
  }

  @override
  bool shouldRepaint(ContextGaugePainter old) =>
      old.fraction != fraction ||
      old.activeProgress != activeProgress ||
      old.track != track ||
      old.fallbackFill != fallbackFill ||
      old.activeAccent != activeAccent ||
      old.overLimit != overLimit ||
      old.level != level ||
      !listEquals(old.segments, segments);
}
