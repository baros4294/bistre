part of 'folio_controller.dart';

/// Multi-key vault management, hidden model filters, live catalog fill, export/import,
/// storage file manager, immediate steering, OS dictation, Live TTS, and Live Voice sessions.
extension FolioControllerMedia on FolioController {
  /// The last update error: shown only in Updates, never in the chat composer.
  String? get lastOtaDiagnostic => _lastOtaDiagnostic;
  String? get lastOtaDetail => _lastOtaDetail;
  String? get retryReasonDetail => _retryReasonDetail;

  /// Which automatic try the current wait follows; `null` when core did not say.
  int? get backoffAttempt => _backoffAttempt;
  List<EngineStorageFileEntry> get storageFiles => _storageFiles;
  String? get speakingNodeId => _speakingNodeId;
  bool get dictatingActive => _dictatingActive;
  bool get liveVoiceActive => _liveVoiceSessionId != null;
  String? get liveVoiceSessionId => _liveVoiceSessionId;
  String get liveVoiceState => _liveVoiceState;
  String? get liveVoiceError => _liveVoiceError;
  String get liveVoiceTranscript => _liveVoiceTranscript;

  /// Whether the transcript line is the user's words (else the model's).
  bool get liveVoiceTranscriptIsUser => _liveVoiceTranscriptIsUser;

  // --- Multi-key Vault Reveal & Management ---

  Future<List<String>> loadProviderApiKeys(String providerId) async {
    try {
      return await _gateway.getProviderApiKeys(providerId);
    } catch (e) {
      _noteNonFatal('load_provider_api_keys', e);
      return const <String>[];
    }
  }

  Future<bool> addProviderApiKey(String providerId, String rawInput) async {
    final clean = rawInput.trim();
    if (clean.isEmpty) return false;
    final List<String> existing;
    try {
      existing = await _gateway.getProviderApiKeys(providerId);
    } catch (e) {
      // Fail closed: never overwrite existing keys when the OS vault cannot be read.
      _fail(e);
      return false;
    }
    final merged = <String>[
      ...existing,
      for (final part in clean.split(RegExp(r'[\s,;]+')))
        if (part.trim().isNotEmpty && !existing.contains(part.trim()))
          part.trim(),
    ];
    if (merged.isEmpty) return false;
    return saveProviderApiKey(providerId, merged.join('\n'));
  }

  Future<bool> removeProviderApiKeyAt(String providerId, int index) async {
    final List<String> existing;
    try {
      existing = List<String>.of(await _gateway.getProviderApiKeys(providerId));
    } catch (e) {
      _fail(e);
      return false;
    }
    if (index < 0 || index >= existing.length) return false;
    existing.removeAt(index);
    if (existing.isEmpty) {
      await clearProviderApiKey(providerId);
      return true;
    }
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  Future<bool> promoteProviderApiKey(String providerId, int index) async {
    final List<String> existing;
    try {
      existing = List<String>.of(await _gateway.getProviderApiKeys(providerId));
    } catch (e) {
      _fail(e);
      return false;
    }
    if (index <= 0 || index >= existing.length) return false;
    final promoted = existing.removeAt(index);
    existing.insert(0, promoted);
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  // --- Persisted Fetched Models Cache (format v1, rebuilt on mismatch) ---

  static const int _kCachedModelsFormatVersion = 1;

  Future<void> _loadCachedModelsForProviders() async {
    for (final p in _providers) {
      await ensureCachedModelsLoaded(p.id);
    }
  }

  Future<void> ensureCachedModelsLoaded(String providerId) async {
    if (_modelsByProvider.containsKey(providerId)) return;
    try {
      final raw = await _gateway.getKvMeta(
        'provider.cached_models:$providerId',
      );
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?> ||
          decoded['v'] != _kCachedModelsFormatVersion ||
          decoded['models'] is! List<Object?>) {
        return;
      }
      final list = <EngineProviderModel>[];
      for (final item in decoded['models']! as List<Object?>) {
        if (item is Map<String, Object?>) {
          final id = (item['id'] as String? ?? '').trim();
          final name = (item['displayName'] as String? ?? '').trim();
          if (id.isNotEmpty) {
            list.add(
              EngineProviderModel(
                id: id,
                displayName: name.isEmpty ? id : name,
              ),
            );
          }
        }
      }
      if (list.isNotEmpty && !_disposed) {
        _modelsByProvider[providerId] = list;
        _notify();
      }
    } catch (e) {
      _noteNonFatal('cached_models_load', e);
    }
  }

  Future<void> _saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  ) async {
    try {
      final payload = jsonEncode(<String, Object?>{
        'v': _kCachedModelsFormatVersion,
        'models': <Map<String, String>>[
          for (final m in models)
            <String, String>{'id': m.id, 'displayName': m.displayName},
        ],
      });
      await _gateway.setKvMeta('provider.cached_models:$providerId', payload);
    } catch (e) {
      _noteNonFatal('cached_models_save', e);
    }
  }

