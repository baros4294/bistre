import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Compact, scannable DAG-anchored Shared Todo Ledger bar mounted above the
/// composer whenever the active branch has todo items.
class SharedTodoLedgerBar extends StatefulWidget {
  const SharedTodoLedgerBar({
    super.key,
    required this.todos,
    this.reduceMotionOverride = false,
  });

  final List<EngineTodoItemRecord> todos;
  final bool reduceMotionOverride;

  @override
  State<SharedTodoLedgerBar> createState() => _SharedTodoLedgerBarState();
}

class _SharedTodoLedgerBarState extends State<SharedTodoLedgerBar> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final todos = widget.todos;
    if (todos.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeTodos = [
      for (final t in todos)
        if (!t.isCancelled) t,
    ];
    final total = activeTodos.isEmpty ? todos.length : activeTodos.length;
    final done = activeTodos.where((t) => t.isCompleted).length;
    final headline =
        todos.where((t) => t.isInProgress).firstOrNull ??
        todos.where((t) => t.isPending).firstOrNull ??
        todos.last;
    final allDone = total > 0 && done == total;
    final progress = total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0;
    final statusColor = allDone ? theme.statusOk : theme.accentBrass;
    final progressColor = allDone ? theme.statusOk : theme.accentWax;
    final countArgs = <String, Object>{'done': done, 'total': total};
    final countFill = allDone
        ? BistreHsv.blendOver(
            theme.statusOk.withValues(alpha: theme.isDark ? 0.16 : 0.10),
            theme.bgSurface,
          )
        : theme.bgSurface;

    final availHeight = math.max(
      0.0,
      MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical,
    );
    final listMaxHeight = (availHeight * 0.34).clamp(96.0, 320.0);

    return bistrePanel(
      theme.bgElevated,
      key: const Key('shared_todo_ledger_bar'),
      radius: BistreRadius.surface,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      child: bistreColumn([
        BistreInteractive(
          key: const Key('shared_todo_ledger_toggle'),
          semanticsLabel: l10n.t(L10nKey.chatTodoLedgerSemantics, countArgs),
          expanded: _expanded,
          onTap: () => setState(() => _expanded = !_expanded),
          builder: (_, hovered, _) => bistrePanel(
            hovered ? theme.hoverTint : null,
            radius: BistreRadius.card,
            padding: BistreSpacing.steb(12, 9, 10, 9),
            child: bistreColumn([
              bistreRow(
                [
                  _TodoStatusGlyph(
                    status: allDone ? 'completed' : 'pending_header',
                    color: statusColor,
                    reduceMotionOverride: widget.reduceMotionOverride,
                  ),
                  bistrePanel(
                    countFill,
                    radius: BistreRadius.full,
                    border: allDone
                        ? theme.statusOk.withValues(alpha: 0.36)
                        : theme.borderHairline,
                    padding: BistreSpacing.xy(8, 2),
                    child: InkText.caption(
                      l10n.t(L10nKey.chatTodoLedgerBadge, countArgs),
                      color: allDone ? theme.statusOk : theme.inkSecondary,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                  ),
                  InkText.compact(
                    headline.title,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ).exp,
                  RepaintBoundary(
                    child: AnimatedRotation(
                      turns: _expanded ? 0.5 : 0.0,
                      duration: BistreMotion.microDuration(
                        context,
                        reduceMotionOverride: widget.reduceMotionOverride,
                      ),
                      curve: BistreMotion.easeOut,
                      child: BistreUiIcon.chevronDown.glyph(14, theme.inkMuted),
                    ),
                  ),
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
              const SizedBox(height: 7),
              _TodoAnimatedProgressBar(
                progress: progress,
                color: progressColor,
                trackColor: theme.contextRingTrack,
                trackBorderColor: theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
                reduceMotionOverride: widget.reduceMotionOverride,
              ),
            ]),
          ),
        ),
        DisclosureReveal(
          open: _expanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: bistreColumn([
            const FolioDivider(),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: listMaxHeight),
              child: ClipRRect(
                borderRadius: BistreRadius.card,
                child: ScrollEdgeFade.singleChild(
                  fadeColor: theme.bgElevated,
                  padding: BistreSpacing.xy(BistreSpacing.s12, 10),
                  child: bistreColumn([
                    for (final todo in todos) _buildTodoRow(theme, todo),
                  ], spacing: BistreSpacing.s8),
                ),
              ),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _buildTodoRow(BistreThemeData theme, EngineTodoItemRecord todo) {
    final muted = todo.isCompleted || todo.isCancelled;
    final active = todo.isInProgress;
    final row = bistreRow(
      [
        BistreSpacing.only(t: 2).pad(
          _TodoStatusGlyph(
            key: ValueKey<String>('todo_glyph_${todo.id}'),
            status: todo.status,
            color: todo.isCompleted
                ? theme.statusOk
                : active
                ? theme.accentBrass
                : theme.inkMuted,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
        ),
        bistreColumn(
          [
            InkText.compact(
              todo.title,
              maxLines: 2,
              color: muted ? theme.inkMuted : theme.inkPrimary,
              fontWeight: active ? FontWeight.w500 : null,
            ),
            if (todo.details.trim().isNotEmpty)
              InkText.caption(
                todo.details.trim(),
                color: theme.inkMuted,
                maxLines: 2,
              ),
            if (todo.proofLinks.isNotEmpty)
              BistreSpacing.only(t: 3).pad(
                bistreWrap(
                  [
                    for (final link in todo.proofLinks)
                      bistrePanel(
                        theme.bgSurface,
                        radius: BistreRadius.full,
                        border: theme.borderHairline,
                        padding: BistreSpacing.xy(8, 2),
                        child: InkText.caption(
                          '${link.kind}: ${link.displayLabel}',
                          color: theme.inkSecondary,
                          singleLine: true,
                        ),
                      ),
                  ],
                  spacing: BistreSpacing.s4,
                  runSpacing: BistreSpacing.s4,
                ),
              ),
          ],
          spacing: 3,
          start: true,
        ).exp,
      ],
      spacing: BistreSpacing.s8,
      crossAxisAlignment: CrossAxisAlignment.start,
      max: true,
    );
    if (!active) return BistreSpacing.xy(8, 2).pad(row);
    return bistrePanel(
      theme.reducedEffects
          ? theme.bgSurface
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.12 : 0.07),
      radius: BistreRadius.control,
      border: theme.reducedEffects
          ? theme.accentBrass
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.28 : 0.22),
      padding: BistreSpacing.xy(8, 6),
      child: row,
    );
  }
}

/// GPU-composited VSYNC check-completion and live-activity glyph for Shared Todo items.
/// Plays a crisp scale+fade arrival when transitioning to `completed` and snaps instantly
/// under `reducedEffects` / `MediaQuery.disableAnimations`.
class _TodoStatusGlyph extends StatefulWidget {
  const _TodoStatusGlyph({
    super.key,
    required this.status,
    required this.color,
    required this.reduceMotionOverride,
  });

  final String status;
  final Color color;
  final bool reduceMotionOverride;

  @override
  State<_TodoStatusGlyph> createState() => _TodoStatusGlyphState();
}

class _TodoStatusGlyphState extends State<_TodoStatusGlyph>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
    value: 1.0,
  );
  late final Animation<double> _scale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 0.72,
        end: 1.12,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 60,
    ),
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 1.12,
        end: 1.0,
      ).chain(CurveTween(curve: Curves.easeInOut)),
      weight: 40,
    ),
  ]).animate(_pop);

  @override
  void didUpdateWidget(covariant _TodoStatusGlyph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status && widget.status == 'completed') {
      final reduce = BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
      if (reduce) {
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
    final glyph = switch (widget.status) {
      'completed' ||
      'pending_header' => BistreUiIcon.check.glyph(13, widget.color),
      'in_progress' => Container(
        width: 11,
        height: 11,
        margin: const EdgeInsetsDirectional.all(1),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: widget.color.withValues(alpha: 0.20),
        ),
        child: Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.color,
          ),
        ),
      ),
      'cancelled' => BistreUiIcon.close.glyph(13, widget.color),
      _ => Container(
        width: 8,
        height: 8,
        margin: const EdgeInsetsDirectional.all(2.5),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: widget.color, width: 1.5),
        ),
      ),
    };
    if (widget.status != 'completed' ||
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      return glyph;
    }
    return ScaleTransition(
      scale: _scale,
      child: FadeTransition(opacity: _pop, child: glyph),
    );
  }
}

