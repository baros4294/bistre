import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show
        ChangeNotifier,
        ValueChanged,
        ValueNotifier,
        VoidCallback,
        visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import '../../../platform/calm_chime.dart';
import '../../../platform/host_bridge.dart';
import 'folio_controller_models.dart';

/// Standalone store for voice dictation, read-aloud TTS, Live Voice sessions,
/// composer attachments, and media preview/playback state.
class MediaVoiceStore extends ChangeNotifier {
  /// Leaf notifiers for read-aloud TTS, voice controls, Live Voice captions,
  /// and real-time normalized microphone amplitude (`0.0..1.0`).
  final speakingNodeIdNotifier = ValueNotifier<String?>(null);
  final voiceControlsState = ValueNotifier<int>(0);
  final liveVoiceTranscriptNotifier = ValueNotifier<int>(0);
  final voiceAmplitudeNotifier = ValueNotifier<double>(0.0);

  String? liveVoiceSessionId, liveVoiceError;
  bool dictatingActive = false,
      dictatingTranscribing = false,
      liveVoiceConnecting = false;
  String liveVoiceState = 'idle',
      liveVoiceTranscript = '',
      dictationPreview = '';
  bool liveVoiceTranscriptIsUser = false;

  String? get speakingNodeId => speakingNodeIdNotifier.value;
  set speakingNodeId(String? value) {
    if (!_disposed) speakingNodeIdNotifier.value = value;
  }

  static const String _kFallbackThreadKey = '__none__';
  static const double _kAmplitudeDeadband = 0.008;

  int _dictationCancelSeq = -1;
  VoidCallback? _onDictationCancel;

  @visibleForTesting
  Future<String?> Function()? debugDictateHostOverride;

  void beginDictationUi(int seq, VoidCallback? onCancel) {
    _dictationCancelSeq = seq;
    _onDictationCancel = onCancel;
    clearDictationUi();
    dictatingActive = true;
  }

  void fireDictationCancel() {
    final cb = _onDictationCancel;
    _onDictationCancel = null;
    _dictationCancelSeq = -1;
    cb?.call();
  }

  bool finishDictationUi(int seq, {required int currentSeq}) {
    if (_dictationCancelSeq == seq) {
      _onDictationCancel = null;
      _dictationCancelSeq = -1;
    }
    if (currentSeq != seq) return false;
    clearDictationUi(endActive: true);
    return true;
  }

  void endDictationUi({required bool committingFallback}) {
    dictatingActive = false;
    dictatingTranscribing = committingFallback;
    if (!committingFallback) setDictationPreview('');
    resetVoiceAmplitude();
  }

  void clearLiveVoiceUi() {
    liveVoiceSessionId = null;
    liveVoiceState = 'idle';
    liveVoiceError = null;
    setLiveVoiceTranscript('', isUser: false);
  }

  void setLiveVoiceTranscript(String text, {required bool isUser}) {
    if (_disposed ||
        (liveVoiceTranscript == text && liveVoiceTranscriptIsUser == isUser)) {
      return;
    }
    liveVoiceTranscript = text;
    liveVoiceTranscriptIsUser = isUser;
    liveVoiceTranscriptNotifier.value++;
  }

  void setDictationPreview(String text) {
    if (_disposed || dictationPreview == text) return;
    dictationPreview = text;
    liveVoiceTranscriptNotifier.value++;
  }

  void clearDictationUi({
    bool endActive = false,
    bool endTranscribing = false,
  }) {
    if (endActive) dictatingActive = false;
    if (endTranscribing) dictatingTranscribing = false;
    setDictationPreview('');
  }

  void pushVoiceAmplitude(double raw) {
    if (_disposed) return;
    final clamped = raw.clamp(0.0, 1.0);
    final prev = voiceAmplitudeNotifier.value;
    final smoothed = clamped > prev
        ? prev + (clamped - prev) * 0.58
        : prev * 0.72 + clamped * 0.28;
    final next = smoothed < 0.01 ? 0.0 : smoothed;
    if ((next - prev).abs() >= _kAmplitudeDeadband ||
        (next == 0.0 && prev != 0.0)) {
      voiceAmplitudeNotifier.value = next;
    }
  }

  void resetVoiceAmplitude() {
    if (!_disposed && voiceAmplitudeNotifier.value != 0.0) {
      voiceAmplitudeNotifier.value = 0.0;
    }
  }