  Future<void> removeModelForProvider(String providerId, String modelId) async {
    final current = List<EngineProviderModel>.of(
      _modelsByProvider[providerId] ?? const <EngineProviderModel>[],
    )..removeWhere((m) => m.id == modelId);
    _modelsByProvider[providerId] = current;
    await _saveCachedModels(providerId, current);
    _notify();
  }

  // --- Live Catalog Lookup ---

  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) async {
    try {
      var info = await _gateway.lookupModelCatalogInfo(providerId, modelId);
      if (info == null) {
        await _gateway.refreshPrices();
        info = await _gateway.lookupModelCatalogInfo(providerId, modelId);
      }
      return info;
    } catch (e) {
      _noteNonFatal('lookup_model_catalog_info', e);
      return null;
    }
  }

  // --- Export / Import & Storage File Manager ---

  Future<bool> exportCurrentThreadToFile(
    String filePath, {
    required String format,
    bool notifySuccess = true,
  }) async {
    final active = _activeThread;
    if (active == null) return false;
    try {
      final text = await _gateway.exportThread(
        threadId: active.id,
        format: format,
      );
      await File(filePath).writeAsString(text);
      if (notifySuccess) showToast(L10nKey.toastExported);
      return true;
    } catch (e) {
      _fail(e);
      showToast(
        L10nKey.byKey[FolioController.extractDiagnosticKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
      return false;
    }
  }

  Future<int> importThreadsFromFile(String filePath) async {
    try {
      final raw = await File(filePath).readAsString();
      final count = await _gateway.importThreadsJson(raw);
      _threads = _withoutPendingDeletes(await _gateway.listThreads());
      _health = await _gateway.getHealth();
      _storageStats = await _gateway.getStorageStats();
      showToast(L10nKey.toastImported);
      _notify();
      return count;
    } catch (e) {
      _fail(e);
      showToast(
        L10nKey.byKey[FolioController.extractDiagnosticKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
      return 0;
    }
  }

  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) async {
    try {
      final jsonText = await _gateway.exportSettingsJson();
      await File(filePath).writeAsString(jsonText);
      if (notifySuccess) showToast(L10nKey.toastExported);
      return true;
    } catch (e) {
      _fail(e);
      showToast(
        L10nKey.byKey[FolioController.extractDiagnosticKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
      return false;
    }
  }

  Future<bool> importSettingsFromFile(String filePath) async {
    final String raw;
    try {
      raw = await File(filePath).readAsString();
    } catch (e) {
      _fail(e);
      showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
      return false;
    }
    return importSettingsJson(raw);
  }

  /// Reloads every settings-backed collection after an import or reset so every view updates
  /// immediately without restarting Bistre.
  Future<void> _reloadAfterSettingsMutation() async {
    _assistantTools.clear();
    final (loadedAssistants, loadedProjects, rawUiPrefs) = await (
      _gateway.listAssistants(),
      _gateway.listProjects(),
      _gateway.getKvMeta(kUiPrefsKvKey),
    ).wait;
    _assistants = loadedAssistants;
    _projects = loadedProjects;
    if (rawUiPrefs == null || rawUiPrefs.trim().isEmpty) {
      _uiPrefs = const UiDisplayPrefs();
    } else {
      try {
        final decoded = jsonDecode(rawUiPrefs);
        _uiPrefs = decoded is Map<String, Object?>
            ? UiDisplayPrefs.fromJson(decoded)
            : const UiDisplayPrefs();
      } on FormatException catch (e) {
        _noteNonFatal('ui_prefs_reload', e);
        _uiPrefs = const UiDisplayPrefs();
      }
    }
    await _loadExtendedKvPrefs();
    await _loadAgentWorkspaceConfig();
    await loadAllAssistantTools();
    await refreshLibrary();
    appearance.value = _currentAppearance();
    _onLocaleSynced?.call(_settings.locale);
    _contextUsageKey = null;
    _syncContextUsage();
  }

  /// Imports settings JSON. A file that would loosen trust or the spending limit is not
  /// applied; a toast explains it and offers "Import anyway".
  Future<bool> importSettingsJson(
    String raw, {
    bool allowLoosening = false,
  }) async {
    try {
      _replaceSettings(
        await _gateway.importSettingsJson(raw, allowLoosening: allowLoosening),
      );
      await _reloadAfterSettingsMutation();
      showToast(L10nKey.toastImported);
      _notify();
      return true;
    } catch (e) {
      final key = FolioController.extractDiagnosticKey(e);
      if (key == 'diag.import.loosens_safety' && !allowLoosening) {
        showToast(
          L10nKey.diagImportLoosensSafety,
          actionKey: L10nKey.settingsImportAnyway,
          duration: const Duration(seconds: 12),
          onAction: () {
            dismissToast();
            unawaited(importSettingsJson(raw, allowLoosening: true));
          },
        );
        return false;
      }
      _lastDiagnosticKey = key;
      showToast(
        L10nKey.byKey[key] ?? L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
      _notify();
      return false;
    }
  }

  /// Resets all non-provider user settings to factory defaults while keeping chats and providers.
  Future<bool> resetUserSettings() async {
    try {
      _replaceSettings(await _gateway.resetUserSettings());
      await _reloadAfterSettingsMutation();
      showToast(L10nKey.toastSettingsReset);
      _notify();
      return true;
    } catch (e) {
      _fail(e);
      showToast(
        L10nKey.byKey[FolioController.extractDiagnosticKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
      return false;
    }
  }

  // --- Per-Assistant Tool & Agent Overrides ---

  AssistantToolConfig assistantToolsFor(String assistantId) =>
      _assistantTools[assistantId] ?? AssistantToolConfig.empty;

  AssistantToolConfig get activeAssistantTools {
    final id = activeAssistant?.id ?? '';
    return id.isEmpty ? AssistantToolConfig.empty : assistantToolsFor(id);
  }

  bool get activeAssistantHasToolOverrides =>
      activeAssistantTools.hasCustomOverrides;

  String _normalizePreset(String raw) =>
      (raw == 'parchment' || raw == 'parchment_safe') ? 'strict' : raw;

  String get effectiveTrustPreset => _normalizePreset(
    activeAssistantTools.trustPreset ?? _settings.trustPreset,
  );

  String get effectiveWebSearchEndpoint =>
      activeAssistantTools.webSearchEndpoint ?? _webSearchEndpoint;

  Future<void> loadAllAssistantTools() async {
    for (final a in _assistants) {
      try {
        final raw = await _gateway.getKvMeta(
          '${AssistantToolConfig.kvPrefix}${a.id}',
        );
        final parsed = AssistantToolConfig.fromJsonString(raw);
        if (parsed.isEmpty) {
          _assistantTools.remove(a.id);
        } else {
          _assistantTools[a.id] = parsed;
        }
      } catch (e) {
        _noteNonFatal('load_assistant_tools', e);
      }
    }
  }

  Future<void> saveAssistantTools(
    String assistantId,
    AssistantToolConfig config,
  ) async {
    final cleanId = assistantId.trim();
    if (cleanId.isEmpty) return;
    if (config.isEmpty) {
      _assistantTools.remove(cleanId);
    } else {
      _assistantTools[cleanId] = config;
    }
    _notify();
    try {
      await _gateway.setKvMeta(
        '${AssistantToolConfig.kvPrefix}$cleanId',
        config.isEmpty ? '' : config.toJsonString(),
      );
      _contextUsageKey = null;
      _syncContextUsage();
    } catch (e) {
      _noteNonFatal('save_assistant_tools', e);
    }
  }

  Future<void> setEffectiveTrustPreset(String preset) async {
    final normalized = _normalizePreset(preset);
    final asst = activeAssistant;
    if (asst != null && activeAssistantHasToolOverrides) {
      await saveAssistantTools(
        asst.id,
        activeAssistantTools.copyWith(trustPreset: normalized),
      );
    } else {
      await updateSettings(
        _settings.copyWith(trustPreset: normalized),
        quiet: true,
      );
    }
  }

  Future<void> setEffectiveWebSearchEndpoint(String endpoint) async {
    final clean = endpoint.trim();
    final asst = activeAssistant;
    if (asst != null && activeAssistantHasToolOverrides) {
      final liftPreset = clean.isNotEmpty && effectiveTrustPreset == 'off'
          ? 'guided_craft'
          : activeAssistantTools.trustPreset;
      await saveAssistantTools(
        asst.id,
        activeAssistantTools.copyWith(
          webSearchEndpoint: clean,
          trustPreset: liftPreset,
        ),
      );
    } else {
      if (clean.isNotEmpty &&
          _normalizePreset(_settings.trustPreset) == 'off') {
        await updateSettings(
          _settings.copyWith(trustPreset: 'guided_craft'),
          quiet: true,
        );
      }
      await setWebSearchEndpoint(clean);
    }
  }

  /// Settled spend per purpose over the last [days] days; `null` when it could not be read
  /// (logged with its diagnostic key).
  Future<List<EnginePurposeUsage>?> loadUsageByPurpose({int days = 30}) async {
    try {
      return await _gateway.getWalletUsageByPurpose(
        _clock().subtract(Duration(days: days)),
      );
    } catch (e) {
      _noteNonFatal('wallet_usage_by_purpose', e);
      return null;
    }
  }

  Future<void> refreshStorageFiles() async {
    try {
      _storageFiles = await _gateway.listStorageFiles();
      _storageStats = await _gateway.getStorageStats();
      _notify();
    } catch (e) {
      _noteNonFatal('list_storage_files', e);
    }
  }

  Future<void> deleteStorageFile(String relPath) async {
    try {
      await _gateway.deleteStorageFile(relPath);
      await refreshStorageFiles();
    } catch (e) {
      _fail(e);
    }
  }

  Future<int> cleanUnusedStorageFiles() async {
    try {
      final freed = await _gateway.cleanUnusedStorageFiles();
      await refreshStorageFiles();
      showToast(L10nKey.toastStorageCleaned);
      return freed;
    } catch (e) {
      _fail(e);
      return 0;
    }
  }

  // --- Immediate Steer Now ---

  Future<bool> steerActiveRunNow(String text) async {
    final active = _activeThread;
    final clean = text.trim();
    if (active == null || clean.isEmpty) return false;
    try {
      _lastDiagnosticKey = null;
      final committed = await _gateway.steerActiveRunNow(
        threadId: active.id,
        content: clean,
      );
      if (!_nodes.any((n) => n.id == committed.id)) {
        _nodes = <EngineNode>[..._nodes, committed];
      }
      _notify();
      return true;
    } catch (e) {
      _fail(e);
      return false;
    }
  }

  Future<void> promoteQueuedSteeringNow(EngineSteeringMessage item) async {
    await removeSteeringMessage(item.id);
    await steerActiveRunNow(item.content);
  }

  // --- OS Dictation Mic ---

  static const String _kDictateStatusPrefix = '__bistre_status:';
  static const int _kFallbackPcmMaxBytes = 16000 * 2 * 30;
  static const int _kFallbackPcmMinBytes = 16000 * 2 ~/ 4;

  void _notifyVoice() {
    if (!_disposed) voiceState.value++;
  }

  Future<String?> _captureAndTranscribeFallback(int seq) async {
    if (!BistreDesktopHost.canCaptureMic) return null;
    final pcm = BytesBuilder(copy: false);
    final done = Completer<bool>();
    _chatState.dictationFallbackCompleter = done;
    BistreDesktopHost.attachMicPcmListener((pcmBase64) {
      if (_chatState.dictationSeq != seq || done.isCompleted) return;
      try {
        final chunk = base64Decode(pcmBase64);
        final remaining = _kFallbackPcmMaxBytes - pcm.length;
        if (remaining > 0) {
          pcm.add(
            chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
          );
        }
        if (pcm.length >= _kFallbackPcmMaxBytes && !done.isCompleted) {
          done.complete(true);
        }
      } on FormatException {
        // Ignore malformed PCM chunk.
      }
    });
    final started = await BistreDesktopHost.startMicCapture();
    if (!started) {
      BistreDesktopHost.detachMicPcmListener();
      if (_chatState.dictationFallbackCompleter == done) {
        _chatState.dictationFallbackCompleter = null;
      }
      showToast(L10nKey.voiceDictateMicUnavailable, tone: ToastTone.error);
      return null;
    }
    final timeout = Timer(const Duration(seconds: 30), () {
      if (!done.isCompleted) done.complete(true);
    });
    final shouldTranscribe = await done.future;
    timeout.cancel();
    BistreDesktopHost.detachMicPcmListener();
    await BistreDesktopHost.stopMicCapture();
    if (_chatState.dictationFallbackCompleter == done) {
      _chatState.dictationFallbackCompleter = null;
    }
    if (!shouldTranscribe || _disposed) return null;
    final rawPcm = pcm.takeBytes();
    if (rawPcm.length < _kFallbackPcmMinBytes) {
      showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }
    final wav = _encodePcm16MonoWav(rawPcm, sampleRateHz: 16000);
    try {
      final text = (await _gateway.transcribeDictationAudio(wav)).trim();
      if (text.isEmpty) {
        showToast(L10nKey.voiceDictateNoSpeech);
        return null;
      }
      return text;
    } catch (e) {
      _noteNonFatal('dictate_audio_fallback', e);
      final key = FolioController.extractDiagnosticKey(e);
      showToast(
        L10nKey.byKey[key] ?? L10nKey.voiceDictateMicUnavailable,
        tone: ToastTone.error,
      );
      return null;
    }
  }

  static Uint8List _encodePcm16MonoWav(
    Uint8List pcm, {
    required int sampleRateHz,
  }) {
    final dataLen = pcm.length;
    final out = Uint8List(44 + dataLen);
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
    out.setRange(44, 44 + dataLen, pcm);
    return out;
  }

  Future<String?> dictateVoiceOnce() async {
    if (_dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) {
      await stopLiveVoice();
    }
    final seq = ++_chatState.dictationSeq;
    _chatState.dictationPaused = false;
    _dictatingActive = true;
    showToast(L10nKey.voicePillListeningToast);
    _notifyVoice();
    try {
      final raw = await BistreDesktopHost.dictateVoiceOnce();
      if (_chatState.dictationSeq != seq) return null;
      final text = (raw ?? '').trim();
      if (text.startsWith(_kDictateStatusPrefix)) {
        final code = text.substring(_kDictateStatusPrefix.length);
        switch (code) {
          case 'mic_unavailable':
            if (BistreDesktopHost.canCaptureMic) {
              return await _captureAndTranscribeFallback(seq);
            }
            showToast(
              L10nKey.voiceDictateMicUnavailable,
              tone: ToastTone.error,
            );
          case 'cancelled':
            if (!_chatState.dictationPaused) {
              showToast(L10nKey.voiceDictateCancelled);
            }
          default:
            showToast(L10nKey.voiceDictateNoSpeech);
        }
        return null;
      }
      if (text.isEmpty) {
        if (!_chatState.dictationPaused) {
          showToast(L10nKey.voiceDictateNoSpeech);
        }
        return null;
      }
      return text;
    } finally {
      if (_chatState.dictationSeq == seq) {
        _dictatingActive = false;
        _notifyVoice();
      }
    }
  }

  Future<void> pauseDictation() async {
    _chatState.dictationSeq++;
    _chatState.dictationPaused = true;
    _dictatingActive = false;
    final pending = _chatState.dictationFallbackCompleter;
    _chatState.dictationFallbackCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    _notifyVoice();
    await BistreDesktopHost.stopVoiceDictation();
  }

  Future<void> resumeDictation() async {
    _chatState.dictationPaused = false;
    _notifyVoice();
    await continueDictationIntoComposer();
  }

  Future<void> stopDictation() async {
    final pending = _chatState.dictationFallbackCompleter;
    _chatState.dictationFallbackCompleter = null;
    if (pending != null && !pending.isCompleted) {
      _chatState.dictationPaused = false;
      _dictatingActive = false;
      _notifyVoice();
      pending.complete(true);
      return;
    }
    _chatState.dictationSeq++;
    _chatState.dictationPaused = false;
    _dictatingActive = false;
    _notifyVoice();
    await BistreDesktopHost.stopVoiceDictation();
  }

  Future<void> continueDictationIntoComposer() async {
    final heard = await dictateVoiceOnce();
    if (heard != null && heard.isNotEmpty) {
      insertDraftText(heard);
    }
  }

  Future<void> escalateDictationToLiveVoice() async {
    await stopDictation();
    await toggleLiveVoiceSession();
  }

  // --- Live TTS Playback & Live Voice Audio-to-Audio Pill ---

  Future<void> speakAssistantMessage(String nodeId, String text) async {
    if (_speakingNodeId == nodeId) {
      await stopSpeaking();
      return;
    }
    await stopSpeaking();
    final plain = markdownToPlainText(text).trim();
    if (plain.isEmpty) return;
    _speakingNodeId = nodeId;
    _notifyVoice();
    try {
      // Settings > Default models names the speech model; without one the system voice reads.
      final speech = readAloudModel;
      if (speech != null) {
        final wavBytes = await _gateway.synthesizeSpeech(
          providerId: speech.provider.id,
          modelId: speech.modelId,
          text: plain,
        );
        if (wavBytes.isNotEmpty) {
          await BistreDesktopHost.playWavBytes(
            wavBytes,
            waitForCompletion: true,
          );
          return;
        }
      }
      final spoke = await BistreDesktopHost.speakTextAloud(plain);
      if (!spoke && _speakingNodeId == nodeId) {
        showToast(L10nKey.toastReadAloudUnavailable);
      }
    } catch (e) {
      _noteNonFatal('speak_assistant_message', e);
      final spoke = await BistreDesktopHost.speakTextAloud(plain);
      if (!spoke && _speakingNodeId == nodeId) {
        showToast(L10nKey.toastReadAloudUnavailable);
      }
    } finally {
      if (_speakingNodeId == nodeId) {
        _speakingNodeId = null;
        _notifyVoice();
      }
    }
  }

  Future<void> stopSpeaking() async {
    _speakingNodeId = null;
    await BistreDesktopHost.stopAudioPlayback();
    _notifyVoice();
  }

  Future<void> toggleLiveVoiceSession() async {
    if (_liveVoiceConnecting) return;
    if (_liveVoiceSessionId != null) {
      await stopLiveVoice();
      return;
    }
    if (_dictatingActive || _chatState.dictationPaused) {
      await stopDictation();
    }
    final provider = activeProvider;
    final model = activeModelId.trim();
    if (provider == null || model.isEmpty) {
      _lastDiagnosticKey = 'diag.provider.not_configured';
      _notify();
      return;
    }
    // Non-realtime dialects (Anthropic / Custom OpenAI) run a clean hands-free voice loop
    // (OS dictation -> send passage -> read aloud reply) instead of failing with unsupported WS.
    final supportsRealtime =
        provider.dialect == 'openai' || provider.dialect == 'google_gemini';
    if (!supportsRealtime) {
      _chatState.liveVoiceHandsFree = true;
      _liveVoiceSessionId = 'hands_free';
      _liveVoiceError = null;
      _liveVoiceTranscript = '';
      _liveVoiceState = 'listening';
      _notifyVoice();
      await runHandsFreeVoiceTurn();
      return;
    }
    _chatState.liveVoiceHandsFree = false;
    _liveVoiceConnecting = true;
    _liveVoiceError = null;
    _liveVoiceTranscript = '';
    _liveVoiceState = 'connecting';
    _notifyVoice();
    try {
      final assistant = activeAssistant;
      final sysPrompt =
          _activeThread?.systemPromptOverride ?? assistant?.systemPrompt ?? '';
      final sid = await _gateway.startLiveVoiceSession(
        providerId: provider.id,
        modelId: model,
        // Core picks the provider's default voice.
        voice: '',
        systemPrompt: sysPrompt,
      );
      if (_disposed) {
        unawaited(_gateway.stopLiveVoiceSession(sid));
        return;
      }
      _liveVoiceSessionId = sid;
      BistreDesktopHost.attachMicPcmListener((pcmBase64) {
        final activeSid = _liveVoiceSessionId;
        if (activeSid != null) {
          unawaited(
            _gateway.sendLiveVoicePcmChunk(
              sessionId: activeSid,
              pcmBase64: pcmBase64,
            ),
          );
        }
      });
      if (!await BistreDesktopHost.startMicCapture()) {
        await stopLiveVoice();
        _liveVoiceState = 'error';
        _liveVoiceError = 'diag.voice.mic_unavailable';
      }
      _notifyVoice();
    } catch (e) {
      _liveVoiceSessionId = null;
      _liveVoiceState = 'error';
      _liveVoiceError = FolioController.extractDiagnosticKey(e);
      _notifyVoice();
    } finally {
      _liveVoiceConnecting = false;
    }
  }

  Future<void> runHandsFreeVoiceTurn() async {
    if (_liveVoiceSessionId != 'hands_free') return;
    _liveVoiceState = 'listening';
    _notifyVoice();
    final raw = await BistreDesktopHost.dictateVoiceOnce();
    final heard = (raw ?? '').trim();
    if (_liveVoiceSessionId != 'hands_free') return;
    if (heard.isEmpty || heard.startsWith(_kDictateStatusPrefix)) {
      if (heard.endsWith('mic_unavailable')) {
        showToast(L10nKey.voiceDictateMicUnavailable, tone: ToastTone.error);
      } else {
        showToast(L10nKey.voiceDictateNoSpeech);
      }
      return;
    }
    _liveVoiceTranscript = heard;
    _liveVoiceTranscriptIsUser = true;
    _notifyVoice();
    await submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final sid = _liveVoiceSessionId;
    final wasHandsFree = _chatState.liveVoiceHandsFree;
    _chatState.liveVoiceHandsFree = false;
    _liveVoiceSessionId = null;
    _liveVoiceState = 'idle';
    // Ending also dismisses a failed session's notice.
    _liveVoiceError = null;
    if (wasHandsFree) {
      await BistreDesktopHost.stopVoiceDictation();
    }
    BistreDesktopHost.detachMicPcmListener();
    await BistreDesktopHost.stopMicCapture();
    await BistreDesktopHost.stopAudioPlayback();
    if (sid != null && sid != 'hands_free') {
      try {
        await _gateway.stopLiveVoiceSession(sid);
      } catch (e) {
        _noteNonFatal('stop_live_voice', e);
      }
    }
    _notifyVoice();
  }

  void _handleLiveVoiceStateEvent(LiveVoiceStateEvent event) {
    if ((_liveVoiceSessionId == null && !_liveVoiceConnecting) ||
        (_liveVoiceSessionId != null &&
            event.sessionId != _liveVoiceSessionId)) {
      return;
    }
    _liveVoiceState = event.state;
    if (event.state == 'error') {
      _liveVoiceError = FolioController.extractDiagnosticKey(
        event.detail ?? '',
      );
      _liveVoiceSessionId = null;
      BistreDesktopHost.detachMicPcmListener();
      unawaited(BistreDesktopHost.stopMicCapture());
    } else if (event.state == 'closed') {
      _liveVoiceSessionId = null;
      BistreDesktopHost.detachMicPcmListener();
      unawaited(BistreDesktopHost.stopMicCapture());
    }
    _notifyVoice();
  }

  void _handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (event.sessionId != _liveVoiceSessionId) return;
    final isUser = event.role == 'user';
    if (event.isFinal ||
        isUser != _liveVoiceTranscriptIsUser ||
        _liveVoiceTranscript.length > 600) {
      _liveVoiceTranscript = event.text;
      _liveVoiceTranscriptIsUser = isUser;
    } else {
      _liveVoiceTranscript = '$_liveVoiceTranscript${event.text}';
    }
    _notifyVoice();
  }

  void _handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) {
    if (event.sessionId != _liveVoiceSessionId) return;
    try {
      final wavBytes = base64Decode(event.wavBase64);
      if (wavBytes.isNotEmpty) {
        unawaited(BistreDesktopHost.playWavBytes(wavBytes));
      }
    } on FormatException {
      // Ignore malformed audio chunk.
    }
  }

  Future<void> _handleHostActionRequested(
    HostActionRequestedEvent event,
  ) async {
    if (event.requestId.isEmpty) return;
    Map<String, Object?> parsed;
    try {
      final decoded = jsonDecode(event.actionJson);
      parsed = decoded is Map<String, Object?>
          ? decoded
          : const <String, Object?>{};
    } on FormatException {
      await _gateway.respondHostAction(
        requestId: event.requestId,
        ok: false,
        outputText: 'Malformed host action payload.',
      );
      return;
    }
    if (parsed['action'] == 'termux_shell') {
      final res = await BistrePowerGuardHost.runTermuxShell(
        command: parsed['command'] as String? ?? '',
        workDir: parsed['work_dir'] as String?,
        timeoutMs: (parsed['timeout_ms'] as num?)?.toInt() ?? 30000,
      );
      await _gateway.respondHostAction(
        requestId: event.requestId,
        ok: res.ok,
        outputText: res.outputText,
      );
      return;
    }
    final res = await BistreDesktopHost.runComputerUseAction(parsed);
    await _gateway.respondHostAction(
      requestId: event.requestId,
      ok: res['ok'] as bool? ?? false,
      outputText: res['outputText'] as String? ?? '',
      imageBase64: res['imageBase64'] as String?,
    );
  }
}
