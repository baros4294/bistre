import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

/// Decoded audio duration and normalized peak amplitude bars in `[0.0, 1.0]`.
typedef DecodedAudioWaveform = ({Duration duration, List<double> bars});

/// Decodes a local RIFF/WAV file off the UI isolate and returns its exact
/// duration and normalized peak waveform bars. Returns `null` if the file does
/// not exist or is not a supported PCM/float WAV container.
Future<DecodedAudioWaveform?> decodeWavFileOffIsolate(
  String path, {
  int barCount = 44,
}) async {
  if (path.isEmpty) return null;
  final safeBars = barCount.clamp(8, 128);
  return Isolate.run(() async {
    try {
      final bytes = await File(path).readAsBytes();
      return decodeWavBytes(bytes, barCount: safeBars);
    } on FileSystemException {
      return null;
    }
  });
}

/// Decodes uncompressed PCM (8/16/24/32-bit) or IEEE float (32-bit) RIFF/WAV
/// bytes into exact duration and normalized amplitude bars in `[0.0, 1.0]`.
DecodedAudioWaveform? decodeWavBytes(Uint8List bytes, {int barCount = 44}) {
  if (bytes.length < 44) return null;
  final view = ByteData.sublistView(bytes);
  // Check "RIFF" and "WAVE" fourCC markers.
  if (view.getUint32(0) != 0x52494646 || view.getUint32(8) != 0x57415645) {
    return null;
  }

  int? audioFormat;
  int? channels;
  int? sampleRate;
  int? bitsPerSample;
  int? dataOffset;
  int? dataSize;

  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final chunkId = view.getUint32(offset);
    final chunkSize = view.getUint32(offset + 4, Endian.little);
    final payloadOffset = offset + 8;
    if (payloadOffset + chunkSize > bytes.length && chunkId != 0x64617461) {
      break;
    }
    if (chunkId == 0x666d7420 && chunkSize >= 16) {
      // "fmt "
      audioFormat = view.getUint16(payloadOffset, Endian.little);
      channels = view.getUint16(payloadOffset + 2, Endian.little);
      sampleRate = view.getUint32(payloadOffset + 4, Endian.little);
      bitsPerSample = view.getUint16(payloadOffset + 14, Endian.little);
    } else if (chunkId == 0x64617461) {
      // "data"
      dataOffset = payloadOffset;
      dataSize = math.min(chunkSize, bytes.length - payloadOffset);
      break;
    }
    // Chunks are word-aligned (padded to even byte boundary).
    offset = payloadOffset + chunkSize + (chunkSize.isOdd ? 1 : 0);
  }

  if (audioFormat == null ||
      channels == null ||
      sampleRate == null ||
      bitsPerSample == null ||
      dataOffset == null ||
      dataSize == null) {
    return null;
  }
  // Support PCM (1) and IEEE float (3).
  if ((audioFormat != 1 && audioFormat != 3) ||
      channels <= 0 ||
      sampleRate <= 0) {
    return null;
  }
  final bytesPerSample = bitsPerSample ~/ 8;
  if (bytesPerSample <= 0 ||
      (audioFormat == 1 &&
          bytesPerSample != 1 &&
          bytesPerSample != 2 &&
          bytesPerSample != 3 &&
          bytesPerSample != 4) ||
      (audioFormat == 3 && bytesPerSample != 4)) {
    return null;
  }

  final frameSize = bytesPerSample * channels;
  final totalFrames = dataSize ~/ frameSize;
  if (totalFrames <= 0) {
    return (
      duration: Duration.zero,
      bars: List<double>.filled(barCount.clamp(8, 128), 0.0),
    );
  }

  final durationMs = ((totalFrames * 1000) / sampleRate).round();
  final safeBars = barCount.clamp(8, 128);
  final peaks = List<double>.filled(safeBars, 0.0);
  var maxPeak = 0.0;

  for (var bar = 0; bar < safeBars; bar++) {
    final startFrame = (bar * totalFrames) ~/ safeBars;
    final endFrame = math.max(
      startFrame + 1,
      ((bar + 1) * totalFrames) ~/ safeBars,
    );
    final frameSpan = endFrame - startFrame;
    // Subsample large spans so long files decode in a few milliseconds.
    final step = math.max(1, frameSpan ~/ 256);
    var bucketPeak = 0.0;
    for (var frame = startFrame; frame < endFrame; frame += step) {
      final frameByteOffset = dataOffset + frame * frameSize;
      for (var ch = 0; ch < channels; ch++) {
        final sampleOffset = frameByteOffset + ch * bytesPerSample;
        if (sampleOffset + bytesPerSample > bytes.length) break;
        final amp = _readNormalizedSample(
          view,
          bytes,
          sampleOffset,
          audioFormat,
          bytesPerSample,
        );
        if (amp > bucketPeak) bucketPeak = amp;
      }
    }
    peaks[bar] = bucketPeak;
    if (bucketPeak > maxPeak) maxPeak = bucketPeak;
  }

  final normalized = maxPeak > 1e-6
      ? List<double>.generate(
          safeBars,
          (i) => (peaks[i] / maxPeak).clamp(0.0, 1.0),
          growable: false,
        )
      : List<double>.unmodifiable(peaks);

  return (duration: Duration(milliseconds: durationMs), bars: normalized);
}

double _readNormalizedSample(
  ByteData view,
  Uint8List bytes,
  int offset,
  int audioFormat,
  int bytesPerSample,
) {
  if (audioFormat == 3 && bytesPerSample == 4) {
    final f = view.getFloat32(offset, Endian.little);
    return f.isFinite ? f.abs().clamp(0.0, 1.0) : 0.0;
  }
  switch (bytesPerSample) {
    case 1:
      // 8-bit PCM is unsigned centered at 128.
      return ((bytes[offset] - 128).abs() / 128.0).clamp(0.0, 1.0);
    case 2:
      return (view.getInt16(offset, Endian.little).abs() / 32768.0).clamp(
        0.0,
        1.0,
      );
    case 3:
      var sample =
          bytes[offset] | (bytes[offset + 1] << 8) | (bytes[offset + 2] << 16);
      if ((sample & 0x800000) != 0) sample |= ~0xFFFFFF;
      return (sample.abs() / 8388608.0).clamp(0.0, 1.0);
    case 4:
      return (view.getInt32(offset, Endian.little).abs() / 2147483648.0).clamp(
        0.0,
        1.0,
      );
    default:
      return 0.0;
  }
}
