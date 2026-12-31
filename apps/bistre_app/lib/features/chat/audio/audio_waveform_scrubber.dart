import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_focus_ring.dart';
import '../../../design/motion/disclosure_reveal.dart'
    show CriticallyDampedSpringSimulation;
import '../../../design/theme/bistre_theme.dart';
import 'audio_waveform_geometry.dart';

export 'audio_waveform_geometry.dart';

/// Precision 16 ms VSYNC waveform timeline scrubber inside a [RepaintBoundary].
class AudioWaveformScrubber extends StatefulWidget {
  const AudioWaveformScrubber({
    super.key,
    required this.position,
    required this.duration,
    required this.bars,
    required this.playedColor,
    required this.unplayedColor,
    required this.axisColor,
    required this.playheadColor,
    required this.semanticsLabel,
    required this.onSeek,
    this.positionListenable,
    this.onHoverPositionChanged,
    this.onTogglePlayPause,
    this.reduceMotionOverride = false,
    this.highContrast = false,
    this.height = 32.0,
  });

  final Duration position, duration;
  final ValueListenable<Duration>? positionListenable;
  final List<double> bars;
  final Color playedColor, unplayedColor, axisColor, playheadColor;
  final String semanticsLabel;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<Duration?>? onHoverPositionChanged;
  final VoidCallback? onTogglePlayPause;
  final bool reduceMotionOverride, highContrast;
  final double height;

  @override
  State<AudioWaveformScrubber> createState() => _AudioWaveformScrubberState();
}

