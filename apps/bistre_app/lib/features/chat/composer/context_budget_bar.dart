import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_decorations.dart'
    show FolioCarvedWell, folioBorderColor;
import '../../../design/theme/bistre_theme.dart';

/// Proportional segment entry rendered by [ContextBudgetMeter].
typedef ContextBudgetSegment = ({int tokens, Color color});

/// GPU-composited carved 9 px proportional context-budget jewel instrument bar.
///
/// Interpolates segment widths across 16 ms VSYNC frames (`BistreMotion.travelling`)
/// and snaps in 0 ms under `reducedEffects` or `MediaQuery.disableAnimations`.
class ContextBudgetMeter extends StatefulWidget {
  const ContextBudgetMeter({
    super.key,
    required this.segments,
    required this.trackColor,
    this.height = 9.0,
    this.highContrast = false,
    this.reduceMotionOverride = false,
    this.highlightedIndex,
  });

  final List<ContextBudgetSegment> segments;
  final Color trackColor;
  final double height;
  final bool highContrast, reduceMotionOverride;

  /// Optional index into [segments] illuminated when hovering/focusing a ledger row.
  final int? highlightedIndex;

  @override
  State<ContextBudgetMeter> createState() => _ContextBudgetMeterState();
}

class _ContextBudgetMeterState extends State<ContextBudgetMeter>
    with SingleTickerProviderStateMixin {
  static const int _kFlexScale = 10000;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.travelling,
    value: 1.0,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );
  late List<_MeterSlice> _fromSlices = _normalize(widget.segments);
  late List<_MeterSlice> _toSlices = _fromSlices;

  static List<_MeterSlice> _normalize(List<ContextBudgetSegment> segments) {
    final total = segments.fold<int>(0, (s, e) => s + math.max(0, e.tokens));
    if (total <= 0) return const <_MeterSlice>[];
    return <_MeterSlice>[
      for (final seg in segments)
        if (seg.tokens > 0)
          _MeterSlice(fraction: seg.tokens / total, color: seg.color),
    ];
  }

  List<_MeterSlice> _currentSlices() {
    final t = _curved.value;
    if (t >= 1.0 || _fromSlices.isEmpty) return _toSlices;
    if (_toSlices.isEmpty) {
      return <_MeterSlice>[
        for (final s in _fromSlices)
          _MeterSlice(fraction: s.fraction * (1.0 - t), color: s.color),
      ];
    }
    final count = math.max(_fromSlices.length, _toSlices.length);
    final result = <_MeterSlice>[];
    for (var i = 0; i < count; i++) {
      final a = i < _fromSlices.length ? _fromSlices[i] : null;
      final b = i < _toSlices.length ? _toSlices[i] : null;
      final startFrac = a?.fraction ?? 0.0;
      final endFrac = b?.fraction ?? 0.0;
      final frac = startFrac + (endFrac - startFrac) * t;
      if (frac > 1e-4) {
        result.add(_MeterSlice(fraction: frac, color: b?.color ?? a!.color));
      }
    }
    return result;
  }

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller.isAnimating && _reduced) {
      _controller.stop();
      _fromSlices = _toSlices;
      _controller.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant ContextBudgetMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _normalize(widget.segments);
    if (listEquals(next, _toSlices)) return;
    if (_reduced) {
      _controller.stop();
      _fromSlices = next;
      _toSlices = next;
      _controller.value = 1.0;
      return;
    }
    _fromSlices = _currentSlices();
    _toSlices = next;
    unawaited(_controller.forward(from: 0.0));
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final h = widget.highContrast
        ? math.max(widget.height, 9.0)
        : widget.height;
    final bar = AnimatedBuilder(
      animation: _curved,
      builder: (_, _) {
        final slices = _currentSlices();
        if (slices.isEmpty) return const SizedBox.expand();
        final activeIdx = widget.highlightedIndex;
        final dimFactor = widget.highContrast ? 0.45 : 0.30;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (var i = 0; i < slices.length; i++) ...[
              if (i > 0 && slices[i].color.a > 0) const SizedBox(width: 2.0),
              Expanded(
                flex: slices[i].color.a == 0
                    ? math.max(1, (slices[i].fraction * _kFlexScale).round())
                    : math.max(
                        widget.highContrast ? 1 : 220,
                        (slices[i].fraction * _kFlexScale).round(),
                      ),
                child: slices[i].color.a == 0
                    ? const SizedBox.shrink()
                    : _buildBeveledSegment(
                        slices[i].color,
                        dimmed: activeIdx != null && activeIdx != i,
                        dimFactor: dimFactor,
                        highContrast: widget.highContrast,
                      ),
              ),
            ],
          ],
        );
      },
    );
    return SizedBox(
      height: h,
      width: double.infinity,
      child: RepaintBoundary(
        child: widget.highContrast
            ? ClipRRect(
                borderRadius: BistreRadius.full,
                child: ColoredBox(color: widget.trackColor, child: bar),
              )
            : FolioCarvedWell(
                radius: BistreRadius.full,
                fill: theme.isDark
                    ? theme.recessedSurfaceOn(theme.bgElevated, darkDepth: 0.30)
                    : theme.recessedSurfaceOn(
                        theme.bgElevated,
                        lightDepth: 0.065,
                      ),
                borderColor: folioBorderColor(theme),
                depth: 0.85,
                child: Padding(
                  padding: const EdgeInsetsDirectional.all(1.0),
                  child: ClipRRect(borderRadius: BistreRadius.full, child: bar),
                ),
              ),
      ),
    );
  }

  Widget _buildBeveledSegment(
    Color baseColor, {
    required bool dimmed,
    required double dimFactor,
    required bool highContrast,
  }) {
    final c = dimmed
        ? baseColor.withValues(alpha: baseColor.a * dimFactor)
        : baseColor;
    if (highContrast) {
      return ColoredBox(color: c);
    }
    final top = Color.lerp(c, const Color(0xFFFFFFFF), 0.28)!;
    final bottom = Color.lerp(c, const Color(0xFF1D140C), 0.24)!;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[top, c, bottom],
          stops: const <double>[0.0, 0.45, 1.0],
        ),
        borderRadius: const BorderRadius.all(Radius.circular(3.0)),
      ),
    );
  }
}

@immutable
class _MeterSlice {
  const _MeterSlice({required this.fraction, required this.color});

  final double fraction;
  final Color color;

  @override
  bool operator ==(Object other) =>
      other is _MeterSlice &&
      (other.fraction - fraction).abs() < 1e-5 &&
      other.color == color;

  @override
  int get hashCode => Object.hash(fraction.toStringAsFixed(4), color);
}
