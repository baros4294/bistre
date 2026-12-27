import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_focus_ring.dart';
import '../../../design/theme/bistre_theme.dart';

/// Standard keyboard seek step (`5 s`) and fine Shift-modified seek step (`1 s`).
const Duration kAudioSeekStep = Duration(seconds: 5);
const Duration kAudioFineSeekStep = Duration(seconds: 1);

/// Formats [duration] as tabular `MM:SS` (or `H:MM:SS` when >= 1 hour).
String formatAudioTimecode(Duration duration) {
  final totalSeconds = duration.isNegative ? 0 : duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final mins = ((totalSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
  final secs = (totalSeconds % 60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mins:$secs' : '$mins:$secs';
}

/// Derives a deterministic, speech-envelope acoustic bar profile in `[0.18, 1.0]`
/// from an attachment seed when decoded PCM peaks are not yet available.
List<double> deriveAudioWaveformBars(String seed, {int count = 44}) {
  var hash = 2166136261;
  for (var i = 0; i < seed.length; i++) {
    hash ^= seed.codeUnitAt(i);
    hash = (hash * 16777619) & 0x7fffffff;
  }
  return List<double>.generate(count, (i) {
    final t = count > 1 ? i / (count - 1) : 0.5;
    final edgeFade = 0.45 + 0.55 * math.sin(t * math.pi);
    final phrase = 0.65 + 0.35 * math.sin(t * math.pi * 3.5 + (hash % 7) * 0.4);
    hash = (hash * 1103515245 + 12345) & 0x7fffffff;
    final jitter = ((hash >> 16) & 0x3ff) / 1023.0;
    return (0.18 + 0.82 * edgeFade * phrase * (0.42 + 0.58 * jitter)).clamp(
      0.18,
      1.0,
    );
  }, growable: false);
}

/// Precision `16 ms` VSYNC editorial waveform timeline scrubber.
///
/// Renders played/unplayed acoustic bars, a crisp vertical playhead needle, and
/// a pointer hover preview hairline inside a [RepaintBoundary] with zero
/// `saveLayer`. Supports pointer drag, keyboard Left/Right (`5 s` / `1 s` with
/// Shift), Home/End, Space/Enter, and full slider semantics.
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
    this.onHoverPositionChanged,
    this.onTogglePlayPause,
    this.reduceMotionOverride = false,
    this.highContrast = false,
    this.height = 30.0,
  });

  final Duration position, duration;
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
    duration: const Duration(milliseconds: 96),
  );
  late final AnimationController _emphasisCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 140),
  );

  bool _hovered = false, _dragging = false, _focused = false;
  double? _hoverFraction;
  double _lastWidth = 0.0;

  double get _targetFraction {
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs <= 0) return 0.0;
    return (widget.position.inMilliseconds / totalMs).clamp(0.0, 1.0);
  }

  bool get _reduced =>
      BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      ) ||
      BistreTheme.of(context).reducedEffects;

  @override
  void initState() {
    super.initState();
    _progressCtrl.value = _targetFraction;
  }

  @override
  void didUpdateWidget(covariant AudioWaveformScrubber oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _targetFraction;
    if ((next - _progressCtrl.value).abs() < 0.0005) return;
    if (_dragging || _reduced) {
      _progressCtrl.value = next;
    } else {
      _progressCtrl.animateTo(next, curve: Curves.easeOutCubic).ignore();
    }
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _progressCtrl.dispose();
    _emphasisCtrl.dispose();
    super.dispose();
  }

  void _syncEmphasis() {
    if (!mounted) return;
    final target = (_hovered || _dragging || _focused) ? 1.0 : 0.0;
    if (_reduced) {
      _emphasisCtrl.value = target;
    } else {
      _emphasisCtrl.animateTo(target, curve: Curves.easeOutCubic).ignore();
    }
  }

  Duration _durationAt(double fraction) {
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs <= 0) return Duration.zero;
    return Duration(milliseconds: (fraction.clamp(0.0, 1.0) * totalMs).round());
  }

  double _fractionForDx(double dx) {
    if (_lastWidth <= 0) return 0.0;
    return (dx / _lastWidth).clamp(0.0, 1.0);
  }

  void _seekToFraction(double fraction) {
    final clamped = fraction.clamp(0.0, 1.0);
    _progressCtrl.value = clamped;
    widget.onSeek(_durationAt(clamped));
  }

  void _stepSeek(int direction, {required bool fine}) {
    final step = fine ? kAudioFineSeekStep : kAudioSeekStep;
    final nextMs =
        (widget.position.inMilliseconds + direction * step.inMilliseconds)
            .clamp(0, math.max(0, widget.duration.inMilliseconds))
            .toInt();
    final next = Duration(milliseconds: nextMs);
    if (_reduced) {
      final totalMs = widget.duration.inMilliseconds;
      _progressCtrl.value = totalMs > 0 ? nextMs / totalMs : 0.0;
    }
    widget.onSeek(next);
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final fine = HardwareKeyboard.instance.isShiftPressed;
    if (key == LogicalKeyboardKey.arrowLeft) {
      _stepSeek(-1, fine: fine);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _stepSeek(1, fine: fine);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _seekToFraction(0.0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _seekToFraction(1.0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.enter) {
      widget.onTogglePlayPause?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _updateHover(double? dx) {
    if (!mounted) return;
    final next = dx == null ? null : _fractionForDx(dx);
    if (next == _hoverFraction) return;
    setState(() => _hoverFraction = next);
    widget.onHoverPositionChanged?.call(
      next == null ? null : _durationAt(next),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final posText = formatAudioTimecode(widget.position);
    final durText = formatAudioTimecode(widget.duration);
    final incPos = formatAudioTimecode(
      Duration(
        milliseconds: math.min(
          widget.duration.inMilliseconds,
          widget.position.inMilliseconds + kAudioSeekStep.inMilliseconds,
        ),
      ),
    );
    final decPos = formatAudioTimecode(
      Duration(
        milliseconds: math.max(
          0,
          widget.position.inMilliseconds - kAudioSeekStep.inMilliseconds,
        ),
      ),
    );

    return Directionality(
      textDirection: TextDirection.ltr,
      child: Semantics(
        slider: true,
        label: widget.semanticsLabel,
        value: '$posText / $durText',
        increasedValue: '$incPos / $durText',
        decreasedValue: '$decPos / $durText',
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
              onEnter: (e) {
                _hovered = true;
                _syncEmphasis();
                _updateHover(e.localPosition.dx);
              },
              onHover: (e) => _updateHover(e.localPosition.dx),
              onExit: (_) {
                _hovered = false;
                _syncEmphasis();
                _updateHover(null);
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) {
                  _focusNode.requestFocus();
                  _seekToFraction(_fractionForDx(d.localPosition.dx));
                },
                onHorizontalDragStart: (d) {
                  _focusNode.requestFocus();
                  _dragging = true;
                  _syncEmphasis();
                  _seekToFraction(_fractionForDx(d.localPosition.dx));
                },
                onHorizontalDragUpdate: (d) {
                  final frac = _fractionForDx(d.localPosition.dx);
                  _seekToFraction(frac);
                  _updateHover(d.localPosition.dx);
                },
                onHorizontalDragEnd: (_) {
                  _dragging = false;
                  _syncEmphasis();
                },
                onHorizontalDragCancel: () {
                  _dragging = false;
                  _syncEmphasis();
                },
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
                          ]),
                          progressValue: () => _progressCtrl.value,
                          emphasisValue: () => _emphasisCtrl.value,
                          hoverFraction: _hoverFraction,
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

/// Pure GPU `CustomPainter` for [AudioWaveformScrubber] (zero `saveLayer`,
/// `size.isFinite` guarded, symmetric acoustic bars + VSYNC playhead needle).
class AudioWaveformScrubberPainter extends CustomPainter {
  AudioWaveformScrubberPainter({
    required super.repaint,
    required this.progressValue,
    required this.emphasisValue,
    required this.hoverFraction,
    required this.bars,
    required this.playedColor,
    required this.unplayedColor,
    required this.axisColor,
    required this.playheadColor,
    required this.highContrast,
  });

  final double Function() progressValue;
  final double Function() emphasisValue;
  final double? hoverFraction;
  final List<double> bars;
  final Color playedColor, unplayedColor, axisColor, playheadColor;
  final bool highContrast;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty || bars.isEmpty) return;
    final progress = progressValue().clamp(0.0, 1.0);
    final emphasis = emphasisValue().clamp(0.0, 1.0);
    final midY = size.height * 0.5;
    final playheadX = (progress * size.width).clamp(1.0, size.width - 1.0);

    // 1 px editorial center axis thickening gently to 1.5 px during scrub focus.
    final axisPaint = Paint()
      ..color = axisColor.withValues(
        alpha: highContrast ? 0.55 : (0.24 + 0.16 * emphasis),
      )
      ..strokeWidth = 1.0 + 0.5 * emphasis;
    canvas.drawLine(Offset(0, midY), Offset(size.width, midY), axisPaint);

    final targetCount = (size.width / 5.2).floor().clamp(16, bars.length);
    final barW = (size.width / (targetCount * 2.1 - 1)).clamp(1.6, 2.0);
    final gap = targetCount > 1
        ? (size.width - barW * targetCount) / (targetCount - 1)
        : 0.0;
    final maxBarH = size.height - 6.0;
    final barPaint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < targetCount; i++) {
      final srcIdx = targetCount == bars.length
          ? i
          : ((i * (bars.length - 1)) / (targetCount - 1)).round();
      final amp = bars[srcIdx].clamp(0.16, 1.0);
      final h = math.max(barW + 1.0, maxBarH * amp);
      final left = i * (barW + gap);
      final centerNorm = (left + barW * 0.5) / size.width;
      final isPlayed = centerNorm <= progress;
      final inHoverRange =
          hoverFraction != null &&
          ((centerNorm > progress && centerNorm <= hoverFraction!) ||
              (centerNorm < progress && centerNorm >= hoverFraction!));

      if (isPlayed) {
        barPaint.color = playedColor;
      } else if (inHoverRange) {
        barPaint.color = playedColor.withValues(
          alpha: highContrast ? 0.85 : 0.45,
        );
      } else {
        barPaint.color = unplayedColor;
      }

      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, midY - h * 0.5, barW, h),
          Radius.circular(barW * 0.5),
        ),
        barPaint,
      );
    }

    if (hoverFraction case final hover?) {
      final hoverX = (hover * size.width).clamp(0.5, size.width - 0.5);
      final hoverPaint = Paint()
        ..color = playheadColor.withValues(alpha: highContrast ? 0.72 : 0.42)
        ..strokeWidth = 1.0;
      canvas.drawLine(
        Offset(hoverX, 3.0),
        Offset(hoverX, size.height - 3.0),
        hoverPaint,
      );
    }

    // Crisp VSYNC playhead needle (1.6..2.0 px) with tactile scrub-rail emphasis.
    final needleW = 1.6 + 0.4 * emphasis;
    final needlePaint = Paint()
      ..color = playheadColor
      ..style = PaintingStyle.fill;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          playheadX - needleW * 0.5,
          1.5,
          needleW,
          size.height - 3.0,
        ),
        Radius.circular(needleW * 0.5),
      ),
      needlePaint,
    );
  }

  @override
  bool shouldRepaint(AudioWaveformScrubberPainter old) =>
      old.hoverFraction != hoverFraction ||
      old.bars != bars ||
      old.playedColor != playedColor ||
      old.unplayedColor != unplayedColor ||
      old.axisColor != axisColor ||
      old.playheadColor != playheadColor ||
      old.highContrast != highContrast;
}
