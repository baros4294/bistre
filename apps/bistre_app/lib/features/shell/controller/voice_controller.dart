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

/// Manages OS dictation, microphone fallback transcription, read-aloud TTS,
/// and realtime or hands-free Live Voice sessions.
class VoiceController {
  VoiceController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  MediaVoiceStore get _med => _folio.media;

  static const String _kDictateStatusPrefix = '__bistre_status:';
  static const int _kFallbackPcmMinBytes = 16000 * 2 ~/ 4;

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
    _med.speakingNodeId = nodeId;
    if (!_ses.disposed) {
      _folio.hostHandoffController.syncAndroidVoiceService();
    }
  }

  void _setLiveVoiceTranscript(String text, {required bool isUser}) {
    if (_ses.disposed) return;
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
    _med.voiceAmplitudeNotifier.value = smoothed < 0.01 ? 0.0 : smoothed;
  }

  void _resetVoiceAmplitude() {
    if (_ses.disposed) return;
    if (_med.voiceAmplitudeNotifier.value != 0.0) {
      _med.voiceAmplitudeNotifier.value = 0.0;
    }
  }

  Future<String?> _captureAndTranscribeFallback(int seq) async {
    if (!BistreHostBridge.canCaptureMic) return null;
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
    if (rawPcm == null) {
      _folio.showToast(
        L10nKey.voiceDictateMicUnavailable,
        detail: lastHostAudioError?.compactSummary,
        tone: ToastTone.error,
      );
      return null;
    }
    if (rawPcm.isEmpty || _ses.disposed) return null;
    if (rawPcm.length < _kFallbackPcmMinBytes) {
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }
    _med.dictatingTranscribing = true;
    _notifyVoiceControls();
    try {
      final text = (await _gw.transcribeDictationAudio(
        CalmChime.allocateMonoPcm16Wav(rawPcm.length, sampleRateHz: 16000)
          ..setRange(44, 44 + rawPcm.length, rawPcm),
      )).trim();
      if (text.isNotEmpty) return text;
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
    } catch (e) {
      _folio.noteNonFatal('dictate_audio_fallback', e);
      _folio.showToast(
        L10nKey.tryFromKey(FolioControllerBase.extractDiagKey(e)) ??
            L10nKey.voiceDictateMicUnavailable,
        tone: ToastTone.error,
      );
    } finally {
      _med.dictatingTranscribing = false;
      _notifyVoiceControls();
    }
    return null;
  }

  Future<String?> _readRawDictation() =>
      !BistreHostBridge.canDictate && BistreHostBridge.canCaptureMic
      ? Future<String?>.value('${_kDictateStatusPrefix}mic_unavailable')
      : BistreHostBridge.dictateVoiceOnce();

  Future<String?> dictateVoiceOnce() async {
    if (_med.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) await stopLiveVoice();
    final seq = ++_ses.chatState.dictationSeq;
    _ses.chatState.dictationPaused = false;
    _med.dictatingActive = true;
    _folio.showToast(L10nKey.voicePillListeningToast);
    _notifyVoiceControls();
    try {
      final raw = await _readRawDictation();
      if (_ses.chatState.dictationSeq != seq) return null;
      final text = (raw ?? '').trim();
      if (text.startsWith(_kDictateStatusPrefix)) {
        switch (text.substring(_kDictateStatusPrefix.length)) {
          case 'mic_unavailable':
            if (!_med.dictatingActive) return null;
            if (BistreHostBridge.canCaptureMic) {
              return await _captureAndTranscribeFallback(seq);
            }
            _folio.showToast(
              L10nKey.voiceDictateMicUnavailable,
              tone: ToastTone.error,
            );
          case 'cancelled':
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
    } finally {
      if (_ses.chatState.dictationSeq == seq) {
        _med.dictatingActive = false;
        _notifyVoiceControls();
      }
    }
  }

  Future<void> _endDictation({required bool pause, bool commit = true}) async {
    if (pause || !commit) _ses.chatState.dictationSeq++;
    final pending = _ses.chatState.dictationFallbackCompleter;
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

  Future<void> resumeDictation() async {
    _ses.chatState.dictationPaused = false;
    _notifyVoiceControls();
    await continueDictationIntoComposer();
  }

  Future<void> stopDictation() => _endDictation(pause: false);

  Future<void> cancelDictation() => _endDictation(pause: false, commit: false);

  Future<void> continueDictationIntoComposer() async {
    final targetThreadId = _ts.activeThread?.id;
    final targetEpoch = _ts.draftEpoch;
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
    final spoke = await BistreHostBridge.speakTextAloud(plain);
    if (!spoke && _ttsEpoch == epoch && _med.speakingNodeId == nodeId) {
      _folio.showToast(
        L10nKey.toastReadAloudUnavailable,
        detail: lastHostAudioError?.compactSummary,
      );
    }
  }

  Future<void> speakAssistantMessage(String nodeId, String text) async {
    if (_med.speakingNodeId == nodeId) return stopSpeaking();
    await stopSpeaking();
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
    _setSpeakingNodeId(null);
    await BistreHostBridge.stopAudioPlayback();
  }

  Future<void> toggleLiveVoiceSession() async {
    if (_med.liveVoiceConnecting) return;
    if (_med.liveVoiceSessionId != null) return stopLiveVoice();
    if (_med.dictatingActive || _ses.chatState.dictationPaused) {
      await stopDictation();
    }
    final provider = _folio.activeProvider;
    final model = _folio.activeModelId.trim();
    if (provider == null || model.isEmpty) {
      _ses.lastDiagnosticKey = 'diag.provider.not_configured';
      _folio.notify(StoreMask.sessionComposer);
      return;
    }
    final realtime =
        provider.dialect == 'openai' || provider.dialect == 'google_gemini';
    _ses.chatState.liveVoiceHandsFree = !realtime;
    _med.liveVoiceError = null;
    _setLiveVoiceTranscript('', isUser: false);
    if (!realtime) {
      _med.liveVoiceSessionId = 'hands_free';
      return runHandsFreeVoiceTurn();
    }
    _med
      ..liveVoiceConnecting = true
      ..liveVoiceState = 'connecting';
    _notifyVoiceControls();
    try {
      final sid = await _gw.startLiveVoiceSession(
        providerId: provider.id,
        modelId: model,
        voice: '',
        systemPrompt:
            _ts.activeThread?.systemPromptOverride ??
            _folio.activeAssistant?.systemPrompt ??
            '',
      );
      if (_ses.disposed) {
        unawaited(_gw.stopLiveVoiceSession(sid));
        return;
      }
      _med.liveVoiceSessionId = sid;
      BistreHostBridge.attachMicPcmListener((pcm) {
        if (_med.liveVoiceSessionId case final id?) {
          try {
            final bytes = base64Decode(pcm);
            if (bytes.length >= 2) {
              _pushVoiceAmplitude(computePcm16RmsNormalized(bytes));
            }
          } on FormatException catch (e) {
            _folio.noteNonFatal('live_voice_mic_pcm_decode', e);
          }
          unawaited(_gw.sendLiveVoicePcmChunk(sessionId: id, pcmBase64: pcm));
        }
      });
      final micStarted = await BistreHostBridge.startMicCapture();
      if (_ses.disposed || _med.liveVoiceSessionId != sid) {
        BistreHostBridge.detachMicPcmListener();
        if (micStarted) await BistreHostBridge.stopMicCapture();
        return;
      }
      if (!micStarted) {
        final detail = lastHostAudioError?.compactSummary;
        await stopLiveVoice();
        _med
          ..liveVoiceState = 'error'
          ..liveVoiceError = 'diag.voice.mic_unavailable';
        if (detail != null && detail.isNotEmpty) {
          _folio.showToast(
            L10nKey.voiceDictateMicUnavailable,
            detail: detail,
            tone: ToastTone.error,
          );
        }
      }
    } catch (e) {
      _med
        ..liveVoiceSessionId = null
        ..liveVoiceState = 'error'
        ..liveVoiceError = FolioControllerBase.extractDiagKey(e);
    } finally {
      _med.liveVoiceConnecting = false;
      _notifyVoiceControls();
    }
  }

  Future<void> runHandsFreeVoiceTurn() async {
    if (_med.liveVoiceSessionId != 'hands_free') return;
    _med.liveVoiceState = 'listening';
    _notifyVoiceControls();
    var heard = (await _readRawDictation() ?? '').trim();
    if (_med.liveVoiceSessionId != 'hands_free') return;
    if (heard == '${_kDictateStatusPrefix}mic_unavailable' &&
        BistreHostBridge.canCaptureMic) {
      final seq = ++_ses.chatState.dictationSeq;
      heard = (await _captureAndTranscribeFallback(seq) ?? '').trim();
      if (_med.liveVoiceSessionId != 'hands_free' || heard.isEmpty) return;
    } else if (heard.isEmpty || heard.startsWith(_kDictateStatusPrefix)) {
      final micErr = heard.endsWith('mic_unavailable');
      _folio.showToast(
        micErr
            ? L10nKey.voiceDictateMicUnavailable
            : L10nKey.voiceDictateNoSpeech,
        tone: micErr ? ToastTone.error : ToastTone.info,
      );
      return;
    }
    _setLiveVoiceTranscript(heard, isUser: true);
    await _folio.submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final sid = _med.liveVoiceSessionId;
    final wasHandsFree = _ses.chatState.liveVoiceHandsFree;
    final pendingFallback = _ses.chatState.dictationFallbackCompleter;
    _ses.chatState
      ..liveVoiceHandsFree = false
      ..dictationFallbackCompleter = null;
    _med
      ..liveVoiceSessionId = null
      ..liveVoiceState = 'idle'
      ..liveVoiceError = null;
    _resetVoiceAmplitude();
    _setLiveVoiceTranscript('', isUser: false);
    if (pendingFallback != null && !pendingFallback.isCompleted) {
      pendingFallback.complete(false);
    }
    if (wasHandsFree) await BistreHostBridge.stopVoiceDictation();
    BistreHostBridge.detachMicPcmListener();
    await BistreHostBridge.stopMicCapture();
    await BistreHostBridge.stopAudioPlayback();
    if (sid != null && sid != 'hands_free') {
      await _folio.nonFatalVoid(
        'stop_live_voice',
        () => _gw.stopLiveVoiceSession(sid),
      );
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event) {
    if ((_med.liveVoiceSessionId == null && !_med.liveVoiceConnecting) ||
        (_med.liveVoiceSessionId != null &&
            event.sessionId != _med.liveVoiceSessionId)) {
      return;
    }
    _med.liveVoiceState = event.state;
    if (event.state == 'interrupted') {
      unawaited(BistreHostBridge.stopAudioPlayback());
      _med.liveVoiceState = 'listening';
    } else if (event.state == 'error' || event.state == 'closed') {
      if (event.state == 'error') {
        _med.liveVoiceError = FolioControllerBase.extractDiagKey(
          event.detail ?? '',
        );
      }
      _med.liveVoiceSessionId = null;
      _resetVoiceAmplitude();
      BistreHostBridge.detachMicPcmListener();
      unawaited(BistreHostBridge.stopMicCapture());
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (event.sessionId != _med.liveVoiceSessionId) return;
    final isUser = event.role == 'user';
    final reset =
        event.isFinal ||
        isUser != _med.liveVoiceTranscriptIsUser ||
        _med.liveVoiceTranscript.length > 600;
    _setLiveVoiceTranscript(
      reset ? event.text : '${_med.liveVoiceTranscript}${event.text}',
      isUser: isUser,
    );
  }

  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) {
    if (event.sessionId != _med.liveVoiceSessionId) return;
    try {
      final wav = base64Decode(event.wavBase64);
      if (wav.isNotEmpty) unawaited(BistreHostBridge.playWavBytes(wav));
    } on FormatException catch (e) {
      _folio.noteNonFatal('live_voice_audio_decode', e);
    }
  }
}
