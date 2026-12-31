import 'dart:math' as math;

/// Standard keyboard seek step (5 s) and Shift-modified fine seek step (1 s).
const Duration kAudioSeekStep = Duration(seconds: 5);
const Duration kAudioFineSeekStep = Duration(seconds: 1);

/// Supported playback speed steps for Bistre's vertical speed selector.
const List<double> kAudioPlaybackSpeeds = <double>[0.75, 1.0, 1.25, 1.5, 2.0];

/// Formats [duration] as tabular `MM:SS` (or `H:MM:SS` when >= 1 hour).
String formatAudioTimecode(Duration duration) {
  final totalSeconds = duration.isNegative ? 0 : duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final mins = ((totalSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
  final secs = (totalSeconds % 60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mins:$secs' : '$mins:$secs';
}

/// Formats a playback speed factor cleanly (e.g. `0.75x`, `1.0x`, `1.25x`).
String formatPlaybackSpeed(double speed) =>
    speed == speed.truncateToDouble() ||
        (speed * 10).truncateToDouble() == speed * 10
    ? '${speed.toStringAsFixed(1)}x'
    : '${speed.toStringAsFixed(2)}x';

/// Returns normalized playback progress in `[0.0, 1.0]`.
double audioProgressFraction(Duration position, Duration duration) {
  final totalMs = duration.inMilliseconds;
  return totalMs <= 0
      ? 0.0
      : (position.inMilliseconds / totalMs).clamp(0.0, 1.0);
}

/// Converts a normalized fraction in `[0.0, 1.0]` into a clamped [Duration].
Duration audioDurationForFraction(double fraction, Duration duration) {
  final totalMs = duration.inMilliseconds;
  return totalMs <= 0
      ? Duration.zero
      : Duration(milliseconds: (fraction.clamp(0.0, 1.0) * totalMs).round());
}

/// Steps [position] forward or backward by [kAudioSeekStep] or [kAudioFineSeekStep].
Duration stepAudioPosition(
  Duration position,
  Duration duration,
  int direction, {
  bool fine = false,
}) {
  final stepMs = (fine ? kAudioFineSeekStep : kAudioSeekStep).inMilliseconds;
  final nextMs = (position.inMilliseconds + direction * stepMs)
      .clamp(0, math.max(0, duration.inMilliseconds))
      .toInt();
  return Duration(milliseconds: nextMs);
}

/// Pure-core bar and playhead geometry for one waveform canvas frame.
typedef AudioWaveformMetrics = ({
  double midY,
  int barCount,
  double barWidth,
  double gap,
  double maxBarHeight,
  double playheadX,
  double needleWidth,
  double capRadius,
  double? hoverX,
});

/// Computes pure-core layout metrics for a finite waveform canvas.
AudioWaveformMetrics computeAudioWaveformMetrics({
  required double width,
  required double height,
  required int sourceBarCount,
  required double progress,
  required double emphasis,
  double? hoverFraction,
}) {
  final p = progress.clamp(0.0, 1.0);
  final e = emphasis.clamp(0.0, 1.0);
  final barCount = (width / 5.2)
      .floor()
      .clamp(math.min(16, sourceBarCount), sourceBarCount)
      .toInt();
  final barWidth = (width / (barCount * 2.0 - 1)).clamp(1.8, 2.4);
  final gap = barCount > 1
      ? (width - barWidth * barCount) / (barCount - 1)
      : 0.0;
  final playheadX = width > 2.0
      ? (p * width).clamp(1.0, width - 1.0)
      : width * 0.5;
  final double? hoverX = hoverFraction == null
      ? null
      : (hoverFraction.clamp(0.0, 1.0) * width)
            .clamp(0.5, math.max(0.5, width - 0.5))
            .toDouble();
  return (
    midY: height * 0.5,
    barCount: barCount,
    barWidth: barWidth,
    gap: gap,
    maxBarHeight: math.max(2.0, height - 6.0),
    playheadX: playheadX,
    needleWidth: 1.6 + 0.4 * e,
    capRadius: 2.2 * e,
    hoverX: hoverX,
  );
}
