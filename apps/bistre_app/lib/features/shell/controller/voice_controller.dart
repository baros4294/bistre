import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/calm_chime.dart';
import '../../../platform/host_bridge.dart';
import '../../chat/feed/plain_preview.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

part 'voice_live_session.dart';

abstract class _VoiceControllerBase {
  _VoiceControllerBase(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  MediaVoiceStore get _med => _folio.media;

  static const String _kDictateStatusPrefix = '__bistre_status:';
  static const double _kAmplitudeDeadband = 0.008;

  int _ttsEpoch = 0;

  ValueNotifier<int> get liveVoiceTranscriptNotifier =>
      _med.liveVoiceTranscriptNotifier;
  ValueNotifier<double> get voiceAmplitudeNotifier =>
      _med.voiceAmplitudeNotifier;
  String? get speakingNodeId => _med.speakingNodeId;
  bool get dictatingActive => _med.dictatingActive;
  bool get dictatingTranscribing => _med.dictatingTranscribing;
  bool get dictationPaused => _ses.chatState.dictationPaused;
  bool get liveVoiceHandsFree => _ses.chatState.liveVoiceHandsFree;
  bool get liveVoiceActive => _med.liveVoiceSessionId != null;
  bool get liveVoiceConnecting => _med.liveVoiceConnecting;
  String? get liveVoiceSessionId => _med.liveVoiceSessionId;
  String get liveVoiceState => _med.liveVoiceState;
  String? get liveVoiceError => _med.liveVoiceError;
  String get liveVoiceTranscript => _med.liveVoiceTranscript;
  bool get liveVoiceTranscriptIsUser => _med.liveVoiceTranscriptIsUser;
  String get dictationPreview => _med.dictationPreview;

  void _notifyVoiceControls() {
    if (_ses.disposed) return;
    _folio.voiceControlsState.value++;
    _folio.hostHandoffController.syncAndroidVoiceService();
  }

  void _setSpeakingNodeId(String? nodeId) {
    if (_med.speakingNodeId == nodeId) return;
    _med.speakingNodeId = nodeId;
    if (!_ses.disposed) _folio.hostHandoffController.syncAndroidVoiceService();
  }

  void _setLiveVoiceTranscript(String text, {required bool isUser}) {
    if (_ses.disposed ||
        (_med.liveVoiceTranscript == text &&
            _med.liveVoiceTranscriptIsUser == isUser)) {
      return;
    }
    _med
      ..liveVoiceTranscript = text
      ..liveVoiceTranscriptIsUser = isUser;
    liveVoiceTranscriptNotifier.value++;
  }

  void _setDictationPreview(String text) {
    if (_ses.disposed || _med.dictationPreview == text) return;
    _med.dictationPreview = text;
    liveVoiceTranscriptNotifier.value++;
  }

  void _pushVoiceAmplitude(double raw) {
    if (_ses.disposed) return;
    final clamped = raw.clamp(0.0, 1.0);
    final prev = _med.voiceAmplitudeNotifier.value;
    final smoothed = clamped > prev
        ? prev + (clamped - prev) * 0.58
        : prev * 0.72 + clamped * 0.28;
    final next = smoothed < 0.01 ? 0.0 : smoothed;
    if ((next - prev).abs() >= _kAmplitudeDeadband ||
        (next == 0.0 && prev != 0.0)) {
      _med.voiceAmplitudeNotifier.value = next;
    }
  }

  @visibleForTesting
  void pushVoiceAmplitudeForTest(double raw) => _pushVoiceAmplitude(raw);

  void _resetVoiceAmplitude() {
    if (!_ses.disposed && _med.voiceAmplitudeNotifier.value != 0.0) {
      _med.voiceAmplitudeNotifier.value = 0.0;
    }
  }

  void _showMicUnavailable([String? detail]) => _folio.showToast(
    L10nKey.voiceDictateMicUnavailable,
    detail: detail,
    tone: ToastTone.error,
  );

  Future<String?> _readRawDictation() =>
      !BistreHostBridge.canDictate && BistreHostBridge.canCaptureMic
      ? Future<String?>.value('${_kDictateStatusPrefix}mic_unavailable')
      : BistreHostBridge.dictateVoiceOnce();

  Future<String?> _transcribeSegmentWav(
    int seq,
    Uint8List pcm,
    void Function(Object error) onError,
  ) async {
    try {
      final wav = CalmChime.allocateMonoPcm16Wav(
        pcm.length,
        sampleRateHz: 16000,
      )..setRange(44, 44 + pcm.length, pcm);
      final text = (await _gw.transcribeDictationAudio(wav)).trim();
      if (_ses.disposed || _ses.chatState.dictationSeq != seq) return null;
      return text.isEmpty ? null : text;
    } catch (e) {
      if (!_ses.disposed && _ses.chatState.dictationSeq == seq) {
        _folio.noteNonFatal('dictate_audio_fallback', e);
        onError(e);
      }
      return null;
    }
  }

  void _refreshDictationPreview(List<_DictationSegmentSlot> slots) {
    final ready = <String>[];
    for (final slot in slots) {
      if (!slot.done) break;
      final t = slot.text;
      if (t != null && t.isNotEmpty) ready.add(t);
    }
    _setDictationPreview(ready.join(' '));
  }

  String _takeReadyPrefix(List<_DictationSegmentSlot> slots) {
    final ready = <String>[];
    for (final slot in slots) {
      if (!slot.done) break;
      if (slot.committed) continue;
      slot.committed = true;
      final t = slot.text;
      if (t != null && t.isNotEmpty) ready.add(t);
    }
    return ready.join(' ');
  }

  Future<String?> _captureAndTranscribeFallback(
    int seq, {
    void Function(String delta)? onCommitChunk,
  }) async {
    if (!BistreHostBridge.canCaptureMic || _ses.disposed) return null;
    final done = Completer<bool>();
    _ses.chatState.dictationFallbackCompleter = done;
    final slots = <_DictationSegmentSlot>[];
    Object? lastError;

    void enqueueSegment(Uint8List pcm) {
      if (_ses.disposed || _ses.chatState.dictationSeq != seq) return;
      late final _DictationSegmentSlot slot;
      slot = _DictationSegmentSlot(
        _transcribeSegmentWav(seq, pcm, (e) => lastError = e).then((text) {
          slot
            ..text = text
            ..done = true;
          if (!_ses.disposed && _ses.chatState.dictationSeq == seq) {
            _refreshDictationPreview(slots);
          }
          return text;
        }),
      );
      slots.add(slot);
    }

    final tailPcm = await streamDictationMicPcm(
      done: done,
      isActive: () => _ses.chatState.dictationSeq == seq,
      onCleared: () {
        if (_ses.chatState.dictationFallbackCompleter == done) {
          _ses.chatState.dictationFallbackCompleter = null;
        }
      },
      onSegment: enqueueSegment,
      onAmplitude: _pushVoiceAmplitude,
    );
    _resetVoiceAmplitude();
    if (_ses.disposed || _ses.chatState.dictationSeq != seq) {
      _med.dictatingTranscribing = false;
      _setDictationPreview('');
      _notifyVoiceControls();
      return null;
    }
    if (tailPcm == null) {
      _med.dictatingTranscribing = false;
      _setDictationPreview('');
      _notifyVoiceControls();
      _showMicUnavailable(lastHostAudioError?.compactSummary);
      return null;
    }
    if (tailPcm.isNotEmpty) enqueueSegment(tailPcm);
    if (slots.isEmpty) {
      _med.dictatingTranscribing = false;
      _setDictationPreview('');
      _notifyVoiceControls();
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }

    final readyPrefix = _takeReadyPrefix(slots);
    if (onCommitChunk != null && readyPrefix.isNotEmpty) {
      onCommitChunk(readyPrefix);
    }

    final hasPending = slots.any((s) => !s.done);
    if (hasPending && !_med.dictatingTranscribing) {
      _med.dictatingTranscribing = true;
      _notifyVoiceControls();
    }
    try {
      for (final slot in slots) {
        if (!slot.done) await slot.future;
        if (_ses.disposed || _ses.chatState.dictationSeq != seq) return null;
        if (onCommitChunk != null && !slot.committed) {
          slot.committed = true;
          final t = slot.text;
          if (t != null && t.isNotEmpty) onCommitChunk(t);
        }
      }
      final combined = slots
          .map((s) => s.text)
          .whereType<String>()
          .where((t) => t.isNotEmpty)
          .join(' ')
          .trim();
      if (combined.isNotEmpty) return combined;
      if (lastError != null) {
        _folio.showToast(
          L10nKey.tryFromKey(FolioControllerBase.extractDiagKey(lastError!)) ??
              L10nKey.voiceDictateMicUnavailable,
          tone: ToastTone.error,
        );
      } else {
        _folio.showToast(L10nKey.voiceDictateNoSpeech);
      }
      return null;
    } finally {
      if (_ses.chatState.dictationSeq == seq) {
        _med.dictatingTranscribing = false;
        _setDictationPreview('');
        _notifyVoiceControls();
      }
    }
  }

  Future<String?> _resolveDictationText(
    int seq, {
    bool allowCancelled = true,
    void Function(String delta)? onCommitChunk,
  }) async {
    final detachPartial = BistreHostBridge.attachDictationPartialListener((p) {
      if (!_ses.disposed && _ses.chatState.dictationSeq == seq) {
        _setDictationPreview(p);
      }
    });
    final String text;
    try {
      text = (await _readRawDictation() ?? '').trim();
    } finally {
      detachPartial();
    }
    if (_ses.disposed || _ses.chatState.dictationSeq != seq) return null;
    if (text.startsWith(_kDictateStatusPrefix)) {
      switch (text.substring(_kDictateStatusPrefix.length)) {
        case 'mic_unavailable':
          if (allowCancelled && !_med.dictatingActive) return null;
          if (BistreHostBridge.canCaptureMic) {
            return _captureAndTranscribeFallback(
              seq,
              onCommitChunk: onCommitChunk,
            );
          }
          _showMicUnavailable();
        case 'cancelled' when allowCancelled:
          if (!_ses.chatState.dictationPaused) {
            _folio.showToast(L10nKey.voiceDictateCancelled);
          }
        default:
          _folio.showToast(L10nKey.voiceDictateNoSpeech);
      }
      return null;
    }
    if (text.isEmpty) {
      if (!_ses.chatState.dictationPaused) {
        _folio.showToast(L10nKey.voiceDictateNoSpeech);
      }
      return null;
    }
    onCommitChunk?.call(text);
    return text;
  }

  Future<void> _endDictation({required bool pause, bool commit = true}) async {
    final pending = _ses.chatState.dictationFallbackCompleter;
    if (!pause &&
        commit &&
        pending == null &&
        !_med.dictatingActive &&
        _med.dictatingTranscribing) {
      return;
    }
    final hadState =
        _med.dictatingActive ||
        _med.dictatingTranscribing ||
        _ses.chatState.dictationPaused != pause ||
        pending != null;
    if (!hadState) return;
    if (pause || !commit) _ses.chatState.dictationSeq++;
    final committingFallback =
        pending != null && !pending.isCompleted && !pause && commit;
    _ses.chatState
      ..dictationFallbackCompleter = null
      ..dictationPaused = pause;
    _med
      ..dictatingActive = false
      ..dictatingTranscribing = committingFallback;
    if (!committingFallback) _setDictationPreview('');
    _resetVoiceAmplitude();
    _notifyVoiceControls();
    if (pending != null && !pending.isCompleted) {
      pending.complete(!pause && commit);
      if (committingFallback) return;
    }
    await BistreHostBridge.stopVoiceDictation();
  }

  Future<void> pauseDictation() => _endDictation(pause: true);
  Future<void> stopDictation() => _endDictation(pause: false);
  Future<void> cancelDictation() => _endDictation(pause: false, commit: false);
}

/// Manages OS dictation, microphone fallback transcription, read-aloud TTS,
/// and realtime or hands-free Live Voice sessions.
class VoiceController extends _VoiceControllerBase with _VoiceLiveSession {
  VoiceController(super.folio);

