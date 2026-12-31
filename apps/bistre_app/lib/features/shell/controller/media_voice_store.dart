import 'package:flutter/foundation.dart'
    show ChangeNotifier, ValueNotifier, VoidCallback, visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import 'folio_controller_models.dart';

export 'dictation_vad_pipeline.dart';

/// Closed generation-stamped lifecycle state machine for Live Voice sessions.
sealed class LiveVoiceLifecycle {
  const LiveVoiceLifecycle();
}

final class LiveVoiceIdle extends LiveVoiceLifecycle {
  const LiveVoiceIdle();
}

final class LiveVoiceConnecting extends LiveVoiceLifecycle {
  const LiveVoiceConnecting(this.gen);

  final int gen;
}

final class LiveVoiceActive extends LiveVoiceLifecycle {
  const LiveVoiceActive(this.gen, this.sessionId, [this.phase = 'listening']);

  final int gen;
  final String sessionId;
  final String phase;
}

final class LiveVoiceHandsFree extends LiveVoiceLifecycle {
  const LiveVoiceHandsFree(this.gen, [this.phase = 'listening']);

  final int gen;
  final String phase;
}

final class LiveVoiceError extends LiveVoiceLifecycle {
  const LiveVoiceError(this.gen, this.errorKey);

  final int gen;
  final String errorKey;
}

/// Standalone store for voice dictation, read-aloud TTS, Live Voice sessions,
/// composer attachments, and media preview/playback state.
class MediaVoiceStore extends ChangeNotifier {
  /// Leaf notifiers for read-aloud TTS, voice controls, Live Voice captions,
  /// and real-time normalized microphone amplitude (`0.0..1.0`).
  final speakingNodeIdNotifier = ValueNotifier<String?>(null);
  final voiceControlsState = ValueNotifier<int>(0);
  final liveVoiceTranscriptNotifier = ValueNotifier<int>(0);
  final voiceAmplitudeNotifier = ValueNotifier<double>(0.0);

  int _liveVoiceGen = 0;
  LiveVoiceLifecycle liveVoiceLifecycle = const LiveVoiceIdle();

  bool dictatingActive = false, dictatingTranscribing = false;
  String liveVoiceTranscript = '', dictationPreview = '';
  bool liveVoiceTranscriptIsUser = false;

  int get liveVoiceGen => _liveVoiceGen;

  bool get liveVoiceActive => switch (liveVoiceLifecycle) {
    LiveVoiceActive() || LiveVoiceHandsFree() => true,
    LiveVoiceIdle() || LiveVoiceConnecting() || LiveVoiceError() => false,
  };

  bool get liveVoiceConnecting => switch (liveVoiceLifecycle) {
    LiveVoiceConnecting() => true,
    LiveVoiceIdle() ||
    LiveVoiceActive() ||
    LiveVoiceHandsFree() ||
    LiveVoiceError() => false,
  };

  bool get liveVoiceHandsFree => switch (liveVoiceLifecycle) {
    LiveVoiceHandsFree() => true,
    LiveVoiceIdle() ||
    LiveVoiceConnecting() ||
    LiveVoiceActive() ||
    LiveVoiceError() => false,
  };

  String? get liveVoiceSessionId => switch (liveVoiceLifecycle) {
    LiveVoiceActive(:final sessionId) => sessionId,
    LiveVoiceIdle() ||
    LiveVoiceConnecting() ||
    LiveVoiceHandsFree() ||
    LiveVoiceError() => null,
  };

  String get liveVoiceState => switch (liveVoiceLifecycle) {
    LiveVoiceIdle() => 'idle',
    LiveVoiceConnecting() => 'connecting',
    LiveVoiceActive(:final phase) || LiveVoiceHandsFree(:final phase) => phase,
    LiveVoiceError() => 'error',
  };

  String? get liveVoiceError => switch (liveVoiceLifecycle) {
    LiveVoiceError(:final errorKey) => errorKey,
    LiveVoiceIdle() ||
    LiveVoiceConnecting() ||
    LiveVoiceActive() ||
    LiveVoiceHandsFree() => null,
  };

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

  Future<String?> Function()? get dictateHostOverride =>
      debugDictateHostOverride;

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

  int beginLiveVoiceConnecting() {
    final gen = ++_liveVoiceGen;
    liveVoiceLifecycle = LiveVoiceConnecting(gen);
    setLiveVoiceTranscript('', isUser: false);
    return gen;
  }

  int beginLiveVoiceHandsFree({String phase = 'listening'}) {
    final gen = ++_liveVoiceGen;
    liveVoiceLifecycle = LiveVoiceHandsFree(gen, phase);
    setLiveVoiceTranscript('', isUser: false);
    return gen;
  }

  bool activateLiveVoice(
    int gen,
    String sessionId, {
    String phase = 'connecting',
  }) {
    if (liveVoiceLifecycle case LiveVoiceConnecting(gen: final cur)
        when cur == gen) {
      liveVoiceLifecycle = LiveVoiceActive(gen, sessionId, phase);
      return true;
    }
    return false;
  }

  bool isLiveVoiceActive(int gen, String sessionId) =>
      switch (liveVoiceLifecycle) {
        LiveVoiceActive(gen: final cur, sessionId: final sid) =>
          cur == gen && sid == sessionId,
        LiveVoiceIdle() ||
        LiveVoiceConnecting() ||
        LiveVoiceHandsFree() ||
        LiveVoiceError() => false,
      };

  bool isLiveVoiceHandsFree(int gen) => switch (liveVoiceLifecycle) {
    LiveVoiceHandsFree(gen: final cur) => cur == gen,
    LiveVoiceIdle() ||
    LiveVoiceConnecting() ||
    LiveVoiceActive() ||
    LiveVoiceError() => false,
  };

  bool updateLiveVoicePhase(int gen, String phase) =>
      switch (liveVoiceLifecycle) {
        LiveVoiceActive(gen: final cur, :final sessionId) when cur == gen =>
          _setLiveVoiceLifecycle(LiveVoiceActive(gen, sessionId, phase)),
        LiveVoiceHandsFree(gen: final cur) when cur == gen =>
          _setLiveVoiceLifecycle(LiveVoiceHandsFree(gen, phase)),
        LiveVoiceIdle() ||
        LiveVoiceConnecting() ||
        LiveVoiceActive() ||
        LiveVoiceHandsFree() ||
        LiveVoiceError() => false,
      };

  bool failLiveVoice(int gen, String errorKey) {
    if (_liveVoiceGen != gen) return false;
    liveVoiceLifecycle = LiveVoiceError(gen, errorKey);
    return true;
  }

  LiveVoiceLifecycle resetLiveVoiceToIdle() {
    final previous = liveVoiceLifecycle;
    _liveVoiceGen++;
    liveVoiceLifecycle = const LiveVoiceIdle();
    setLiveVoiceTranscript('', isUser: false);
    return previous;
  }

  bool _setLiveVoiceLifecycle(LiveVoiceLifecycle next) {
    liveVoiceLifecycle = next;
    return true;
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

  void removeAttachmentFor(String? threadId, String id) =>
      removeAttachmentsByIds(threadId, <String>[id]);

  void removeAttachmentsByIds(String? threadId, Iterable<String> ids) {
    final idSet = ids is Set<String> ? ids : ids.toSet();
    if (idSet.isEmpty) return;
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key];
    if (current == null) return;
    final next = current
        .where((a) => !idSet.contains(a.id))
        .toList(growable: false);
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
