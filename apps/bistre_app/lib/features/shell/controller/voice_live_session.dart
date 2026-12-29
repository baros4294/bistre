part of 'voice_controller.dart';

mixin _VoiceLiveSession on _VoiceControllerBase {
  Future<void> _stopMicAndResetAmplitude() {
    _resetVoiceAmplitude();
    BistreHostBridge.detachMicPcmListener();
    return BistreHostBridge.stopMicCapture();
  }

  Future<void> toggleLiveVoiceSession() async {
    if (_ses.disposed || _med.liveVoiceConnecting) return;
    if (_med.liveVoiceSessionId != null) return stopLiveVoice();
    if (_med.dictatingActive || _ses.chatState.dictationPaused) {
      await stopDictation();
    }
    if (_ses.disposed) return;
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
    await _startRealtimeLiveVoice(provider.id, model);
  }

  Future<void> _startRealtimeLiveVoice(String providerId, String model) async {
    _med
      ..liveVoiceConnecting = true
      ..liveVoiceState = 'connecting';
    _notifyVoiceControls();
    try {
      final sid = await _gw.startLiveVoiceSession(
        providerId: providerId,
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
        if (detail != null && detail.isNotEmpty) _showMicUnavailable(detail);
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
    if (_ses.disposed || _med.liveVoiceSessionId != 'hands_free') return;
    _med.liveVoiceState = 'listening';
    _notifyVoiceControls();
    final seq = ++_ses.chatState.dictationSeq;
    final heard = (await _resolveDictationText(
      seq,
      allowCancelled: false,
    ))?.trim();
    if (_ses.disposed ||
        _med.liveVoiceSessionId != 'hands_free' ||
        heard == null ||
        heard.isEmpty) {
      return;
    }
    _setLiveVoiceTranscript(heard, isUser: true);
    await _folio.submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final sid = _med.liveVoiceSessionId;
    final wasHandsFree = _ses.chatState.liveVoiceHandsFree;
    final pendingFallback = _ses.chatState.dictationFallbackCompleter;
    if (sid == null &&
        !wasHandsFree &&
        pendingFallback == null &&
        _med.liveVoiceState == 'idle' &&
        _med.liveVoiceError == null &&
        _med.liveVoiceTranscript.isEmpty) {
      return;
    }
    _ses.chatState
      ..liveVoiceHandsFree = false
      ..dictationFallbackCompleter = null;
    _med
      ..liveVoiceSessionId = null
      ..liveVoiceState = 'idle'
      ..liveVoiceError = null;
    _setLiveVoiceTranscript('', isUser: false);
    if (pendingFallback != null && !pendingFallback.isCompleted) {
      pendingFallback.complete(false);
    }
    if (wasHandsFree) await BistreHostBridge.stopVoiceDictation();
    await _stopMicAndResetAmplitude();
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
    final sid = _med.liveVoiceSessionId;
    if (_ses.disposed ||
        (sid == null && !_med.liveVoiceConnecting) ||
        (sid != null && event.sessionId != sid)) {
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
      unawaited(_stopMicAndResetAmplitude());
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (_ses.disposed || event.sessionId != _med.liveVoiceSessionId) return;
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
    if (_ses.disposed || event.sessionId != _med.liveVoiceSessionId) return;
    try {
      final wav = base64Decode(event.wavBase64);
      if (wav.isNotEmpty) unawaited(BistreHostBridge.playWavBytes(wav));
    } on FormatException catch (e) {
      _folio.noteNonFatal('live_voice_audio_decode', e);
    }
  }
}
