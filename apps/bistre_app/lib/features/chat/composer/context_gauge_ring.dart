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
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'context_breakdown_popover.dart';
import 'context_mcp_page.dart';

/// Compact radial conversation-limit gauge (`docs/DESIGN.md` §8) that opens a breakdown
/// of what fills the conversation context window.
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

  /// The provider said this chat is over its limit: the ring is full and red whatever the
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

class _ContextGaugeRingState extends State<ContextGaugeRing> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  EngineContextBreakdown? _withDraft;
  int _loadSeq = 0;

  @override
  void didUpdateWidget(covariant ContextGaugeRing oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.usage != widget.usage) _withDraft = null;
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
    final fraction = widget.overLimit ? 1.0 : _fraction(used, limit);
    final segments = contextSentSegments(theme, widget.usage);
    final fallbackFill = widget.overLimit || fraction >= 0.9
        ? theme.statusErr
        : fraction >= 0.75
        ? theme.statusWarn
        : theme.contextSegmentColor('messages');
    final usedStr = l10n.compactCount(used);
    final limitStr = limit == null ? null : l10n.compactCount(limit);
    final label = limitStr == null
        ? l10n.t(L10nKey.chatContextGaugeUsed, {'used': usedStr})
        : l10n.t(L10nKey.chatContextGaugeOfLimit, {
            'used': usedStr,
            'limit': limitStr,
          });
    final ring = RepaintBoundary(
      // The fill eases to a new value (DESIGN §6: counters ease, never snap).
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(end: fraction),
        duration: BistreMotion.shouldReduceMotion(context)
            ? Duration.zero
            : BistreMotion.travelling,
        curve: Curves.easeOut,
        builder: (context, value, _) => CustomPaint(
          size: Size.square(widget.size),
          painter: ContextGaugePainter(
            fraction: value,
            track: theme.borderControl,
            fallbackFill: fallbackFill,
            overLimit: widget.overLimit,
            segments: segments,
          ),
        ),
      ),
    );
    final shortLabel = (limit == null || limit <= 0)
        ? (used == 0 ? null : usedStr)
        : isolateRtlPercent(
            l10n,
            l10n.t(L10nKey.chatContextGaugeShort, {
              'used': usedStr,
              'limit': limitStr,
              'percent': contextPercent(used, limit),
            }),
            contextPercent(used, limit),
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
            builder: (_, hovered, _) => bistrePanel(
              hovered ? theme.hoverTint : null,
              radius: BistreRadius.control,
              child: bistreRow([
                ring,
                if (widget.showLabel && displayLabel != null)
                  InkText.caption(
                    displayLabel,
                    color: hovered ? theme.inkSecondary : theme.inkMuted,
                    tabularFigures: true,
                  ),
              ], spacing: 6),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) => BistreAnchoredPopover(
    anchorContext: this.context,
    link: _link,
    onDismiss: _hidePopover,
    preferredWidth: 360,
    minWidth: 300,
    preferredMaxHeight: 420,
    minAboveBeforeFlip: 260,
    alignStart: false,
    scrollable: true,
    child: ContextBreakdownPanel(
      breakdown: _withDraft ?? widget.usage,
      limitTokens: widget.limitTokens,
      sessionSpendMicros: widget.sessionSpendMicros,
      uploadedFilesCount: widget.uploadedFilesCount,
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

/// Paints the segmented context gauge ring using the same canonical category colors as
/// [ContextBreakdownPanel].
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
    final stroke = (size.width * 0.15).clamp(2.0, 2.8);
    final arcRect = (Offset.zero & size).deflate(stroke / 2);
    final center = arcRect.center;
    final radius = arcRect.width / 2;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..isAntiAlias = true
      ..color = track;
    // Use drawCircle for full 360-degree rings to avoid Impeller/Skia drawArc seam artifacts.
    canvas.drawCircle(center, radius, paint);
    if (overLimit) {
      canvas.drawCircle(center, radius, paint..color = fallbackFill);
      return;
    }
    if (fraction <= 0) return;
    final active = segments.isEmpty
        ? <ContextGaugeSegment>[
            (kind: '', tokens: 1, count: null, color: fallbackFill),
          ]
        : segments;
    final totalTokens = active.fold<int>(0, (sum, s) => sum + s.tokens);
    if (totalTokens <= 0) return;
    if (active.length == 1 && fraction >= 0.999) {
      canvas.drawCircle(center, radius, paint..color = active.first.color);
      return;
    }
    paint.strokeCap = active.length == 1 ? StrokeCap.round : StrokeCap.butt;
    var startAngle = -math.pi / 2;
    for (final s in active) {
      final sweep = math.pi * 2 * fraction * (s.tokens / totalTokens);
      if (sweep <= 0) continue;
      canvas.drawArc(arcRect, startAngle, sweep, false, paint..color = s.color);
      startAngle += sweep;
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