/// 60/120 Hz VSYNC rounded hairline progress bar painted in a single `RepaintBoundary`
/// (zero `saveLayer`, `size.isFinite` guarded, RTL-aware, instant under reduced motion).
class _TodoAnimatedProgressBar extends StatefulWidget {
  const _TodoAnimatedProgressBar({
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
  State<_TodoAnimatedProgressBar> createState() =>
      _TodoAnimatedProgressBarState();
}

class _TodoAnimatedProgressBarState extends State<_TodoAnimatedProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: BistreMotion.progressStep,
    value: 1.0,
  );
  late double _from = widget.progress, _to = widget.progress;

  @override
  void didUpdateWidget(covariant _TodoAnimatedProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = widget.progress.clamp(0.0, 1.0);
    if ((target - _to).abs() <= 0.0001) return;
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce) {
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
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return SizedBox(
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
            isRtl: isRtl,
          ),
        ),
      ),
    );
  }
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
    final radius = Radius.circular(size.height * 0.5);
    final trackRect = Offset.zero & size;
    canvas.drawRRect(
      RRect.fromRectAndRadius(trackRect, radius),
      Paint()..color = trackColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(trackRect.deflate(0.5), radius),
      Paint()
        ..color = trackBorderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0,
    );
    final frac =
        (from + (to - from) * BistreMotion.easeOut.transform(animation.value))
            .clamp(0.0, 1.0);
    if (frac <= 0.0) return;
    final fillW = math.min(
      size.width,
      math.max(size.height, size.width * frac),
    );
    final left = isRtl ? size.width - fillW : 0.0;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left, 0, fillW, size.height),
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
