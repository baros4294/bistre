import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';

/// Pure-core summary projection for [SharedTodoLedgerBar].
final class TodoLedgerSummary {
  const TodoLedgerSummary({
    required this.done,
    required this.total,
    required this.allDone,
    required this.progress,
    required this.headline,
  });

  factory TodoLedgerSummary.fromTodos(List<EngineTodoItemRecord> todos) {
    final active = [
      for (final t in todos)
        if (!t.isCancelled) t,
    ];
    final total = active.isEmpty ? todos.length : active.length;
    final done = active.where((t) => t.isCompleted).length;
    final headline =
        todos.where((t) => t.isInProgress).firstOrNull ??
        todos.where((t) => t.isPending).firstOrNull ??
        todos.last;
    return TodoLedgerSummary(
      done: done,
      total: total,
      allDone: total > 0 && done == total,
      progress: total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0,
      headline: headline,
    );
  }

  final int done, total;
  final bool allDone;
  final double progress;
  final EngineTodoItemRecord headline;
}

/// Critically damped GPU-composited VSYNC completion and status glyph for todo items.
class TodoStatusGlyph extends StatefulWidget {
  const TodoStatusGlyph({
    super.key,
    required this.status,
    required this.color,
    required this.reduceMotionOverride,
  });

  final String status;
  final Color color;
  final bool reduceMotionOverride;

  @override
  State<TodoStatusGlyph> createState() => _TodoStatusGlyphState();
}

class _TodoStatusGlyphState extends State<TodoStatusGlyph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
    value: 1.0,
  );
  late final Animation<double> _scale = Tween(
    begin: 0.84,
    end: 1.0,
  ).animate(CurvedAnimation(parent: _pop, curve: BistreMotion.easeOut));

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_pop.isAnimating && _reduced)
      _pop
        ..stop()
        ..value = 1.0;
  }

  @override
  void didUpdateWidget(covariant TodoStatusGlyph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status && widget.status == 'completed') {
      if (_reduced) {
        _pop.value = 1.0;
      } else {
        unawaited(_pop.forward(from: 0.0));
      }
    }
  }

  @override
  void dispose() {
    _pop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.color;
    final glyph = switch (widget.status) {
      'completed' || 'pending_header' => BistreUiIcon.check.glyph(13, c),
      'in_progress' => SizedBox.square(
        dimension: 13,
        child: Center(
          child: Container(
            padding: const EdgeInsetsDirectional.all(2.5),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: c.withValues(alpha: 0.20),
            ),
            child: SizedBox.square(
              dimension: 6,
              child: DecoratedBox(
                decoration: BoxDecoration(shape: BoxShape.circle, color: c),
              ),
            ),
          ),
        ),
      ),
      'cancelled' => BistreUiIcon.close.glyph(13, c),
      _ => Padding(
        padding: const EdgeInsetsDirectional.all(2.5),
        child: SizedBox.square(
          dimension: 8,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: c, width: 1.5),
            ),
          ),
        ),
      ),
    };
    if (widget.status != 'completed' || _reduced) return glyph;
    return ScaleTransition(
      scale: _scale,
      child: FadeTransition(opacity: _pop, child: glyph),
    );
  }
}

/// 60/120 Hz VSYNC rounded hairline progress bar painted in a single [RepaintBoundary].
class TodoAnimatedProgressBar extends StatefulWidget {
  const TodoAnimatedProgressBar({
    super.key,
    required this.progress,
    required this.color,
    required this.trackColor,
    required this.trackBorderColor,
    required this.reduceMotionOverride,
  });

  final double progress;
  final Color color, trackColor, trackBorderColor;
  final bool reduceMotionOverride;

  @override
  State<TodoAnimatedProgressBar> createState() =>
      _TodoAnimatedProgressBarState();
}

class _TodoAnimatedProgressBarState extends State<TodoAnimatedProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: BistreMotion.progressStep,
    value: 1.0,
  );
  late double _from = widget.progress, _to = widget.progress;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ctrl.isAnimating && _reduced) {
      _from = _to;
      _ctrl
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant TodoAnimatedProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = widget.progress.clamp(0.0, 1.0);
    if ((target - _to).abs() <= 0.0001) return;
    if (_reduced) {
      _ctrl
        ..stop()
        ..value = 1.0;
      _from = _to = target;
      return;
    }
    _from = _from + (_to - _from) * BistreMotion.easeOut.transform(_ctrl.value);
    _to = target;
    unawaited(_ctrl.forward(from: 0.0));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 6,
    width: double.infinity,
    child: RepaintBoundary(
      child: CustomPaint(
        key: const Key('shared_todo_progress_bar'),
        painter: TodoProgressPainter(
          animation: _ctrl,
          from: _from,
          to: _to,
          color: widget.color,
          trackColor: widget.trackColor,
          trackBorderColor: widget.trackBorderColor,
          isRtl: Directionality.of(context) == TextDirection.rtl,
        ),
      ),
    ),
  );
}

/// Custom painter for the Shared Todo Ledger progress bar (visible for testing).
@visibleForTesting
class TodoProgressPainter extends CustomPainter {
  TodoProgressPainter({
    required this.animation,
    required this.from,
    required this.to,
    required this.color,
    required this.trackColor,
    required this.trackBorderColor,
    required this.isRtl,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final double from, to;
  final Color color, trackColor, trackBorderColor;
  final bool isRtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    const ruleH = 2.5, radius = Radius.circular(ruleH * 0.5);
    final top = (size.height - ruleH) * 0.5;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(0, top, size.width, ruleH), radius),
      Paint()..color = trackColor,
    );
    final frac =
        (from + (to - from) * BistreMotion.easeOut.transform(animation.value))
            .clamp(0.0, 1.0);
    if (frac <= 0.0) return;
    final fillW = math.min(size.width, math.max(ruleH * 2, size.width * frac));
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(isRtl ? size.width - fillW : 0.0, top, fillW, ruleH),
        radius,
      ),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(TodoProgressPainter old) =>
      old.from != from ||
      old.to != to ||
      old.color != color ||
      old.trackColor != trackColor ||
      old.trackBorderColor != trackBorderColor ||
      old.isRtl != isRtl ||
      old.animation != animation;
}
