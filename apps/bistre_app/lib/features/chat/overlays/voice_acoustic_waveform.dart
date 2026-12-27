import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';

/// Acoustic visual phase rendered by [VoiceAcousticWaveform].
enum VoiceAcousticPhase { connecting, listening, transcribing, paused, error }

/// Precision 60 fps VSYNC editorial acoustic waveform instrument.
///
/// Renders a centered hairline axis with symmetric rounded acoustic bars driven
/// via `CustomPainter(repaint: ...)` inside a [RepaintBoundary] (zero `saveLayer`,
/// zero build/layout work per frame). Reacts to live PCM RMS amplitude when
/// available, falls back to a refined multi-harmonic cadence during OS dictation,
/// smoothly interpolates energy across state transitions, and freezes cleanly to
/// a calm stepped silhouette under `reducedEffects` or `disableAnimations`.
class VoiceAcousticWaveform extends StatefulWidget {
  const VoiceAcousticWaveform({
    super.key,
    required this.phase,
    required this.color,
    required this.axisColor,
    required this.reduceMotionOverride,
    this.amplitudeListenable,
    this.highContrast = false,
    this.width = 40.0,
    this.height = 18.0,
    this.debugPreviewPhase,
  });

  final VoiceAcousticPhase phase;
  final Color color, axisColor;
  final bool reduceMotionOverride, highContrast;
  final ValueListenable<double>? amplitudeListenable;
  final double width, height;

  /// Optional deterministic normalized phase in `[0.0, 1.0]` for golden/MP4 tests.
  final double? debugPreviewPhase;

  @override
  State<VoiceAcousticWaveform> createState() => _VoiceAcousticWaveformState();
}

class _VoiceAcousticWaveformState extends State<VoiceAcousticWaveform>
    with TickerProviderStateMixin {
  late final AnimationController _phaseController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1280),
  );
  late final AnimationController _energyController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  late Listenable _repaintListenable;

  bool get _isAnimatedPhase =>
      widget.phase == VoiceAcousticPhase.listening ||
      widget.phase == VoiceAcousticPhase.connecting ||
      widget.phase == VoiceAcousticPhase.transcribing;

  @override
  void initState() {
    super.initState();
    _rebuildRepaintListenable();
    _energyController.value = _isAnimatedPhase ? 1.0 : 0.0;
  }

  void _rebuildRepaintListenable() {
    final amp = widget.amplitudeListenable;
    _repaintListenable = amp == null
        ? Listenable.merge(<Listenable>[_phaseController, _energyController])
        : Listenable.merge(<Listenable>[
            _phaseController,
            _energyController,
            amp,
          ]);
  }

  void _sync() {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final preview = widget.debugPreviewPhase;
    if (preview != null) {
      if (_phaseController.isAnimating) _phaseController.stop();
      _phaseController.value = preview.clamp(0.0, 1.0);
      _energyController.value = _isAnimatedPhase ? 1.0 : 0.0;
      return;
    }
    if (reduce || !_isAnimatedPhase) {
      if (_phaseController.isAnimating) _phaseController.stop();
      if (reduce) {
        _phaseController.value = 0.25;
        _energyController.value = 0.0;
      } else {
        _energyController.animateTo(0.0, curve: Curves.easeOutCubic).ignore();
      }
      return;
    }
    if (!_phaseController.isAnimating) {
      _phaseController.repeat().ignore();
    }
    _energyController.animateTo(1.0, curve: Curves.easeOutCubic).ignore();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant VoiceAcousticWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.amplitudeListenable != widget.amplitudeListenable) {
      _rebuildRepaintListenable();
    }
    _sync();
  }

  @override
  void dispose() {
    _phaseController.dispose();
    _energyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          key: const Key('voice_waveform_meter'),
          size: Size(widget.width, widget.height),
          painter: VoiceAcousticWaveformPainter(
            repaint: _repaintListenable,
            phaseValue: () => _phaseController.value,
            energyValue: () => _energyController.value,
            amplitudeValue: () => widget.amplitudeListenable?.value ?? 0.0,
            phase: widget.phase,
            color: widget.color,
            axisColor: widget.axisColor,
            reducedMotion: reduce,
            highContrast: widget.highContrast,
            isRtl: isRtl,
          ),
        ),
      ),
    );
  }
}

