import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/feed/plain_preview.dart';
import 'assistant_tool_config.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';
import 'ui_display_prefs.dart';

/// Multi-key vault management, hidden model filters, live catalog fill, export/import,
/// storage file manager, immediate steering, OS dictation, Live TTS, and Live Voice sessions.
mixin FolioMediaMixin on FolioControllerBase {
  /// The last update error: shown only in Updates, never in the chat composer.
  String? get lastOtaDiagnostic => catalog.lastOtaDiagnostic;
  String? get lastOtaDetail => catalog.lastOtaDetail;
  String? get retryReasonDetail => session.retryReasonDetail;

  /// Which automatic try the current wait follows; `null` when core did not say.
  int? get backoffAttempt => session.backoffAttempt;
  List<EngineStorageFileEntry> get storageFiles => catalog.storageFiles;
  String? get speakingNodeId => media.speakingNodeId;
  bool get dictatingActive => media.dictatingActive;
  bool get liveVoiceActive => media.liveVoiceSessionId != null;
  String? get liveVoiceSessionId => media.liveVoiceSessionId;
  String get liveVoiceState => media.liveVoiceState;
  String? get liveVoiceError => media.liveVoiceError;
  String get liveVoiceTranscript => media.liveVoiceTranscript;

  /// Whether the transcript line is the user's words (else the model's).
  bool get liveVoiceTranscriptIsUser => media.liveVoiceTranscriptIsUser;

  // --- Multi-key Vault Reveal & Management ---

  Future<List<String>> loadProviderApiKeys(String providerId) async {
    final pending = catalog.pendingDeletes.effectiveApiKeys(providerId);
    if (pending != null) return pending;
    return runNonFatal(
      'load_provider_api_keys',
      () => gateway.getProviderApiKeys(providerId),
      const <String>[],
    );
  }

  int _ttsEpoch = 0;

  // Fail closed: never overwrite existing keys when the OS vault cannot be read.
  Future<List<String>?> _readProviderKeysOrFail(String providerId) =>
      guardNullable(
        () async =>
            List<String>.of(await gateway.getProviderApiKeys(providerId)),
      );

  Future<bool> addProviderApiKey(String providerId, String rawInput) async {
    final clean = rawInput.trim();
    if (clean.isEmpty) return false;
    await catalog.pendingDeletes.commitApiKeyNow(this, providerId);
    final existing = await _readProviderKeysOrFail(providerId);
    if (existing == null) return false;
    final merged = <String>[
      ...existing,
      for (final part in clean.split(RegExp(r'[\s,;]+')))
        if (part.trim().isNotEmpty && !existing.contains(part.trim()))
          part.trim(),
    ];
    if (merged.isEmpty) return false;
    return saveProviderApiKey(providerId, merged.join('\n'));
  }

  Future<bool> removeProviderApiKeyAt(String providerId, int index) => catalog
      .pendingDeletes
      .stageApiKeyDelete(this, providerId, removeIndex: index);

  Future<bool> promoteProviderApiKey(String providerId, int index) async {
    await catalog.pendingDeletes.commitApiKeyNow(this, providerId);
    final existing = await _readProviderKeysOrFail(providerId);
    if (existing == null || index <= 0 || index >= existing.length) {
      return false;
    }
    final promoted = existing.removeAt(index);
    existing.insert(0, promoted);
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  // --- Persisted Fetched Models Cache (format v1, rebuilt on mismatch) ---

  static const int _kCachedModelsFormatVersion = 1;

  Future<void> loadCachedModelsForProviders() async {
    final seen = <String>{};
    final missingIds = <String>[
      for (final p in catalog.providers)
        if (!catalog.modelsByProvider.containsKey(p.id) && seen.add(p.id)) p.id,
    ];
    if (missingIds.isEmpty) return;
    var loadedAny = false;
    await runBoundedConcurrency<String>(missingIds, (providerId) async {
      if (session.disposed) return;
      if (await _loadCachedModelsEntry(providerId)) loadedAny = true;
    });
    if (loadedAny && !session.disposed) notify(StoreMask.catalog);
  }

  Future<void> ensureCachedModelsLoaded(String providerId) async {
    if (await _loadCachedModelsEntry(providerId) && !session.disposed) {
      notify(StoreMask.catalog);
    }
  }

  Future<bool> _loadCachedModelsEntry(String providerId) async {
    if (catalog.modelsByProvider.containsKey(providerId)) return false;
    return runNonFatal('cached_models_load', () async {
      final raw = await gateway.getKvMeta('provider.cached_models:$providerId');
      if (raw == null || raw.trim().isEmpty) return false;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?> ||
          decoded['v'] != _kCachedModelsFormatVersion ||
          decoded['models'] is! List<Object?>) {
        return false;
      }
      final list = <EngineProviderModel>[
        for (final item in decoded['models']! as List<Object?>)
          if (item case {'id': final String rawId})
            if (rawId.trim() case final id when id.isNotEmpty)
              EngineProviderModel(
                id: id,
                displayName: switch (item['displayName']) {
                  final String n when n.trim().isNotEmpty => n.trim(),
                  _ => id,
                },
              ),
      ];
      if (list.isEmpty || session.disposed) return false;
      catalog.modelsByProvider[providerId] = list;
      return true;
    }, false);
  }

  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  ) => runNonFatal<void>('cached_models_save', () async {
    final payload = jsonEncode(<String, Object?>{
      'v': _kCachedModelsFormatVersion,
      'models': <Map<String, String>>[
        for (final m in models)
          <String, String>{'id': m.id, 'displayName': m.displayName},
      ],
    });
    await gateway.setKvMeta('provider.cached_models:$providerId', payload);
  }, null);

  Future<void> removeModelForProvider(String providerId, String modelId) async {
    final current = List<EngineProviderModel>.of(
      catalog.modelsByProvider[providerId] ?? const <EngineProviderModel>[],
    )..removeWhere((m) => m.id == modelId);
    catalog.modelsByProvider[providerId] = current;
    await saveCachedModels(providerId, current);
    notify(StoreMask.catalog);
  }

  // --- Live Catalog Lookup ---

  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) => runNonFatal('lookup_model_catalog_info', () async {
    var info = await gateway.lookupModelCatalogInfo(providerId, modelId);
    if (info == null) {
      await gateway.refreshPrices();
      info = await gateway.lookupModelCatalogInfo(providerId, modelId);
    }
    return info;
  }, null);

  // --- Export / Import & Storage File Manager ---

  Future<bool> exportCurrentThreadToFile(
    String filePath, {
    required String format,
    bool notifySuccess = true,
  }) async {
    final active = threadStore.activeThread;
    if (active == null) return false;
    return guardControllerBoolToast(this, () async {
      final text = await gateway.exportThread(
        threadId: active.id,
        format: format,
      );
      await File(filePath).writeAsString(text);
    }, notifySuccess ? L10nKey.toastExported : null);
  }

  Future<int> importThreadsFromFile(String filePath) async {
    try {
      final raw = await readFileStringCapped(
        File(filePath),
        kMaxImportJsonBytes,
      );
      final count = await gateway.importThreadsJson(raw);
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      await refreshHealthAndStorageStats(this);
      showToast(L10nKey.toastImported);
      notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
      return count;
    } catch (e) {
      failControllerWithToast(this, e);
      return 0;
    }
  }

  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) => guardControllerBoolToast(this, () async {
    await File(filePath).writeAsString(await gateway.exportSettingsJson());
  }, notifySuccess ? L10nKey.toastExported : null);

  Future<bool> importSettingsFromFile(String filePath) async {
    try {
      return await importSettingsJson(
        await readFileStringCapped(File(filePath), kMaxImportJsonBytes),
      );
    } catch (e) {
      failControllerWithToast(this, e);
      return false;
    }
  }

  /// Reloads every settings-backed collection after an import or reset so every view updates
  /// immediately without restarting Bistre.
  Future<void> _reloadAfterSettingsMutation() async {
    catalog.assistantTools.clear();
    final (loadedAssistants, loadedProjects, rawUiPrefs) = await (
      gateway.listAssistants(),
      gateway.listProjects(),
      gateway.getKvMeta(kUiPrefsKvKey),
    ).wait;
    catalog.assistants = loadedAssistants;
    catalog.projects = loadedProjects;
    if (rawUiPrefs == null || rawUiPrefs.trim().isEmpty) {
      prefs.uiPrefs = const UiDisplayPrefs();
    } else {
      try {
        final decoded = jsonDecode(rawUiPrefs);
        prefs.uiPrefs = decoded is Map<String, Object?>
            ? UiDisplayPrefs.fromJson(decoded)
            : const UiDisplayPrefs();
      } on FormatException catch (e) {
        noteNonFatal('ui_prefs_reload', e);
        prefs.uiPrefs = const UiDisplayPrefs();
      }
    }
    await loadExtendedKvPrefs();
    await loadAgentWorkspaceConfig();
    await loadAllAssistantTools();
    await refreshLibrary();
    if (session.disposed) return;
    appearance.value = currentAppearance();
    await onLocaleSynced?.call(prefs.settings.locale);
    threadStore.contextUsageKey = null;
    syncContextUsage();
  }

  /// Imports settings JSON. A file that would loosen trust or the spending limit is not
  /// applied; a toast explains it and offers "Import anyway".
  Future<bool> importSettingsJson(
    String raw, {
    bool allowLoosening = false,
  }) async {
    try {
      replaceSettings(
        await gateway.importSettingsJson(raw, allowLoosening: allowLoosening),
      );
      await _reloadAfterSettingsMutation();
      showToast(L10nKey.toastImported);
      notify(StoreMask.provider | StoreMask.prefsAppearance);
      return true;
    } catch (e) {
      final key = FolioControllerBase.extractDiagKey(e);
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
      failControllerWithToast(this, e);
      return false;
    }
  }

  /// Resets all non-provider user settings to factory defaults while keeping chats and providers.
  Future<bool> resetUserSettings() => guardControllerBoolToast(this, () async {
    replaceSettings(await gateway.resetUserSettings());
    await _reloadAfterSettingsMutation();
    notify(StoreMask.provider | StoreMask.prefsAppearance);
  }, L10nKey.toastSettingsReset);

  // --- Per-Assistant Tool & Agent Overrides ---

  AssistantToolConfig assistantToolsFor(String assistantId) =>
      catalog.assistantTools[assistantId] ?? AssistantToolConfig.empty;

  AssistantToolConfig get activeAssistantTools {
    final id = activeAssistant?.id ?? '';
    return id.isEmpty ? AssistantToolConfig.empty : assistantToolsFor(id);
  }

  bool get activeAssistantHasToolOverrides =>
      activeAssistantTools.hasCustomOverrides;

  String _normalizePreset(String raw) =>
      (raw == 'parchment' || raw == 'parchment_safe') ? 'strict' : raw;

  String get effectiveTrustPreset => _normalizePreset(
    activeAssistantTools.trustPreset ?? prefs.settings.trustPreset,
  );

  String get effectiveWebSearchEndpoint =>
      activeAssistantTools.webSearchEndpoint ?? catalog.webSearchEndpoint;

  void _setAssistantToolsEntry(String id, AssistantToolConfig? config) {
    if (config == null || config.isEmpty) {
      catalog.assistantTools.remove(id);
    } else {
      catalog.assistantTools[id] = config;
    }
  }

  Future<void> loadAllAssistantTools() => runBoundedConcurrency<String>(
    <String>[for (final a in catalog.assistants) a.id],
    (assistantId) => runNonFatal<void>('load_assistant_tools', () async {
      if (session.disposed) return;
      final raw = await gateway.getKvMeta(
        '${AssistantToolConfig.kvPrefix}$assistantId',
      );
      if (session.disposed) return;
      _setAssistantToolsEntry(
        assistantId,
        AssistantToolConfig.fromJsonString(raw),
      );
    }, null),
  );

  Future<void> saveAssistantTools(
    String assistantId,
    AssistantToolConfig config,
  ) async {
    final cleanId = assistantId.trim();
    if (cleanId.isEmpty) return;
    final prev = catalog.assistantTools[cleanId];
    _setAssistantToolsEntry(cleanId, config);
    notify(StoreMask.catalog);
    final ok = await persistControllerKv(
      this,
      '${AssistantToolConfig.kvPrefix}$cleanId',
      config.isEmpty ? '' : config.toJsonString(),
      revert: () {
        final still = config.isEmpty
            ? !catalog.assistantTools.containsKey(cleanId)
            : identical(catalog.assistantTools[cleanId], config);
        if (still) _setAssistantToolsEntry(cleanId, prev);
      },
    );
    if (ok && !session.disposed) {
      threadStore.contextUsageKey = null;
      syncContextUsage();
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
        prefs.settings.copyWith(trustPreset: normalized),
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
          _normalizePreset(prefs.settings.trustPreset) == 'off') {
        await updateSettings(
          prefs.settings.copyWith(trustPreset: 'guided_craft'),
          quiet: true,
        );
      }
      await setWebSearchEndpoint(clean);
    }
  }

  /// Settled spend per purpose over the last [days] days; `null` when it could not be read
  /// (logged with its diagnostic key).
  Future<List<EnginePurposeUsage>?> loadUsageByPurpose({int days = 30}) =>
      runNonFatal(
        'wallet_usage_by_purpose',
        () => gateway.getWalletUsageByPurpose(
          clock().subtract(Duration(days: days)),
        ),
        null,
      );

  Future<void> refreshStorageFiles() =>
      runNonFatal<void>('list_storage_files', () async {
        catalog.storageFiles = await gateway.listStorageFiles();
        catalog.storageStats = await gateway.getStorageStats();
        notify(StoreMask.catalog);
      }, null);

  Future<void> deleteStorageFile(String relPath) => guardVoid(() async {
    await gateway.deleteStorageFile(relPath);
    await refreshStorageFiles();
  });

  Future<int> cleanUnusedStorageFiles() async =>
      await guardNullable<int>(() async {
        final freed = await gateway.cleanUnusedStorageFiles();
        await refreshStorageFiles();
        if (prefs.settingsOpen) clearSettingsDiagnostic();
        showToast(L10nKey.toastStorageCleaned);
        return freed;
      }) ??
      0;

  // --- OS Dictation Mic ---

  static const String _kDictateStatusPrefix = '__bistre_status:';
  static const int _kFallbackPcmMaxBytes = 16000 * 2 * 30;
  static const int _kFallbackPcmMinBytes = 16000 * 2 ~/ 4;

  void _notifyVoice() {
    if (!session.disposed) voiceState.value++;
  }

  Future<String?> _captureAndTranscribeFallback(int seq) async {
    if (!BistreDesktopHost.canCaptureMic) return null;
    final pcm = BytesBuilder(copy: false);
    final done = Completer<bool>();
    session.chatState.dictationFallbackCompleter = done;
    BistreDesktopHost.attachMicPcmListener((pcmBase64) {
      if (session.chatState.dictationSeq != seq || done.isCompleted) return;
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
      if (session.chatState.dictationFallbackCompleter == done) {
        session.chatState.dictationFallbackCompleter = null;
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
    if (session.chatState.dictationFallbackCompleter == done) {
      session.chatState.dictationFallbackCompleter = null;
    }
    if (!shouldTranscribe || session.disposed) return null;
    final rawPcm = pcm.takeBytes();
    if (rawPcm.length < _kFallbackPcmMinBytes) {
      showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }
    final wav = _encodePcm16MonoWav(rawPcm, sampleRateHz: 16000);
    try {
      final text = (await gateway.transcribeDictationAudio(wav)).trim();
      if (text.isEmpty) {
        showToast(L10nKey.voiceDictateNoSpeech);
        return null;
      }
      return text;
    } catch (e) {
      noteNonFatal('dictate_audio_fallback', e);
      final key = FolioControllerBase.extractDiagKey(e);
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
    if (media.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) {
      await stopLiveVoice();
    }
    final seq = ++session.chatState.dictationSeq;
    session.chatState.dictationPaused = false;
    media.dictatingActive = true;
    showToast(L10nKey.voicePillListeningToast);
    _notifyVoice();
    try {
      final raw = await BistreDesktopHost.dictateVoiceOnce();
      if (session.chatState.dictationSeq != seq) return null;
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
            if (!session.chatState.dictationPaused) {
              showToast(L10nKey.voiceDictateCancelled);
            }
          default:
            showToast(L10nKey.voiceDictateNoSpeech);
        }
        return null;
      }
      if (text.isEmpty) {
        if (!session.chatState.dictationPaused) {
          showToast(L10nKey.voiceDictateNoSpeech);
        }
        return null;
      }
      return text;
    } finally {
      if (session.chatState.dictationSeq == seq) {
        media.dictatingActive = false;
        _notifyVoice();
      }
    }
  }

  Future<void> pauseDictation() async {
    session.chatState.dictationSeq++;
    session.chatState.dictationPaused = true;
    media.dictatingActive = false;
    final pending = session.chatState.dictationFallbackCompleter;
    session.chatState.dictationFallbackCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    _notifyVoice();
    await BistreDesktopHost.stopVoiceDictation();
  }

  Future<void> resumeDictation() async {
    session.chatState.dictationPaused = false;
    _notifyVoice();
    await continueDictationIntoComposer();
  }

  Future<void> stopDictation() async {
    final pending = session.chatState.dictationFallbackCompleter;
    session.chatState.dictationFallbackCompleter = null;
    if (pending != null && !pending.isCompleted) {
      session.chatState.dictationPaused = false;
      media.dictatingActive = false;
      _notifyVoice();
      pending.complete(true);
      return;
    }
    session.chatState.dictationPaused = false;
    media.dictatingActive = false;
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

  Future<void> _speakWithSystemVoice(
    String nodeId,
    String plain,
    int epoch,
  ) async {
    if (_ttsEpoch != epoch || session.disposed) return;
    final spoke = await BistreDesktopHost.speakTextAloud(plain);
    if (!spoke && _ttsEpoch == epoch && media.speakingNodeId == nodeId) {
      showToast(L10nKey.toastReadAloudUnavailable);
    }
  }

  Future<void> speakAssistantMessage(String nodeId, String text) async {
    if (media.speakingNodeId == nodeId) {
      await stopSpeaking();
      return;
    }
    await stopSpeaking();
    final plain = markdownToPlainText(text).trim();
    if (plain.isEmpty) return;
    final epoch = ++_ttsEpoch;
    media.speakingNodeId = nodeId;
    _notifyVoice();
    try {
      // Settings > Default models names the speech model; without one the system voice reads.
      final speech = readAloudModel;
      if (speech != null) {
        final wavBytes = await gateway.synthesizeSpeech(
          providerId: speech.provider.id,
          modelId: speech.modelId,
          text: plain,
        );
        if (_ttsEpoch != epoch || session.disposed) return;
        if (wavBytes.isNotEmpty) {
          final played = await BistreDesktopHost.playWavBytes(
            wavBytes,
            waitForCompletion: true,
          );
          if (played) return;
        }
      }
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } catch (e) {
      noteNonFatal('speak_assistant_message', e);
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } finally {
      if (_ttsEpoch == epoch && media.speakingNodeId == nodeId) {
        media.speakingNodeId = null;
        _notifyVoice();
      }
    }
  }

  Future<void> stopSpeaking() async {
    _ttsEpoch++;
    media.speakingNodeId = null;
    await BistreDesktopHost.stopAudioPlayback();
    _notifyVoice();
  }

  Future<void> toggleLiveVoiceSession() async {
    if (media.liveVoiceConnecting) return;
    if (media.liveVoiceSessionId != null) {
      await stopLiveVoice();
      return;
    }
    if (media.dictatingActive || session.chatState.dictationPaused) {
      await stopDictation();
    }
    final provider = activeProvider;
    final model = activeModelId.trim();
    if (provider == null || model.isEmpty) {
      session.lastDiagnosticKey = 'diag.provider.not_configured';
      notify(StoreMask.sessionComposer);
      return;
    }
    // Non-realtime dialects (Anthropic / Custom OpenAI) run a clean hands-free voice loop
    // (OS dictation -> send passage -> read aloud reply) instead of failing with unsupported WS.
    final supportsRealtime =
        provider.dialect == 'openai' || provider.dialect == 'google_gemini';
    if (!supportsRealtime) {
      session.chatState.liveVoiceHandsFree = true;
      media.liveVoiceSessionId = 'hands_free';
      media.liveVoiceError = null;
      media.liveVoiceTranscript = '';
      media.liveVoiceState = 'listening';
      _notifyVoice();
      await runHandsFreeVoiceTurn();
      return;
    }
    session.chatState.liveVoiceHandsFree = false;
    media.liveVoiceConnecting = true;
    media.liveVoiceError = null;
    media.liveVoiceTranscript = '';
    media.liveVoiceState = 'connecting';
    _notifyVoice();
    try {
      final assistant = activeAssistant;
      final sysPrompt =
          threadStore.activeThread?.systemPromptOverride ??
          assistant?.systemPrompt ??
          '';
      final sid = await gateway.startLiveVoiceSession(
        providerId: provider.id,
        modelId: model,
        // Core picks the provider's default voice.
        voice: '',
        systemPrompt: sysPrompt,
      );
      if (session.disposed) {
        unawaited(gateway.stopLiveVoiceSession(sid));
        return;
      }
      media.liveVoiceSessionId = sid;
      BistreDesktopHost.attachMicPcmListener((pcmBase64) {
        final activeSid = media.liveVoiceSessionId;
        if (activeSid != null) {
          unawaited(
            gateway.sendLiveVoicePcmChunk(
              sessionId: activeSid,
              pcmBase64: pcmBase64,
            ),
          );
        }
      });
      if (!await BistreDesktopHost.startMicCapture()) {
        await stopLiveVoice();
        media.liveVoiceState = 'error';
        media.liveVoiceError = 'diag.voice.mic_unavailable';
      }
      _notifyVoice();
    } catch (e) {
      media.liveVoiceSessionId = null;
      media.liveVoiceState = 'error';
      media.liveVoiceError = FolioControllerBase.extractDiagKey(e);
      _notifyVoice();
    } finally {
      media.liveVoiceConnecting = false;
    }
  }

  Future<void> runHandsFreeVoiceTurn() async {
    if (media.liveVoiceSessionId != 'hands_free') return;
    media.liveVoiceState = 'listening';
    _notifyVoice();
    final raw = await BistreDesktopHost.dictateVoiceOnce();
    final heard = (raw ?? '').trim();
    if (media.liveVoiceSessionId != 'hands_free') return;
    if (heard.isEmpty || heard.startsWith(_kDictateStatusPrefix)) {
      if (heard.endsWith('mic_unavailable')) {
        showToast(L10nKey.voiceDictateMicUnavailable, tone: ToastTone.error);
      } else {
        showToast(L10nKey.voiceDictateNoSpeech);
      }
      return;
    }
    media.liveVoiceTranscript = heard;
    media.liveVoiceTranscriptIsUser = true;
    _notifyVoice();
    await submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final sid = media.liveVoiceSessionId;
    final wasHandsFree = session.chatState.liveVoiceHandsFree;
    session.chatState.liveVoiceHandsFree = false;
    media.liveVoiceSessionId = null;
    media.liveVoiceState = 'idle';
    // Ending also dismisses a failed session's notice.
    media.liveVoiceError = null;
    if (wasHandsFree) {
      await BistreDesktopHost.stopVoiceDictation();
    }
    BistreDesktopHost.detachMicPcmListener();
    await BistreDesktopHost.stopMicCapture();
    await BistreDesktopHost.stopAudioPlayback();
    if (sid != null && sid != 'hands_free') {
      await runNonFatal<void>(
        'stop_live_voice',
        () => gateway.stopLiveVoiceSession(sid),
        null,
      );
    }
    _notifyVoice();
  }

  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event) {
    if ((media.liveVoiceSessionId == null && !media.liveVoiceConnecting) ||
        (media.liveVoiceSessionId != null &&
            event.sessionId != media.liveVoiceSessionId)) {
      return;
    }
    media.liveVoiceState = event.state;
    if (event.state == 'interrupted') {
      unawaited(BistreDesktopHost.stopAudioPlayback());
      media.liveVoiceState = 'listening';
    } else if (event.state == 'error' || event.state == 'closed') {
      if (event.state == 'error') {
        media.liveVoiceError = FolioControllerBase.extractDiagKey(
          event.detail ?? '',
        );
      }
      media.liveVoiceSessionId = null;
      BistreDesktopHost.detachMicPcmListener();
      unawaited(BistreDesktopHost.stopMicCapture());
    }
    _notifyVoice();
  }

  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (event.sessionId != media.liveVoiceSessionId) return;
    final isUser = event.role == 'user';
    if (event.isFinal ||
        isUser != media.liveVoiceTranscriptIsUser ||
        media.liveVoiceTranscript.length > 600) {
      media.liveVoiceTranscript = event.text;
      media.liveVoiceTranscriptIsUser = isUser;
    } else {
      media.liveVoiceTranscript = '${media.liveVoiceTranscript}${event.text}';
    }
    _notifyVoice();
  }

  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) {
    if (event.sessionId != media.liveVoiceSessionId) return;
    try {
      final wavBytes = base64Decode(event.wavBase64);
      if (wavBytes.isNotEmpty) {
        unawaited(BistreDesktopHost.playWavBytes(wavBytes));
      }
    } on FormatException catch (e) {
      noteNonFatal('live_voice_audio_decode', e);
    }
  }
}
