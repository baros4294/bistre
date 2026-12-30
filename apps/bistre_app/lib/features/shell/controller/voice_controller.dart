import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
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

  int _ttsEpoch = 0;
  int _cancelCallbackSeq = -1;
  VoidCallback? _onDictationCancel;

  @visibleForTesting
  Future<String?> Function()? debugDictateHostOverride;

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

  void _setLiveVoiceTranscript(String text, {required bool isUser}) =>
      _med.setLiveVoiceTranscript(text, isUser: isUser);

  void _pushVoiceAmplitude(double raw) => _med.pushVoiceAmplitude(raw);

  @visibleForTesting
  void pushVoiceAmplitudeForTest(double raw) => _med.pushVoiceAmplitude(raw);

  void _resetVoiceAmplitude() => _med.resetVoiceAmplitude();

  void _showMicUnavailable([String? detail]) => _folio.showToast(
    L10nKey.voiceDictateMicUnavailable,
    detail: detail,
    tone: ToastTone.error,
  );

  Future<String?> _captureAndTranscribeFallback(
    int seq, {
    void Function(String delta)? onCommitChunk,
  }) async {
    if (!BistreHostBridge.canCaptureMic || _ses.disposed) return null;
    final done = Completer<bool>();
    _ses.chatState.dictationFallbackCompleter = done;
    try {
      final res = await DictationSegmentPipeline.run(
        media: _med,
        transcribeWav: _gw.transcribeDictationAudio,
        isActive: () => !_ses.disposed && _ses.chatState.dictationSeq == seq,
        done: done,
        onCleared: () {
          if (_ses.chatState.dictationFallbackCompleter == done) {
            _ses.chatState.dictationFallbackCompleter = null;
          }
        },
        onControlsChanged: _notifyVoiceControls,
        onError: (e) => _folio.noteNonFatal('dictate_audio_fallback', e),
        onCommitChunk: onCommitChunk,
      );
      if (res.text != null) return res.text;
      if (res.micFailed) {
        _showMicUnavailable(lastHostAudioError?.compactSummary);
      } else if (res.error != null) {
        final key =
            L10nKey.tryFromKey(
              FolioControllerBase.extractDiagKey(res.error!),
            ) ??
            L10nKey.voiceDictateMicUnavailable;
        _folio.showToast(key, tone: ToastTone.error);
      } else if (res.noSpeech) {
        _folio.showToast(L10nKey.voiceDictateNoSpeech);
      }
      return null;
    } finally {
      if (_ses.chatState.dictationSeq == seq) {
        _med.clearDictationUi(endTranscribing: true);
        _notifyVoiceControls();
      }
    }
  }

  Future<String?> _resolveDictationText(
    int seq, {
    bool allowCancelled = true,
    void Function(String delta)? onCommitChunk,
    void Function(String partial)? onPartial,
  }) async {
    final text = await readHostDictationWithPartials(
      media: _med,
      isActive: () => !_ses.disposed && _ses.chatState.dictationSeq == seq,
      statusPrefix: _kDictateStatusPrefix,
      onPartial: onPartial,
      dictateHost: debugDictateHostOverride,
    );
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

  Future<void> _endDictation({
    required bool pause,
    bool commit = true,
    bool force = false,
  }) async {
    final pending = _ses.chatState.dictationFallbackCompleter;
    final committing = !pause && commit;
    if (committing &&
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
    if (!hadState) {
      if (force) _ses.chatState.dictationSeq++;
      return;
    }
    if (!committing) {
      _ses.chatState.dictationSeq++;
      final cancelCb = _onDictationCancel;
      _onDictationCancel = null;
      _cancelCallbackSeq = -1;
      cancelCb?.call();
    }
    final committingFallback =
        pending != null && !pending.isCompleted && committing;
    _ses.chatState
      ..dictationFallbackCompleter = null
      ..dictationPaused = pause;
    _med
      ..dictatingActive = false
      ..dictatingTranscribing = committingFallback;
    if (!committingFallback) _med.setDictationPreview('');
    _resetVoiceAmplitude();
    _notifyVoiceControls();
    if (pending != null && !pending.isCompleted) {
      pending.complete(committing);
      if (committingFallback) return;
    }
    await BistreHostBridge.stopVoiceDictation();
  }

  Future<void> pauseDictation() => _endDictation(pause: true);
  Future<void> stopDictation() => _endDictation(pause: false);
  Future<void> cancelDictation({bool force = false}) =>
      _endDictation(pause: false, commit: false, force: force);
}

/// Manages OS dictation, microphone fallback transcription, read-aloud TTS,
/// and realtime or hands-free Live Voice sessions.
class VoiceController extends _VoiceControllerBase with _VoiceLiveSession {
  VoiceController(super.folio);

  Future<String?> dictateVoiceOnce({
    void Function(String delta)? onCommitChunk,
    void Function(String partial)? onPartial,
    VoidCallback? onCancel,
  }) async {
    if (_ses.disposed) return null;
    if (_med.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) await stopLiveVoice();
    if (_ses.disposed) return null;
    final seq = ++_ses.chatState.dictationSeq;
    _cancelCallbackSeq = seq;
    _onDictationCancel = onCancel;
    _ses.chatState.dictationPaused = false;
    _med.clearDictationUi();
    _med.dictatingActive = true;
    _folio.showToast(L10nKey.voicePillListeningToast);
    _notifyVoiceControls();
    try {
      return await _resolveDictationText(
        seq,
        onCommitChunk: onCommitChunk,
        onPartial: onPartial,
      );
    } finally {
      if (_cancelCallbackSeq == seq) {
        _onDictationCancel = null;
        _cancelCallbackSeq = -1;
      }
      if (_ses.chatState.dictationSeq == seq) {
        _med.clearDictationUi(endActive: true);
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
    bool sameDraft() =>
        !_ses.disposed &&
        _ts.activeThread?.id == targetThreadId &&
        _ts.draftEpoch == targetEpoch;
    var insertedAny = false;
    final heard = await dictateVoiceOnce(
      onCommitChunk: (delta) {
        if (!sameDraft()) return;
        insertedAny = true;
        _folio.composerDraftController.insertDraftText(delta);
      },
    );
    if (!insertedAny && heard != null && heard.isNotEmpty && sameDraft()) {
      _folio.composerDraftController.insertDraftText(heard);
    }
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