/// Pure `CustomPainter` for [VoiceAcousticWaveform] (zero `saveLayer`,
/// `size.isFinite` guarded, symmetric acoustic bars over a 1 px hairline axis).
class VoiceAcousticWaveformPainter extends CustomPainter {
  VoiceAcousticWaveformPainter({
    required super.repaint,
    required this.phaseValue,
    required this.energyValue,
    required this.amplitudeValue,
    required this.phase,
    required this.color,
    required this.axisColor,
    required this.reducedMotion,
    required this.highContrast,
    required this.isRtl,
  });

  static const _envelope9 = <double>[
    0.42,
    0.64,
    0.82,
    0.96,
    1.00,
    0.96,
    0.82,
    0.64,
    0.42,
  ];
  static const _rest9 = <double>[
    0.22,
    0.34,
    0.50,
    0.68,
    0.82,
    0.68,
    0.50,
    0.34,
    0.22,
  ];
  static const _staticListening9 = <double>[
    0.32,
    0.56,
    0.78,
    0.94,
    1.00,
    0.90,
    0.72,
    0.50,
    0.30,
  ];
  static const _transcribing9 = <double>[
    0.26,
    0.38,
    0.54,
    0.66,
    0.74,
    0.66,
    0.54,
    0.38,
    0.26,
  ];

  final double Function() phaseValue;
  final double Function() energyValue;
  final double Function() amplitudeValue;
  final VoiceAcousticPhase phase;
  final Color color, axisColor;
  final bool reducedMotion, highContrast, isRtl;

  int _barCountFor(double width) => width >= 36.0 ? 9 : 7;

  double _sampleProfile(List<double> profile9, int index, int count) {
    if (count == 9) return profile9[index];
    return profile9[index + 1];
  }