  final Map<String, List<ComposerAttachment>> attachmentsByThread =
      <String, List<ComposerAttachment>>{};
  int attachmentSeq = 0;
  ComposerAttachment? playingAttachment, previewingAttachment;
  List<ComposerAttachment> previewingAttachments = const [];
  int previewingAttachmentIndex = 0;
  EngineNode? inspectingTurnNode;

  static String _keyOf(String? threadId) =>
      (threadId == null || threadId.isEmpty) ? _kFallbackThreadKey : threadId;

  List<ComposerAttachment> attachmentsFor(String? threadId) =>
      attachmentsByThread[_keyOf(threadId)] ?? const [];

  void addAttachmentFor(
    String? threadId,
    ComposerAttachment item, {
    required int maxAttachments,
    required int maxImages,
  }) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key] ?? const [];
    if (current.length >= maxAttachments) return;
    if (item.isImage && current.where((a) => a.isImage).length >= maxImages) {
      final trimmed = List<ComposerAttachment>.of(current);
      final oldestImageIdx = trimmed.indexWhere((a) => a.isImage);
      if (oldestImageIdx >= 0) trimmed.removeAt(oldestImageIdx);
      trimmed.add(item);
      attachmentsByThread[key] = trimmed;
    } else {
      attachmentsByThread[key] = <ComposerAttachment>[...current, item];
    }
  }

  void removeAttachmentFor(String? threadId, String id) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key];
    if (current == null) return;
    final next = current.where((a) => a.id != id).toList(growable: false);
    if (next.isEmpty) {
      attachmentsByThread.remove(key);
    } else {
      attachmentsByThread[key] = next;
    }
  }

  void clearAttachmentsFor(String? threadId) =>
      attachmentsByThread.remove(_keyOf(threadId));

  bool updateAttachmentSizeFor(String? threadId, String id, int size) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key];
    if (current == null) return false;
    final idx = current.indexWhere((a) => a.id == id);
    if (idx < 0 || current[idx].sizeBytes == size) return false;
    final cur = current[idx];
    final next = List<ComposerAttachment>.of(current);
    next[idx] = ComposerAttachment(
      id: cur.id,
      name: cur.name,
      mimeType: cur.mimeType,
      path: cur.path,
      sizeBytes: size,
      isImage: cur.isImage,
    );
    attachmentsByThread[key] = next;
    return true;
  }

  bool _disposed = false;

  void notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    speakingNodeIdNotifier.dispose();
    voiceControlsState.dispose();
    liveVoiceTranscriptNotifier.dispose();
    voiceAmplitudeNotifier.dispose();
    super.dispose();
  }
}

/// Computes a perceptual normalized RMS loudness level in `[0.0, 1.0]` from
/// 16-bit signed little-endian mono PCM audio bytes. Bounds work to at most
/// 512 sampled frames per chunk so VSYNC frames stay allocation-free.
double computePcm16RmsNormalized(Uint8List pcmBytes) {
  final sampleCount = pcmBytes.length >> 1;
  if (sampleCount <= 0) return 0.0;
  final data = ByteData.sublistView(pcmBytes);
  final stride = math.max(1, sampleCount ~/ 512);
  var sumSquares = 0.0;
  var counted = 0;
  for (var i = 0; i < sampleCount; i += stride) {
    final normalized = data.getInt16(i << 1, Endian.little) / 32768.0;
    sumSquares += normalized * normalized;
    counted++;
  }
  if (counted == 0) return 0.0;
  final rms = math.sqrt(sumSquares / counted);
  return (math.sqrt(rms) * 1.45).clamp(0.0, 1.0);
}

/// Voice-activity-detected (VAD) incremental PCM segmenter for 16 kHz 16-bit
/// mono microphone streams. Trims leading and trailing silence, drops pure
/// silence clips, flushes segments on short silence boundaries or rolling cap,
/// and exposes [flushTail] for immediate Stop handling.
class DictationVadSegmenter {
  DictationVadSegmenter({
    this.speechRmsThreshold = kDefaultSpeechRmsThreshold,
    this.silenceBoundaryBytes = kDefaultSilenceBoundaryBytes,
    this.minSpeechBytes = kDefaultMinSpeechBytes,
    this.preRollBytes = kDefaultPreRollBytes,
    this.postRollBytes = kDefaultPostRollBytes,
    this.maxSegmentBytes = kDefaultMaxSegmentBytes,
  });