class _AudioWaveformScrubberState extends State<AudioWaveformScrubber>
    with TickerProviderStateMixin {
  final FocusNode _focusNode = FocusNode(debugLabel: 'audio_waveform_scrubber');
  late final AnimationController _progressCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.hover,
  );
  late final AnimationController _emphasisCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.open,
  );
  final ValueNotifier<double?> _hoverCtrl = ValueNotifier<double?>(null);

  bool _hovered = false, _dragging = false, _focused = false;
  double _lastWidth = 0.0;

  Duration get _pos => widget.positionListenable?.value ?? widget.position;

  bool get _reduced =>
      BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      ) ||
      BistreTheme.of(context).reducedEffects;

  @override
  void initState() {
    super.initState();
    _progressCtrl.value = audioProgressFraction(_pos, widget.duration);
    widget.positionListenable?.addListener(_onPositionChanged);
  }

  @override
  void didUpdateWidget(covariant AudioWaveformScrubber oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.positionListenable != widget.positionListenable) {
      oldWidget.positionListenable?.removeListener(_onPositionChanged);
      widget.positionListenable?.addListener(_onPositionChanged);
    }
    _syncProgress(snapImmediate: false);
  }

  @override
  void dispose() {
    widget.positionListenable?.removeListener(_onPositionChanged);
    _focusNode.dispose();
    _progressCtrl.dispose();
    _emphasisCtrl.dispose();
    _hoverCtrl.dispose();
    super.dispose();
  }

  void _onPositionChanged() {
    if (mounted) _syncProgress(snapImmediate: true);
  }

  void _drive(AnimationController ctrl, double target, {bool snap = false}) {
    if (snap || _reduced) {
      ctrl.stop();
      ctrl.value = target;
      return;
    }
    final desc = BistreMotion.disclosureSpring;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness * 1.35,
      mass: desc.mass,
      start: ctrl.value,
      end: target,
      velocity: ctrl.velocity,
      tolerance: BistreMotion.springTolerance,
    );
    ctrl.animateWith(sim).ignore();
  }

  void _syncProgress({required bool snapImmediate}) {
    final next = audioProgressFraction(_pos, widget.duration);
    if ((next - _progressCtrl.value).abs() < 0.0005) return;
    _drive(_progressCtrl, next, snap: snapImmediate || _dragging);
  }

  void _syncEmphasis() {
    if (mounted) {
      _drive(_emphasisCtrl, (_hovered || _dragging || _focused) ? 1.0 : 0.0);
    }
  }

  double _fractionForDx(double dx) =>
      _lastWidth <= 0 ? 0.0 : (dx / _lastWidth).clamp(0.0, 1.0);

  void _seekToFraction(double fraction) {
    final clamped = fraction.clamp(0.0, 1.0);
    _progressCtrl.value = clamped;
    widget.onSeek(audioDurationForFraction(clamped, widget.duration));
  }

  void _stepSeek(int dir, {required bool fine}) {
    final next = stepAudioPosition(_pos, widget.duration, dir, fine: fine);
    if (_reduced) {
      _progressCtrl.value = audioProgressFraction(next, widget.duration);
    }
    widget.onSeek(next);
  }

  void _seekAt(double dx, {bool focus = false, bool hover = false}) {
    if (focus) _focusNode.requestFocus();
    _seekToFraction(_fractionForDx(dx));
    if (hover) _updateHover(dx);
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final fine = HardwareKeyboard.instance.isShiftPressed;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        _stepSeek(-1, fine: fine);
      case LogicalKeyboardKey.arrowRight:
        _stepSeek(1, fine: fine);
      case LogicalKeyboardKey.home:
        _seekToFraction(0.0);
      case LogicalKeyboardKey.end:
        _seekToFraction(1.0);
      case LogicalKeyboardKey.space || LogicalKeyboardKey.enter:
        widget.onTogglePlayPause?.call();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _updateHover(double? dx) {
    if (!mounted) return;
    final next = dx == null ? null : _fractionForDx(dx);
    if (next == _hoverCtrl.value) return;
    _hoverCtrl.value = next;
    widget.onHoverPositionChanged?.call(
      next == null ? null : audioDurationForFraction(next, widget.duration),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final pos = _pos;
    final durText = formatAudioTimecode(widget.duration);
    void setDragging(bool active) {
      _dragging = active;
      _syncEmphasis();
    }

    void setHover(bool active, [double? dx]) {
      _hovered = active;
      _syncEmphasis();
      _updateHover(dx);
    }

    return Directionality(
      textDirection: TextDirection.ltr,
      child: Semantics(
        slider: true,
        label: widget.semanticsLabel,
        value: '${formatAudioTimecode(pos)} / $durText',
        increasedValue:
            '${formatAudioTimecode(stepAudioPosition(pos, widget.duration, 1))} / $durText',
        decreasedValue:
            '${formatAudioTimecode(stepAudioPosition(pos, widget.duration, -1))} / $durText',
        onIncrease: () => _stepSeek(1, fine: false),
        onDecrease: () => _stepSeek(-1, fine: false),
        child: Focus(
          focusNode: _focusNode,
          onFocusChange: (focused) {
            if (_focused == focused) return;
            setState(() => _focused = focused);
            _syncEmphasis();
          },
          onKeyEvent: _handleKey,
          child: BistreFocusRing(
            focused: _focused,
            borderRadius: BistreRadius.control,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (e) => setHover(true, e.localPosition.dx),
              onHover: (e) => _updateHover(e.localPosition.dx),
              onExit: (_) => setHover(false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) => _seekAt(d.localPosition.dx, focus: true),
                onHorizontalDragStart: (d) {
                  setDragging(true);
                  _seekAt(d.localPosition.dx, focus: true);
                },
                onHorizontalDragUpdate: (d) =>
                    _seekAt(d.localPosition.dx, hover: true),
                onHorizontalDragEnd: (_) => setDragging(false),
                onHorizontalDragCancel: () => setDragging(false),
                child: LayoutBuilder(
                  builder: (_, constraints) {
                    _lastWidth = constraints.maxWidth.isFinite
                        ? constraints.maxWidth
                        : 180.0;
                    return RepaintBoundary(
                      child: CustomPaint(
                        key: const Key('audio_waveform_scrubber_canvas'),
                        size: Size(_lastWidth, widget.height),
                        painter: AudioWaveformScrubberPainter(
                          repaint: Listenable.merge(<Listenable>[
                            _progressCtrl,
                            _emphasisCtrl,
                            _hoverCtrl,
                          ]),
                          progressValue: () => _progressCtrl.value,
                          emphasisValue: () => _emphasisCtrl.value,
                          hoverValue: () => _hoverCtrl.value,
                          bars: widget.bars,
                          playedColor: widget.playedColor,
                          unplayedColor: widget.unplayedColor,
                          axisColor: widget.axisColor,
                          playheadColor: widget.playheadColor,
                          highContrast:
                              widget.highContrast || theme.reducedEffects,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// GPU `CustomPainter` for [AudioWaveformScrubber] with zero `saveLayer`.
class AudioWaveformScrubberPainter extends CustomPainter {
  AudioWaveformScrubberPainter({
    required super.repaint,
    required this.progressValue,
    required this.emphasisValue,
    required this.hoverValue,
    required this.bars,
    required this.playedColor,
    required this.unplayedColor,
    required this.axisColor,
    required this.playheadColor,
    required this.highContrast,
  });

  final double Function() progressValue, emphasisValue;
  final double? Function() hoverValue;
  final List<double> bars;
  final Color playedColor, unplayedColor, axisColor, playheadColor;
  final bool highContrast;

  double? get hoverFraction => hoverValue();

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final progress = progressValue().clamp(0.0, 1.0);
    final emphasis = emphasisValue().clamp(0.0, 1.0);
    final hoverFraction = hoverValue();
    final m = computeAudioWaveformMetrics(
      width: size.width,
      height: size.height,
      sourceBarCount: bars.isEmpty ? 16 : bars.length,
      progress: progress,
      emphasis: emphasis,
      hoverFraction: hoverFraction,
    );
    canvas.drawLine(
      Offset(0, m.midY),
      Offset(size.width, m.midY),
      Paint()
        ..color = axisColor.withValues(
          alpha: highContrast ? 0.55 : (0.24 + 0.16 * emphasis),
        )
        ..strokeWidth = 1.0 + 0.5 * emphasis,
    );
    if (bars.isNotEmpty) {
      final barPaint = Paint();
      final barRadius = Radius.circular(m.barWidth * 0.5);
      for (var i = 0; i < m.barCount; i++) {
        final srcIdx = m.barCount == bars.length || m.barCount <= 1
            ? i
            : ((i * (bars.length - 1)) / (m.barCount - 1)).round();
        final h = math.max(
          m.barWidth + 1.0,
          m.maxBarHeight * bars[srcIdx].clamp(0.16, 1.0),
        );
        final left = i * (m.barWidth + m.gap);
        final center = (left + m.barWidth * 0.5) / size.width;
        final hovered =
            hoverFraction != null &&
            ((center > progress && center <= hoverFraction) ||
                (center < progress && center >= hoverFraction));
        barPaint.color = center <= progress
            ? playedColor
            : hovered
            ? playedColor.withValues(
                alpha: highContrast ? 0.88 : (0.42 + 0.24 * emphasis),
              )
            : unplayedColor;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, m.midY - h * 0.5, m.barWidth, h),
            barRadius,
          ),
          barPaint,
        );
      }
    }
    if (m.hoverX case final hx?) {
      canvas.drawLine(
        Offset(hx, 3.0),
        Offset(hx, size.height - 3.0),
        Paint()
          ..color = playheadColor.withValues(
            alpha: highContrast ? 0.78 : (0.36 + 0.22 * emphasis),
          )
          ..strokeWidth = 1.0,
      );
    }
    final headPaint = Paint()..color = playheadColor;
    final topInset = m.capRadius > 0.2 ? 2.5 : 1.5;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          m.playheadX - m.needleWidth * 0.5,
          topInset,
          m.needleWidth,
          size.height - topInset * 2,
        ),
        Radius.circular(m.needleWidth * 0.5),
      ),
      headPaint,
    );
    if (m.capRadius > 0.2) {
      canvas.drawCircle(Offset(m.playheadX, topInset), m.capRadius, headPaint);
      canvas.drawCircle(
        Offset(m.playheadX, size.height - topInset),
        m.capRadius,
        headPaint,
      );
    }
  }

  @override
  bool shouldRepaint(AudioWaveformScrubberPainter old) =>
      old.bars != bars ||
      old.playedColor != playedColor ||
      old.unplayedColor != unplayedColor ||
      old.axisColor != axisColor ||
      old.playheadColor != playheadColor ||
      old.highContrast != highContrast;
}