  Future<String?> dictateVoiceOnce({
    void Function(String delta)? onCommitChunk,
  }) async {
    if (_ses.disposed) return null;
    if (_med.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) await stopLiveVoice();
    if (_ses.disposed) return null;
    final seq = ++_ses.chatState.dictationSeq;
    _ses.chatState.dictationPaused = false;
    _setDictationPreview('');
    _med.dictatingActive = true;
    _folio.showToast(L10nKey.voicePillListeningToast);
    _notifyVoiceControls();
    try {
      return await _resolveDictationText(seq, onCommitChunk: onCommitChunk);
    } finally {
      if (_ses.chatState.dictationSeq == seq) {
        _med.dictatingActive = false;
        _setDictationPreview('');
        _notifyVoiceControls();
      }
    }
  }

  Future<void> resumeDictation() async {
    if (_ses.disposed) return;
    if (_ses.chatState.dictationPaused) {
      _ses.chatState.dictationPaused = false;
      _notifyVoiceControls();
    }
    await continueDictationIntoComposer();
  }

  Future<void> continueDictationIntoComposer() async {
    if (_ses.disposed) return;
    final targetThreadId = _ts.activeThread?.id, targetEpoch = _ts.draftEpoch;
    var insertedAny = false;
    final heard = await dictateVoiceOnce(
      onCommitChunk: (delta) {
        if (_ses.disposed ||
            _ts.activeThread?.id != targetThreadId ||
            _ts.draftEpoch != targetEpoch) {
          return;
        }
        insertedAny = true;
        _folio.composerDraftController.insertDraftText(delta);
      },
    );
    if (insertedAny ||
        heard == null ||
        heard.isEmpty ||
        _ses.disposed ||
        _ts.activeThread?.id != targetThreadId ||
        _ts.draftEpoch != targetEpoch) {
      return;
    }
    _folio.composerDraftController.insertDraftText(heard);
  }

