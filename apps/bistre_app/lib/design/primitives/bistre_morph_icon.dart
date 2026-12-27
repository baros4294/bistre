import 'dart:async';

import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';

/// GPU-composited VSYNC icon morph for stateful glyph transitions (such as
/// pin/unpin, send/queue/stop, theme sun/moon, or copy/check).
///
/// Runs a subtle 120 ms scale + fade arrival inside a [RepaintBoundary] only
/// when [icon] changes, with zero idle tickers when settled, zero `saveLayer`,
/// and instant 0 ms snapping under reduced motion.
class BistreMorphIcon extends StatefulWidget {
  const BistreMorphIcon(
    this.icon, {
    super.key,
    this.size = 16,
    this.color,
    this.semanticsLabel = '',
    this.reduceMotionOverride = false,
  });

  final BistreUiIcon icon;
  final double size;
  final Color? color;
  final String semanticsLabel;
  final bool reduceMotionOverride;

  @override
  State<BistreMorphIcon> createState() => _BistreMorphIconState();
}

class _BistreMorphIconState extends State<BistreMorphIcon>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curve;
  Animation<double>? _scale;
  Animation<double>? _fade;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl != null &&
        _ctrl!.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _ctrl!
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant BistreMorphIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.icon == widget.icon) return;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _ctrl?.stop();
      _ctrl?.value = 1.0;
      return;
    }
    var ctrl = _ctrl;
    if (ctrl == null) {
      ctrl = _ctrl = AnimationController(
        vsync: this,
        duration: BistreMotion.micro,
      )..addStatusListener(_onStatus);
      _curve = CurvedAnimation(parent: ctrl, curve: BistreMotion.easeOut);
      _scale = Tween<double>(begin: 0.78, end: 1.0).animate(_curve!);
      _fade = Tween<double>(begin: 0.45, end: 1.0).animate(_curve!);
    }
    ctrl.duration = BistreMotion.micro;
    unawaited(ctrl.forward(from: 0.0));
  }

  void _onStatus(AnimationStatus status) {
    if (mounted && status == AnimationStatus.completed) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _curve?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final glyph = BistreIcon(
      widget.icon,
      size: widget.size,
      color: widget.color,
      semanticsLabel: widget.semanticsLabel,
    );
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final animating = !reduced && (_ctrl?.isAnimating ?? false);
    if (!animating || _scale == null || _fade == null) return glyph;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _fade!,
        child: ScaleTransition(scale: _scale!, child: glyph),
      ),
    );
  }
}
