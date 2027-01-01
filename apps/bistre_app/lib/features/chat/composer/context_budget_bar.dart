import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';

/// Proportional segment entry rendered by [ContextBudgetMeter].
typedef ContextBudgetSegment = ({int tokens, Color color});

/// GPU-composited rounded 7 px proportional context-budget breakdown bar.
///
/// Interpolates segment widths across 16 ms VSYNC frames (`BistreMotion.travelling`)
/// and snaps in 0 ms under `reducedEffects` or `MediaQuery.disableAnimations`.
class ContextBudgetMeter extends StatefulWidget {
  const ContextBudgetMeter({
    super.key,
    required this.segments,
    required this.trackColor,
    this.height = 7.0,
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
    final h = widget.highContrast
        ? math.max(widget.height, 8.0)
        : widget.height;
    return SizedBox(
      height: h,
      width: double.infinity,
      child: RepaintBoundary(
        child: ClipRRect(
          borderRadius: BistreRadius.full,
          child: ColoredBox(
            color: widget.trackColor,
            child: AnimatedBuilder(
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
                      if (i > 0) const SizedBox(width: 1.5),
                      Expanded(
                        flex: math.max(
                          1,
                          (slices[i].fraction * _kFlexScale).round(),
                        ),
                        child: ColoredBox(
                          color: activeIdx != null && activeIdx != i
                              ? slices[i].color.withValues(
                                  alpha: slices[i].color.a * dimFactor,
                                )
                              : slices[i].color,
                        ),
                      ),
                    ],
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