  Future<void> escalateDictationToLiveVoice() async {
    await stopDictation();
    await toggleLiveVoiceSession();
  }

  Future<void> _speakWithSystemVoice(
    String nodeId,
    String plain,
    int epoch,
  ) async {
    if (_ttsEpoch != epoch || _ses.disposed) return;
    if (!await BistreHostBridge.speakTextAloud(plain) &&
        !_ses.disposed &&
        _ttsEpoch == epoch &&
        _med.speakingNodeId == nodeId) {
      _folio.showToast(
        L10nKey.toastReadAloudUnavailable,
        detail: lastHostAudioError?.compactSummary,
      );
    }
  }

  Future<void> speakAssistantMessage(String nodeId, String text) async {
    if (_ses.disposed) return;
    if (_med.speakingNodeId == nodeId) return stopSpeaking();
    await stopSpeaking();
    if (_ses.disposed) return;
    final plain = markdownToPlainText(text).trim();
    if (plain.isEmpty) return;
    final epoch = ++_ttsEpoch;
    _setSpeakingNodeId(nodeId);
    try {
      if (_folio.modelCatalogController.readAloudModel case final speech?) {
        final wav = await _gw.synthesizeSpeech(
          providerId: speech.provider.id,
          modelId: speech.modelId,
          text: plain,
        );
        if (_ttsEpoch != epoch || _ses.disposed) return;
        if (wav.isNotEmpty &&
            await BistreHostBridge.playWavBytes(wav, waitForCompletion: true)) {
          return;
        }
      }
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } catch (e) {
      _folio.noteNonFatal('speak_assistant_message', e);
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } finally {
      if (_ttsEpoch == epoch && _med.speakingNodeId == nodeId) {
        _setSpeakingNodeId(null);
      }
    }
  }

  Future<void> stopSpeaking() async {
    _ttsEpoch++;
    if (_med.speakingNodeId == null) return;
    _setSpeakingNodeId(null);
    await BistreHostBridge.stopAudioPlayback();
  }
}

class _DictationSegmentSlot {
  _DictationSegmentSlot(this.future);

  final Future<String?> future;
  bool done = false;
  String? text;
  bool committed = false;
}
