import 'dart:async';
import 'dart:convert';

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
  static const int _kFallbackPcmMinBytes = 16000 * 2 ~/ 4;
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

  Future<String?> _captureAndTranscribeFallback(int seq) async {
    if (!BistreHostBridge.canCaptureMic || _ses.disposed) return null;
    final done = Completer<bool>();
    _ses.chatState.dictationFallbackCompleter = done;
    final rawPcm = await captureDictationMicPcm(
      done: done,
      isActive: () => _ses.chatState.dictationSeq == seq,
      onCleared: () {
        if (_ses.chatState.dictationFallbackCompleter == done) {
          _ses.chatState.dictationFallbackCompleter = null;
        }
      },
      onAmplitude: _pushVoiceAmplitude,
    );
    _resetVoiceAmplitude();
    if (_ses.disposed || rawPcm?.isEmpty == true) return null;
    if (rawPcm == null) {
      _showMicUnavailable(lastHostAudioError?.compactSummary);
      return null;
    }
    if (rawPcm.length < _kFallbackPcmMinBytes) {
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }
    _med.dictatingTranscribing = true;
    _notifyVoiceControls();
    try {
      final wav = CalmChime.allocateMonoPcm16Wav(
        rawPcm.length,
        sampleRateHz: 16000,
      )..setRange(44, 44 + rawPcm.length, rawPcm);
      final text = (await _gw.transcribeDictationAudio(wav)).trim();
      if (_ses.disposed) return null;
      if (text.isNotEmpty) return text;
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
    } catch (e) {
      _folio.noteNonFatal('dictate_audio_fallback', e);
      if (!_ses.disposed) {
        _folio.showToast(
          L10nKey.tryFromKey(FolioControllerBase.extractDiagKey(e)) ??
              L10nKey.voiceDictateMicUnavailable,
          tone: ToastTone.error,
        );
      }
    } finally {
      _med.dictatingTranscribing = false;
      _notifyVoiceControls();
    }
    return null;
  }

  Future<String?> _resolveDictationText(
    int seq, {
    bool allowCancelled = true,
  }) async {
    final text = (await _readRawDictation() ?? '').trim();
    if (_ses.disposed || _ses.chatState.dictationSeq != seq) return null;
    if (text.startsWith(_kDictateStatusPrefix)) {
      switch (text.substring(_kDictateStatusPrefix.length)) {
        case 'mic_unavailable':
          if (allowCancelled && !_med.dictatingActive) return null;
          if (BistreHostBridge.canCaptureMic) {
            return _captureAndTranscribeFallback(seq);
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
    return text;
  }

  Future<void> _endDictation({required bool pause, bool commit = true}) async {
    final pending = _ses.chatState.dictationFallbackCompleter;
    final hadState =
        _med.dictatingActive ||
        _med.dictatingTranscribing ||
        _ses.chatState.dictationPaused != pause ||
        pending != null;
    if (!hadState) return;
    if (pause || !commit) _ses.chatState.dictationSeq++;
    _ses.chatState
      ..dictationFallbackCompleter = null
      ..dictationPaused = pause;
    _med
      ..dictatingActive = false
      ..dictatingTranscribing = false;
    _resetVoiceAmplitude();
    _notifyVoiceControls();
    if (pending != null && !pending.isCompleted) {
      pending.complete(!pause && commit);
      if (!pause && commit) return;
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

  Future<String?> dictateVoiceOnce() async {
    if (_ses.disposed) return null;
    if (_med.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) await stopLiveVoice();
    if (_ses.disposed) return null;
    final seq = ++_ses.chatState.dictationSeq;
    _ses.chatState.dictationPaused = false;
    _med.dictatingActive = true;
    _folio.showToast(L10nKey.voicePillListeningToast);
    _notifyVoiceControls();
    try {
      return await _resolveDictationText(seq);
    } finally {
      if (_ses.chatState.dictationSeq == seq) {
        _med.dictatingActive = false;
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
    final heard = await dictateVoiceOnce();
    if (heard == null ||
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
