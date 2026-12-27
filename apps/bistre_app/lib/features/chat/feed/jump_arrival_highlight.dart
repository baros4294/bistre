import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/theme/bistre_theme.dart';

/// GPU-composited directional hairline brass arrival pulse rendered on the
/// target message row after jumping from global search or pinned messages.
///
/// Uses direct-alpha color fills inside a [RepaintBoundary] only while active
/// (zero `OpacityLayer`, zero `FadeTransition`, zero idle layers once settled)
/// and snaps to a brief static hairline under reduced motion.
class JumpArrivalHighlight extends StatefulWidget {
  const JumpArrivalHighlight({
    super.key,
    required this.active,
    required this.pulseSeq,
    required this.reduceMotionOverride,
    required this.child,
  });

  final bool active;
  final int pulseSeq;
  final bool reduceMotionOverride;
  final Widget child;

  @override
  State<JumpArrivalHighlight> createState() => _JumpArrivalHighlightState();
}

class _JumpArrivalHighlightState extends State<JumpArrivalHighlight>
    with SingleTickerProviderStateMixin {
  static const Duration _kPulseDuration = Duration(milliseconds: 1100);
  static const Duration _kReducedHold = Duration(milliseconds: 900);

  AnimationController? _controller;
  Timer? _reducedTimer;
  int _lastPulseSeq = 0;
  bool _pulsing = false;
  bool _reducedStatic = false;

  bool _shouldReduce(BuildContext context) => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _startPulse() {
    if (!widget.active || widget.pulseSeq <= 0) return;
    if (widget.pulseSeq == _lastPulseSeq) return;
    _lastPulseSeq = widget.pulseSeq;
    _reducedTimer?.cancel();
    if (_shouldReduce(context)) {
      _controller?.stop();
      setState(() {
        _pulsing = false;
        _reducedStatic = true;
      });
      _reducedTimer = Timer(_kReducedHold, () {
        if (mounted) setState(() => _reducedStatic = false);
      });
      return;
    }
    var ctrl = _controller;
    if (ctrl == null) {
      ctrl = _controller = AnimationController(
        vsync: this,
        duration: _kPulseDuration,
      )..addStatusListener(_onStatus);
    }
    setState(() {
      _reducedStatic = false;
      _pulsing = true;
    });
    unawaited(ctrl.forward(from: 0.0));
  }

  void _onStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      setState(() => _pulsing = false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.active &&
        widget.pulseSeq > 0 &&
        widget.pulseSeq != _lastPulseSeq) {
      _startPulse();
    } else if (_pulsing && _shouldReduce(context)) {
      _controller?.stop();
      _pulsing = false;
      _reducedStatic = false;
    }
  }

  @override
  void didUpdateWidget(covariant JumpArrivalHighlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) {
      _reducedTimer?.cancel();
      _controller?.stop();
      _pulsing = false;
      _reducedStatic = false;
      return;
    }
    if (widget.pulseSeq != _lastPulseSeq && widget.pulseSeq > 0) {
      _startPulse();
    }
  }

  @override
  void dispose() {
    _reducedTimer?.cancel();
    _controller?.dispose();
    super.dispose();
  }

  static double _envelope(double t) {
    if (t <= 0.0 || t >= 1.0) return 0.0;
    if (t < 0.18) {
      return Curves.easeOutCubic.transform(t / 0.18);
    }
    return 1.0 - Curves.easeOutCubic.transform((t - 0.18) / 0.82);
  }

  @override
  Widget build(BuildContext context) {
    if (!_pulsing && !_reducedStatic) return widget.child;
    final theme = BistreTheme.of(context);
    final railAccent = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    if (_reducedStatic) {
      return Stack(
        key: const ValueKey<String>('jump_arrival_highlight_active'),
        children: [
          widget.child,
          PositionedDirectional(
            start: 0,
            top: 4,
            bottom: 4,
            width: 2.5,
            child: IgnorePointer(child: ColoredBox(color: railAccent)),
          ),
        ],
      );
    }
    final ctrl = _controller!;
    final peakWash = theme.isDark ? 0.13 : 0.08;
    return RepaintBoundary(
      key: const ValueKey<String>('jump_arrival_highlight_active'),
      child: AnimatedBuilder(
        animation: ctrl,
        child: widget.child,
        builder: (_, child) {
          final strength = _envelope(ctrl.value);
          if (strength <= 0.001) return child!;
          final wash = railAccent.withValues(alpha: peakWash * strength);
          final rail = railAccent.withValues(alpha: strength);
          return Stack(
            children: [
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: wash,
                      borderRadius: const BorderRadius.all(
                        Radius.circular(BistreRadius.r6),
                      ),
                    ),
                  ),
                ),
              ),
              child!,
              PositionedDirectional(
                start: 0,
                top: 4,
                bottom: 4,
                width: 2.5,
                child: IgnorePointer(child: ColoredBox(color: rail)),
              ),
            ],
          );
        },
      ),
    );
  }
}