  static const int kBytesPerSecond = 16000 * 2;
  static const double kDefaultSpeechRmsThreshold = 0.08;
  static const int kDefaultSilenceBoundaryBytes = 16000; // 500 ms
  static const int kDefaultMinSpeechBytes = 4800; // 150 ms
  static const int kDefaultPreRollBytes = 4800; // 150 ms
  static const int kDefaultPostRollBytes = 3200; // 100 ms
  static const int kDefaultMaxSegmentBytes = kBytesPerSecond * 6; // 6 s

  final double speechRmsThreshold;
  final int silenceBoundaryBytes;
  final int minSpeechBytes;
  final int preRollBytes;
  final int postRollBytes;
  final int maxSegmentBytes;

  final List<Uint8List> _preRoll = <Uint8List>[];
  int _preRollBytes = 0;

  final List<Uint8List> _segmentChunks = <Uint8List>[];
  int _segmentBytes = 0;
  int _speechBytes = 0;
  int _trailingSilenceBytes = 0;
  int _lastSpeechChunkIndex = -1;
  bool _inSpeech = false;

  /// Whether the active tail buffer currently holds enough speech to transcribe.
  bool get hasPendingSpeech => _inSpeech && _speechBytes >= minSpeechBytes;

  /// Clears all buffered audio without emitting a segment.
  void reset() {
    _preRoll.clear();
    _preRollBytes = 0;
    _clearSegment();
  }

  void _clearSegment() {
    _segmentChunks.clear();
    _segmentBytes = 0;
    _speechBytes = 0;
    _trailingSilenceBytes = 0;
    _lastSpeechChunkIndex = -1;
    _inSpeech = false;
  }

  /// Feeds one 16-bit PCM chunk and its normalized RMS level (`0.0..1.0`).
  /// Returns a trimmed speech segment when a silence boundary or max-segment
  /// cap is reached, or `null` while buffering.
  Uint8List? addChunk(Uint8List chunk, double rms) {
    if (chunk.length < 2) return null;
    final isSpeech = rms >= speechRmsThreshold;
    if (!_inSpeech) {
      if (!isSpeech) {
        _pushPreRoll(chunk);
        return null;
      }
      _inSpeech = true;
      for (final pre in _preRoll) {
        _segmentChunks.add(pre);
        _segmentBytes += pre.length;
      }
      _preRoll.clear();
      _preRollBytes = 0;
      _segmentChunks.add(chunk);
      _segmentBytes += chunk.length;
      _speechBytes = chunk.length;
      _trailingSilenceBytes = 0;
      _lastSpeechChunkIndex = _segmentChunks.length - 1;
      if (_segmentBytes >= maxSegmentBytes) return _drainSegment();
      return null;
    }

    _segmentChunks.add(chunk);
    _segmentBytes += chunk.length;
    if (isSpeech) {
      _speechBytes += chunk.length;
      _trailingSilenceBytes = 0;
      _lastSpeechChunkIndex = _segmentChunks.length - 1;
    } else {
      _trailingSilenceBytes += chunk.length;
    }
    if (_trailingSilenceBytes >= silenceBoundaryBytes ||
        _segmentBytes >= maxSegmentBytes) {
      return _drainSegment();
    }
    return null;
  }

  /// Flushes any remaining speech in the active buffer on Stop. Returns `null`
  /// when the tail is pure silence or below [minSpeechBytes].
  Uint8List? flushTail() => _inSpeech ? _drainSegment() : null;

  void _pushPreRoll(Uint8List chunk) {
    if (preRollBytes <= 0) return;
    _preRoll.add(chunk);
    _preRollBytes += chunk.length;
    while (_preRoll.length > 1 && _preRollBytes > preRollBytes) {
      _preRollBytes -= _preRoll.removeAt(0).length;
    }
    if (_preRoll.length == 1 && _preRollBytes > preRollBytes) {
      final kept = preRollBytes & ~1;
      final only = _preRoll[0];
      _preRoll[0] = only.sublist(only.length - kept);
      _preRollBytes = kept;
    }
  }

  Uint8List? _drainSegment() {
    if (_speechBytes < minSpeechBytes || _lastSpeechChunkIndex < 0) {
      _clearSegment();
      return null;
    }
    final out = BytesBuilder(copy: false);
    for (var i = 0; i <= _lastSpeechChunkIndex; i++) {
      out.add(_segmentChunks[i]);
    }
    var postAdded = 0;
    for (
      var i = _lastSpeechChunkIndex + 1;
      i < _segmentChunks.length && postAdded < postRollBytes;
      i++
    ) {
      final c = _segmentChunks[i];
      final take = math.min(c.length, (postRollBytes - postAdded) & ~1);
      if (take <= 0) break;
      out.add(take == c.length ? c : c.sublist(0, take));
      postAdded += take;
    }
    _clearSegment();
    final bytes = out.takeBytes();
    return bytes.isEmpty ? null : bytes;
  }
}

