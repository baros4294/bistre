import 'dart:math' as math;
import 'dart:typed_data';

import 'host_memory.dart' show BoundedByteLruCache;

/// Semantic audio cues for Bistre's notification palette.
enum NotificationCue {
  /// Warm rising open-fifth felt chime (G4 -> D5) for completed replies and preview.
  complete,

  /// Attentive soft marimba/felt-key rising fourth (E4 -> A4) for approval requests.
  approval,

  /// Restrained low muted double-tap (E4 -> C4) for failed background runs.
  failure,

  /// Short soft felt-key tap (D5 with warm D4 body) for subtle confirmation.
  confirm,
}

final class _CueVoice {
  const _CueVoice({
    required this.startSec,
    required this.freqHz,
    required this.attackSec,
    required this.decaySec,
    required this.weight,
    required this.h2,
    required this.h3,
    this.onsetRatio = 0.0,
    this.onsetWeight = 0.0,
    this.onsetDecaySec = 0.016,
  });

  final double startSec, freqHz, attackSec, decaySec, weight, h2, h3;
  final double onsetRatio, onsetWeight, onsetDecaySec;
}

final class _CueSpec {
  const _CueSpec({
    required this.durationMs,
    required this.peakAmplitude,
    required this.fadeInSec,
    required this.fadeOutSec,
    required this.voices,
  });

  final int durationMs;
  final double peakAmplitude, fadeInSec, fadeOutSec;
  final List<_CueVoice> voices;
}

/// Synthesizes Bistre's notification cues as 16-bit mono PCM WAV.
///
/// Every cue uses soft harmonic synthesis with raised-cosine attack and release
/// envelopes, windowed DC-offset removal, and conservative headroom so playback
/// stays free of clicks, pops, or clipping. Cached once per cue in memory.
abstract final class CalmChime {
  static const int sampleRateHz = 44100;
  static const int durationMs = 520;
  static const double peakAmplitude = 0.22;

  static const Map<NotificationCue, _CueSpec> _specs = {
    NotificationCue.complete: _CueSpec(
      durationMs: durationMs,
      peakAmplitude: peakAmplitude,
      fadeInSec: 0.008,
      fadeOutSec: 0.040,
      voices: [
        _CueVoice(
          startSec: 0.0,
          freqHz: 392.00, // G4
          attackSec: 0.014,
          decaySec: 0.155,
          weight: 0.66,
          h2: 0.14,
          h3: 0.025,
          onsetRatio: 2.76,
          onsetWeight: 0.045,
          onsetDecaySec: 0.018,
        ),
        _CueVoice(
          startSec: 0.110,
          freqHz: 587.33, // D5
          attackSec: 0.016,
          decaySec: 0.185,
          weight: 0.56,
          h2: 0.10,
          h3: 0.015,
          onsetRatio: 2.76,
          onsetWeight: 0.03,
        ),
      ],
    ),
    NotificationCue.approval: _CueSpec(
      durationMs: 420,
      peakAmplitude: 0.23,
      fadeInSec: 0.006,
      fadeOutSec: 0.035,
      voices: [
        _CueVoice(
          startSec: 0.0,
          freqHz: 329.63, // E4
          attackSec: 0.008,
          decaySec: 0.115,
          weight: 0.62,
          h2: 0.12,
          h3: 0.02,
          onsetRatio: 4.0,
          onsetWeight: 0.055,
          onsetDecaySec: 0.014,
        ),
        _CueVoice(
          startSec: 0.095,
          freqHz: 440.00, // A4
          attackSec: 0.009,
          decaySec: 0.145,
          weight: 0.60,
          h2: 0.11,
          h3: 0.018,
          onsetRatio: 4.0,
          onsetWeight: 0.045,
          onsetDecaySec: 0.014,
        ),
      ],
    ),
    NotificationCue.failure: _CueSpec(
      durationMs: 380,
      peakAmplitude: 0.20,
      fadeInSec: 0.008,
      fadeOutSec: 0.035,
      voices: [
        _CueVoice(
          startSec: 0.0,
          freqHz: 329.63, // E4
          attackSec: 0.010,
          decaySec: 0.090,
          weight: 0.62,
          h2: 0.08,
          h3: 0.01,
        ),
        _CueVoice(
          startSec: 0.105,
          freqHz: 261.63, // C4
          attackSec: 0.011,
          decaySec: 0.120,
          weight: 0.66,
          h2: 0.07,
          h3: 0.008,
        ),
      ],
    ),
    NotificationCue.confirm: _CueSpec(
      durationMs: 190,
      peakAmplitude: 0.18,
      fadeInSec: 0.005,
      fadeOutSec: 0.025,
      voices: [
        _CueVoice(
          startSec: 0.0,
          freqHz: 587.33, // D5
          attackSec: 0.006,
          decaySec: 0.062,
          weight: 0.62,
          h2: 0.09,
          h3: 0.012,
          onsetRatio: 2.76,
          onsetWeight: 0.035,
          onsetDecaySec: 0.012,
        ),
        _CueVoice(
          startSec: 0.0,
          freqHz: 293.66, // D4 warm body
          attackSec: 0.008,
          decaySec: 0.072,
          weight: 0.34,
          h2: 0.05,
          h3: 0.0,
        ),
      ],
    ),
  };

  static final BoundedByteLruCache<NotificationCue, Uint8List> _cache =
      BoundedByteLruCache<NotificationCue, Uint8List>(
        name: 'calm_chime_wav',
        maxEntries: NotificationCue.values.length,
        maxBytes: 256 * 1024,
      );

