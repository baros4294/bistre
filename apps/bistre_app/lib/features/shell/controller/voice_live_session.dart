part of 'voice_controller.dart';

mixin _VoiceLiveSession on _VoiceControllerBase {
  Future<void> _stopMicAndResetAmplitude() {
    _med.resetVoiceAmplitude();
    BistreHostBridge.detachMicPcmListener();
    return BistreHostBridge.stopMicCapture();
  }

  VoidCallback _attachLiveVoicePcmListener(int gen, String sid) =>
      BistreHostBridge.attachMicPcmListener((pcm) {
        if (!_med.isLiveVoiceActive(gen, sid)) return;
        try {
          final bytes = base64Decode(pcm);
          if (bytes.length >= 2) {
            _med.pushVoiceAmplitude(computePcm16RmsNormalized(bytes));
          }
        } on FormatException catch (e) {
          _folio.noteNonFatal('live_voice_mic_pcm_decode', e);
        }
        unawaited(_gw.sendLiveVoicePcmChunk(sessionId: sid, pcmBase64: pcm));
      });

  Future<void> toggleLiveVoiceSession() async {
    if (_ses.disposed) return;
    switch (_med.liveVoiceLifecycle) {
      case LiveVoiceConnecting():
        return;
      case LiveVoiceActive() || LiveVoiceHandsFree():
        return stopLiveVoice();
      case LiveVoiceIdle() || LiveVoiceError():
        break;
    }
    if (_med.dictatingActive || _ses.chatState.dictationPaused) {
      await stopDictation();
    }
    if (_ses.disposed || _med.liveVoiceConnecting || _med.liveVoiceActive) {
      return;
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
    if (!realtime) {
      final gen = _med.beginLiveVoiceHandsFree();
      return _runHandsFreeTurnForGen(gen);
    }
    await _startRealtimeLiveVoice(provider.id, model);
  }

  Future<void> _startRealtimeLiveVoice(String providerId, String model) async {
    final gen = _med.beginLiveVoiceConnecting();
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
      if (_ses.disposed || !_med.activateLiveVoice(gen, sid)) {
        unawaited(_gw.stopLiveVoiceSession(sid));
        return;
      }
      _notifyVoiceControls();
      final detachPcm = _attachLiveVoicePcmListener(gen, sid);
      final micStarted = await BistreHostBridge.startMicCapture();
      if (_ses.disposed || !_med.isLiveVoiceActive(gen, sid)) {
        detachPcm();
        if (micStarted && !_med.liveVoiceActive) {
          await BistreHostBridge.stopMicCapture();
        }
        return;
      }
      if (!micStarted) {
        final detail = lastHostAudioError?.compactSummary;
        _med.resetVoiceAmplitude();
        detachPcm();
        if (_med.failLiveVoice(gen, 'diag.voice.mic_unavailable')) {
          _notifyVoiceControls();
        }
        if (detail != null && detail.isNotEmpty) _showMicUnavailable(detail);
        await _folio.nonFatalVoid(
          'stop_live_voice',
          () => _gw.stopLiveVoiceSession(sid),
        );
      }
    } catch (e) {
      if (!_ses.disposed &&
          _med.failLiveVoice(gen, FolioControllerBase.extractDiagKey(e))) {
        _notifyVoiceControls();
      }
    }
  }

  Future<void> runHandsFreeVoiceTurn() async {
    if (_ses.disposed) return;
    if (_med.liveVoiceLifecycle case LiveVoiceHandsFree(:final gen)) {
      await _runHandsFreeTurnForGen(gen);
    }
  }

  Future<void> _runHandsFreeTurnForGen(int gen) async {
    if (_ses.disposed || !_med.isLiveVoiceHandsFree(gen)) return;
    _med.updateLiveVoicePhase(gen, 'listening');
    _notifyVoiceControls();
    final seq = ++_ses.chatState.dictationSeq;
    final heard = (await _resolveDictationText(
      seq,
      allowCancelled: false,
    ))?.trim();
    if (_ses.disposed ||
        !_med.isLiveVoiceHandsFree(gen) ||
        heard == null ||
        heard.isEmpty) {
      return;
    }
    _med.setLiveVoiceTranscript(heard, isUser: true);
    await _folio.composerDraftController.submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final prev = _med.liveVoiceLifecycle;
    final pendingFallback = _ses.chatState.dictationFallbackCompleter;
    if (prev is LiveVoiceIdle &&
        pendingFallback == null &&
        _med.liveVoiceTranscript.isEmpty) {
      return;
    }
    _ses.chatState.dictationFallbackCompleter = null;
    _med.resetLiveVoiceToIdle();
    _notifyVoiceControls();
    if (pendingFallback != null && !pendingFallback.isCompleted) {
      pendingFallback.complete(false);
    }
    if (prev is LiveVoiceHandsFree) {
      await BistreHostBridge.stopVoiceDictation();
    }
    await _stopMicAndResetAmplitude();
    await BistreHostBridge.stopAudioPlayback();
    if (prev case LiveVoiceActive(:final sessionId)) {
      await _folio.nonFatalVoid(
        'stop_live_voice',
        () => _gw.stopLiveVoiceSession(sessionId),
      );
    }
  }

  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event) {
    if (_ses.disposed) return;
    final active = _med.liveVoiceLifecycle;
    if (active is! LiveVoiceActive || event.sessionId != active.sessionId) {
      return;
    }
    if (event.state == 'interrupted') {
      unawaited(BistreHostBridge.stopAudioPlayback());
      _med.liveVoiceLifecycle = LiveVoiceActive(active.gen, active.sessionId);
    } else if (event.state == 'error') {
      _med.liveVoiceLifecycle = LiveVoiceError(
        active.gen,
        FolioControllerBase.extractDiagKey(event.detail ?? ''),
      );
      unawaited(_stopMicAndResetAmplitude());
    } else if (event.state == 'closed') {
      _med.resetLiveVoiceToIdle();
      unawaited(_stopMicAndResetAmplitude());
    } else {
      _med.liveVoiceLifecycle = LiveVoiceActive(
        active.gen,
        active.sessionId,
        event.state,
      );
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (_ses.disposed) return;
    if (_med.liveVoiceLifecycle case LiveVoiceActive(:final sessionId)
        when sessionId == event.sessionId) {
      final isUser = event.role == 'user';
      final reset =
          event.isFinal ||
          isUser != _med.liveVoiceTranscriptIsUser ||
          _med.liveVoiceTranscript.length > 600;
      _med.setLiveVoiceTranscript(
        reset ? event.text : '${_med.liveVoiceTranscript}${event.text}',
        isUser: isUser,
      );
    }
  }

  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) {
    if (_ses.disposed) return;
    if (_med.liveVoiceLifecycle case LiveVoiceActive(:final sessionId)
        when sessionId == event.sessionId) {
      try {
        final wav = base64Decode(event.wavBase64);
        if (wav.isNotEmpty) unawaited(BistreHostBridge.playWavBytes(wav));
      } on FormatException catch (e) {
        _folio.noteNonFatal('live_voice_audio_decode', e);
      }
    }
  }
}