/// Streams 16 kHz 16-bit mono PCM chunks from the host microphone through
/// [DictationVadSegmenter], invoking [onSegment] for each completed speech
/// segment during capture. On completion, detaches the listener immediately and
/// fires native mic teardown concurrently so Stop never blocks tail commit.
/// Returns `null` if mic startup fails, empty bytes if cancelled or silent tail,
/// or the trimmed tail PCM bytes otherwise.
Future<Uint8List?> streamDictationMicPcm({
  required Completer<bool> done,
  required bool Function() isActive,
  required VoidCallback onCleared,
  required void Function(Uint8List segmentPcm) onSegment,
  ValueChanged<double>? onAmplitude,
  DictationVadSegmenter? segmenter,
  int maxBytes = 16000 * 2 * 30,
}) async {
  final vad = segmenter ?? DictationVadSegmenter();
  var totalBytes = 0;
  BistreHostBridge.attachMicPcmListener((pcmBase64) {
    if (!isActive() || done.isCompleted) return;
    try {
      final chunk = base64Decode(pcmBase64);
      if (chunk.length < 2) return;
      final rms = math.max(
        computePcm16RmsNormalized(chunk),
        BistreHostBridge.lastMicInputLevel,
      );
      onAmplitude?.call(rms);
      final remaining = maxBytes - totalBytes;
      if (remaining <= 0) return;
      final clipped = chunk.length <= remaining
          ? chunk
          : chunk.sublist(0, remaining & ~1);
      totalBytes += clipped.length;
      final completed = vad.addChunk(clipped, rms);
      if (completed != null) onSegment(completed);
      if (totalBytes >= maxBytes && !done.isCompleted) done.complete(true);
    } on FormatException {
      // Ignore malformed PCM chunk.
    }
  });
  void clear() {
    BistreHostBridge.detachMicPcmListener();
    onCleared();
  }

  if (!await BistreHostBridge.startMicCapture()) {
    clear();
    return null;
  }
  final timeout = Timer(const Duration(seconds: 30), () {
    if (!done.isCompleted) done.complete(true);
  });
  final shouldTranscribe = await done.future;
  timeout.cancel();
  clear();
  unawaited(BistreHostBridge.stopMicCapture());
  if (!shouldTranscribe) {
    vad.reset();
    return Uint8List(0);
  }
  return vad.flushTail() ?? Uint8List(0);
}

/// Reads OS dictation text while forwarding live partial results to [media]
/// and optional [onPartial] listener.
Future<String> readHostDictationWithPartials({
  required MediaVoiceStore media,
  required bool Function() isActive,
  required String statusPrefix,
  void Function(String partial)? onPartial,
  Future<String?> Function()? dictateHost,
}) async {
  final detach = BistreHostBridge.attachDictationPartialListener((p) {
    if (!isActive()) return;
    media.setDictationPreview(p);
    onPartial?.call(p);
  });
  try {
    final host = dictateHost ?? media.debugDictateHostOverride;
    final raw = host != null
        ? await host()
        : !BistreHostBridge.canDictate && BistreHostBridge.canCaptureMic
        ? '${statusPrefix}mic_unavailable'
        : await BistreHostBridge.dictateVoiceOnce();
    return (raw ?? '').trim();
  } finally {
    detach();
  }
}

/// Tracks in-flight VAD speech segments in capture order so completed leading
/// segments update the live preview immediately and commit in order on Stop.
class DictationSegmentPipeline {
  DictationSegmentPipeline({
    required this.media,
    required this.transcribeWav,
    required this.isActive,
    required this.onError,
  });

  final MediaVoiceStore media;
  final Future<String> Function(Uint8List wav) transcribeWav;
  final bool Function() isActive;
  final void Function(Object error) onError;

  final List<_DictationSegmentSlot> _slots = <_DictationSegmentSlot>[];
  Object? lastError;

  bool get isEmpty => _slots.isEmpty;
  bool get hasPending => _slots.any((s) => !s.done);