  /// Maps desktop alert kinds (`complete`, `approval`, `failure`) to semantic cues.
  static NotificationCue cueForAlertKind(String kind) => switch (kind) {
    'approval' => NotificationCue.approval,
    'failure' => NotificationCue.failure,
    'confirm' => NotificationCue.confirm,
    _ => NotificationCue.complete,
  };

  /// Duration in milliseconds of the synthesized clip for [cue].
  static int durationMsFor(NotificationCue cue) => _specs[cue]!.durationMs;

  /// Returns the cached 16-bit mono PCM WAV bytes for [cue].
  static Uint8List wavBytes([NotificationCue cue = NotificationCue.complete]) {
    if (_cache.get(cue) case final cached?) return cached;
    final wav = _synthesize(_specs[cue]!);
    _cache.put(cue, wav, bytes: wav.lengthInBytes);
    return wav;
  }

  /// Allocates a 16-bit mono PCM WAV buffer with a populated 44-byte RIFF/WAVE header.
  static Uint8List allocateMonoPcm16Wav(
    int dataLen, {
    required int sampleRateHz,
  }) {
    final out = Uint8List(44 + dataLen);
    final hdr = ByteData.sublistView(out, 0, 44);
    out.setRange(0, 4, 'RIFF'.codeUnits);
    hdr.setUint32(4, 36 + dataLen, Endian.little);
    out.setRange(8, 12, 'WAVE'.codeUnits);
    out.setRange(12, 16, 'fmt '.codeUnits);
    hdr.setUint32(16, 16, Endian.little);
    hdr.setUint16(20, 1, Endian.little); // PCM
    hdr.setUint16(22, 1, Endian.little); // mono
    hdr.setUint32(24, sampleRateHz, Endian.little);
    hdr.setUint32(28, sampleRateHz * 2, Endian.little);
    hdr.setUint16(32, 2, Endian.little);
    hdr.setUint16(34, 16, Endian.little);
    out.setRange(36, 40, 'data'.codeUnits);
    hdr.setUint32(40, dataLen, Endian.little);
    return out;
  }

  static Uint8List _synthesize(_CueSpec spec) {
    final sampleCount = (sampleRateHz * spec.durationMs) ~/ 1000;
    final dataLen = sampleCount * 2;
    final out = allocateMonoPcm16Wav(dataLen, sampleRateHz: sampleRateHz);
    final raw = Float64List(sampleCount);
    final window = Float64List(sampleCount);
    const twoPi = 2.0 * math.pi;
    final totalSec = (sampleCount - 1) / sampleRateHz;

    var sum = 0.0, windowSum = 0.0;
    for (var i = 0; i < sampleCount; i++) {
      final t = i / sampleRateHz;
      var value = 0.0;
      for (final v in spec.voices) {
        if (t >= v.startSec) value += _voiceSample(t - v.startSec, v, twoPi);
      }
      final env = _edgeWindow(t, totalSec, spec.fadeInSec, spec.fadeOutSec);
      window[i] = env;
      final windowed = value * env;
      raw[i] = windowed;
      sum += windowed;
      windowSum += env;
    }

    // Windowed DC removal keeps endpoints strictly zero while eliminating bias.
    final dcBias = windowSum > 0 ? sum / windowSum : 0.0;
    var maxAbs = 0.0;
    for (var i = 0; i < sampleCount; i++) {
      final centered = raw[i] - dcBias * window[i];
      raw[i] = centered;
      final abs = centered.abs();
      if (abs > maxAbs) maxAbs = abs;
    }

    final gain = maxAbs > 1e-9 ? spec.peakAmplitude / maxAbs : 0.0;
    final samples = ByteData.sublistView(out, 44);
    for (var i = 0; i < sampleCount; i++) {
      final scaled = (raw[i] * gain).clamp(-0.85, 0.85);
      final pcm16 = (scaled * 32767.0).round().clamp(-32767, 32767);
      samples.setInt16(i * 2, pcm16, Endian.little);
    }
    return out;
  }

  static double _edgeWindow(
    double t,
    double totalSec,
    double fadeInSec,
    double fadeOutSec,
  ) {
    var env = 1.0;
    if (fadeInSec > 0 && t < fadeInSec) {
      env *= 0.5 - 0.5 * math.cos(math.pi * (t / fadeInSec));
    }
    final tail = totalSec - t;
    if (fadeOutSec > 0 && tail < fadeOutSec) {
      final ratio = (tail / fadeOutSec).clamp(0.0, 1.0);
      env *= 0.5 - 0.5 * math.cos(math.pi * ratio);
    }
    return env;
  }

  static double _voiceSample(double t, _CueVoice v, double twoPi) {
    if (t <= 0) return 0.0;
    final attack = t < v.attackSec
        ? 0.5 - 0.5 * math.cos(math.pi * (t / v.attackSec))
        : 1.0;
    final phase = twoPi * v.freqHz * t;
    final fundamental = math.sin(phase) * math.exp(-t / v.decaySec);
    final h2 =
        v.h2 * math.sin(2.0 * phase) * math.exp(-t / (v.decaySec * 0.45));
    final h3 =
        v.h3 * math.sin(3.0 * phase) * math.exp(-t / (v.decaySec * 0.25));
    final onset = v.onsetWeight > 0 && v.onsetRatio > 0
        ? v.onsetWeight *
              math.sin(v.onsetRatio * phase) *
              math.exp(-t / v.onsetDecaySec)
        : 0.0;
    return v.weight * attack * (fundamental + h2 + h3 + onset);
  }
}
