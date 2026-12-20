import 'dart:math' as math;
import 'dart:typed_data';

/// Synthesizes Bistre's custom calm notification chime as a 16-bit mono PCM WAV.
///
/// The chime is a soft open-fifth harmonic interval (D5 -> A5) with a raised-cosine attack
/// and smooth exponential decay, capped well below full scale so completion alerts stay quiet.
/// Cached once in memory (zero bundled audio assets, zero disk I/O).
abstract final class CalmChime {
  static const int sampleRateHz = 44100;
  static const int durationMs = 580;
  static const double peakAmplitude = 0.24;

  static Uint8List? _cached;

  /// Returns the cached 16-bit mono PCM WAV bytes for Bistre's calm chime.
  static Uint8List wavBytes() => _cached ??= _synthesize();

  /// Wraps raw 16-bit mono PCM bytes with a standard 44-byte RIFF/WAVE header.
  static Uint8List encodePcm16MonoWav(
    Uint8List pcm, {
    required int sampleRateHz,
  }) {
    final dataLen = pcm.length;
    final out = Uint8List(44 + dataLen);
    _writePcm16MonoHeader(out, sampleRateHz: sampleRateHz, dataLen: dataLen);
    out.setRange(44, 44 + dataLen, pcm);
    return out;
  }

  static void _writePcm16MonoHeader(
    Uint8List out, {
    required int sampleRateHz,
    required int dataLen,
  }) {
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
  }

  static Uint8List _synthesize() {
    const sampleCount = (sampleRateHz * durationMs) ~/ 1000;
    const dataLen = sampleCount * 2;
    final out = Uint8List(44 + dataLen);
    _writePcm16MonoHeader(out, sampleRateHz: sampleRateHz, dataLen: dataLen);

    final samples = ByteData.sublistView(out, 44);
    const twoPi = 2.0 * math.pi;
    const totalSec = sampleCount / sampleRateHz;
    const fadeOutSec = 0.035;
    const note2StartSec = 0.115;

    for (var i = 0; i < sampleCount; i++) {
      final t = i / sampleRateHz;
      var value = _tone(
        t,
        freqHz: 587.33, // D5
        attackSec: 0.012,
        decaySec: 0.165,
        weight: 0.68,
        secondHarmonic: 0.15,
        thirdHarmonic: 0.03,
        twoPi: twoPi,
      );
      if (t >= note2StartSec) {
        value += _tone(
          t - note2StartSec,
          freqHz: 880.0, // A5
          attackSec: 0.014,
          decaySec: 0.185,
          weight: 0.54,
          secondHarmonic: 0.11,
          thirdHarmonic: 0.02,
          twoPi: twoPi,
        );
      }
      final tail = totalSec - t;
      if (tail < fadeOutSec) {
        final fade = 0.5 - 0.5 * math.cos(math.pi * (tail / fadeOutSec));
        value *= fade;
      }
      final scaled = (value * peakAmplitude).clamp(-0.95, 0.95);
      final pcm16 = (scaled * 32767.0).round().clamp(-32767, 32767);
      samples.setInt16(i * 2, pcm16, Endian.little);
    }
    return out;
  }

  static double _tone(
    double t, {
    required double freqHz,
    required double attackSec,
    required double decaySec,
    required double weight,
    required double secondHarmonic,
    required double thirdHarmonic,
    required double twoPi,
  }) {
    if (t <= 0) return 0;
    final attack = t < attackSec
        ? 0.5 - 0.5 * math.cos(math.pi * (t / attackSec))
        : 1.0;
    final phase = twoPi * freqHz * t;
    final fundamental = math.sin(phase) * math.exp(-t / decaySec);
    final h2 =
        secondHarmonic *
        math.sin(2.0 * phase) *
        math.exp(-t / (decaySec * 0.45));
    final h3 =
        thirdHarmonic *
        math.sin(3.0 * phase) *
        math.exp(-t / (decaySec * 0.25));
    return weight * attack * (fundamental + h2 + h3);
  }
}