  double _barFraction(int i, int count, double t, double energy, double amp) {
    final env = _sampleProfile(_envelope9, i, count);
    final rest = _sampleProfile(_rest9, i, count);
    if (phase == VoiceAcousticPhase.error) {
      final center = (count - 1) * 0.5;
      return (i - center).abs() <= 1.0 ? 0.30 : 0.16;
    }
    if (reducedMotion) {
      return switch (phase) {
        VoiceAcousticPhase.listening => _sampleProfile(
          _staticListening9,
          i,
          count,
        ),
        VoiceAcousticPhase.connecting || VoiceAcousticPhase.transcribing =>
          _sampleProfile(_transcribing9, i, count),
        VoiceAcousticPhase.paused => rest,
        VoiceAcousticPhase.error => 0.22,
      };
    }
    final theta = t * math.pi * 2.0;
    final dirIdx = isRtl ? (count - 1 - i) : i;
    final double dynamicFrac;
    switch (phase) {
      case VoiceAcousticPhase.connecting:
        final wave = 0.5 + 0.5 * math.sin(theta - dirIdx * 0.65);
        dynamicFrac = (0.20 + 0.62 * wave * env).clamp(0.18, 0.90);
      case VoiceAcousticPhase.transcribing:
        final centerDist =
            ((i - (count - 1) * 0.5).abs()) / ((count - 1) * 0.5);
        final pulse = 0.5 + 0.5 * math.cos(theta - centerDist * 1.8);
        dynamicFrac = (0.24 + 0.52 * pulse * env).clamp(0.20, 0.82);
      case VoiceAcousticPhase.listening:
        final h1 = math.sin(theta + dirIdx * 0.85);
        final h2 = math.cos(theta * 0.5 + dirIdx * 1.35);
        final cadence = 0.5 + 0.5 * h1 * (0.72 + 0.28 * h2);
        final liveGain = amp > 0.02 ? (0.35 + 0.65 * amp) : 0.78;
        dynamicFrac = (0.22 + 0.78 * cadence * env * liveGain).clamp(0.20, 1.0);
      case VoiceAcousticPhase.paused:
      case VoiceAcousticPhase.error:
        dynamicFrac = rest;
    }
    return rest + (dynamicFrac - rest) * energy;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final count = _barCountFor(size.width);
    final midY = size.height * 0.5;

    // 1 px editorial center baseline axis.
    final axisPaint = Paint()
      ..color = axisColor.withValues(alpha: highContrast ? 0.42 : 0.22)
      ..strokeWidth = 1.0;
    canvas.drawLine(Offset(0, midY), Offset(size.width, midY), axisPaint);

    final barW = (size.width / (count * 2.35 - 1)).clamp(1.6, 2.0);
    final gap = count > 1 ? (size.width - barW * count) / (count - 1) : 0.0;
    final t = phaseValue();
    final energy = energyValue();
    final amp = amplitudeValue().clamp(0.0, 1.0);
    final barPaint = Paint()..style = PaintingStyle.fill;

    for (var i = 0; i < count; i++) {
      final frac = _barFraction(i, count, t, energy, amp);
      final h = math.max(barW * 1.4, size.height * frac);
      final left = i * (barW + gap);
      final top = midY - h * 0.5;
      final alphaFactor = highContrast
          ? 1.0
          : phase == VoiceAcousticPhase.error
          ? 0.88
          : (0.62 + 0.38 * frac).clamp(0.62, 1.0);
      barPaint.color = color.withValues(alpha: color.a * alphaFactor);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, top, barW, h),
          Radius.circular(barW * 0.5),
        ),
        barPaint,
      );
    }
  }

  @override
  bool shouldRepaint(VoiceAcousticWaveformPainter old) =>
      old.phase != phase ||
      old.color != color ||
      old.axisColor != axisColor ||
      old.reducedMotion != reducedMotion ||
      old.highContrast != highContrast ||
      old.isRtl != isRtl;
}

/// Tabular elapsed timer (`MM:SS` or `HH:MM:SS`) that ticks at 1 Hz only while a
/// voice session is active (zero idle polling when paused, transcribing, or stopped).
class VoiceElapsedReadout extends StatefulWidget {
  const VoiceElapsedReadout({
    super.key,
    required this.running,
    required this.color,
    this.sessionKey,
    this.debugElapsedSeconds,
  });

  final bool running;
  final Color color;
  final Object? sessionKey;
  final int? debugElapsedSeconds;

  static String formatDuration(int totalSeconds) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final hours = safe ~/ 3600;
    final mins = ((safe % 3600) ~/ 60).toString().padLeft(2, '0');
    final secs = (safe % 60).toString().padLeft(2, '0');
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:$mins:$secs';
    }
    return '$mins:$secs';
  }

  @override
  State<VoiceElapsedReadout> createState() => _VoiceElapsedReadoutState();
}

class _VoiceElapsedReadoutState extends State<VoiceElapsedReadout> {
  Timer? _ticker;
  int _seconds = 0;

  @override
  void initState() {
    super.initState();
    if (widget.running && widget.debugElapsedSeconds == null) _start();
  }

  @override
  void didUpdateWidget(covariant VoiceElapsedReadout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sessionKey != oldWidget.sessionKey) {
      _seconds = 0;
    }
    if (widget.debugElapsedSeconds != null) {
      _ticker?.cancel();
      _ticker = null;
      return;
    }
    if (widget.running == oldWidget.running) return;
    if (widget.running) {
      _start();
    } else {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  void _start() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _seconds++);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final displayed = widget.debugElapsedSeconds ?? _seconds;
    return ExcludeSemantics(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: InkText.caption(
          VoiceElapsedReadout.formatDuration(displayed),
          key: const Key('voice_elapsed_timer'),
          color: widget.color,
          fontWeight: FontWeight.w500,
          singleLine: true,
          tabularFigures: true,
        ),
      ),
    );
  }
}