  void enqueuePcm(Uint8List pcm) {
    if (!isActive()) return;
    late final _DictationSegmentSlot slot;
    slot = _DictationSegmentSlot(
      _transcribePcm(pcm).then((text) {
        slot
          ..text = text
          ..done = true;
        if (isActive()) _refreshPreview();
        return text;
      }),
    );
    _slots.add(slot);
  }

  String takeReadyPrefix() {
    final ready = <String>[];
    for (final slot in _slots) {
      if (!slot.done) break;
      if (slot.committed) continue;
      slot.committed = true;
      final t = slot.text;
      if (t != null && t.isNotEmpty) ready.add(t);
    }
    return ready.join(' ');
  }

  Future<String?> drain({void Function(String delta)? onCommitChunk}) async {
    for (final slot in _slots) {
      if (!slot.done) await slot.future;
      if (!isActive()) return null;
      if (onCommitChunk != null && !slot.committed) {
        slot.committed = true;
        final t = slot.text;
        if (t != null && t.isNotEmpty) onCommitChunk(t);
      }
    }
    final combined = _slots
        .map((s) => s.text)
        .whereType<String>()
        .where((t) => t.isNotEmpty)
        .join(' ')
        .trim();
    return combined.isEmpty ? null : combined;
  }

  static Future<({String? text, bool micFailed, bool noSpeech, Object? error})>
  run({
    required MediaVoiceStore media,
    required Future<String> Function(Uint8List wav) transcribeWav,
    required bool Function() isActive,
    required Completer<bool> done,
    required VoidCallback onCleared,
    required VoidCallback onControlsChanged,
    required void Function(Object error) onError,
    void Function(String delta)? onCommitChunk,
  }) =>
      DictationSegmentPipeline(
        media: media,
        transcribeWav: transcribeWav,
        isActive: isActive,
        onError: onError,
      ).runFallback(
        done: done,
        onCleared: onCleared,
        onControlsChanged: onControlsChanged,
        onCommitChunk: onCommitChunk,
      );

  Future<({String? text, bool micFailed, bool noSpeech, Object? error})>
  runFallback({
    required Completer<bool> done,
    required VoidCallback onCleared,
    required VoidCallback onControlsChanged,
    void Function(String delta)? onCommitChunk,
  }) async {
    final tailPcm = await streamDictationMicPcm(
      done: done,
      isActive: isActive,
      onCleared: onCleared,
      onSegment: enqueuePcm,
      onAmplitude: media.pushVoiceAmplitude,
    );
    media.resetVoiceAmplitude();
    if (!isActive()) {
      return (text: null, micFailed: false, noSpeech: false, error: null);
    }
    if (tailPcm == null) {
      return (text: null, micFailed: true, noSpeech: false, error: null);
    }
    if (tailPcm.isNotEmpty) enqueuePcm(tailPcm);
    if (isEmpty) {
      return (text: null, micFailed: false, noSpeech: true, error: null);
    }
    final readyPrefix = takeReadyPrefix();
    if (onCommitChunk != null && readyPrefix.isNotEmpty) {
      onCommitChunk(readyPrefix);
    }
    if (hasPending && !media.dictatingTranscribing) {
      media.dictatingTranscribing = true;
      onControlsChanged();
    }
    final combined = await drain(onCommitChunk: onCommitChunk);
    if (!isActive()) {
      return (text: null, micFailed: false, noSpeech: false, error: null);
    }
    return (
      text: combined,
      micFailed: false,
      noSpeech: combined == null && lastError == null,
      error: combined == null ? lastError : null,
    );
  }

  Future<String?> _transcribePcm(Uint8List pcm) async {
    try {
      final wav = CalmChime.allocateMonoPcm16Wav(
        pcm.length,
        sampleRateHz: 16000,
      )..setRange(44, 44 + pcm.length, pcm);
      final text = (await transcribeWav(wav)).trim();
      if (!isActive()) return null;
      return text.isEmpty ? null : text;
    } catch (e) {
      if (isActive()) {
        lastError = e;
        onError(e);
      }
      return null;
    }
  }

  void _refreshPreview() {
    final ready = <String>[];
    for (final slot in _slots) {
      if (!slot.done) break;
      final t = slot.text;
      if (t != null && t.isNotEmpty) ready.add(t);
    }
    media.setDictationPreview(ready.join(' '));
  }
}

class _DictationSegmentSlot {
  _DictationSegmentSlot(this.future);

  final Future<String?> future;
  bool done = false;
  String? text;
  bool committed = false;
}
