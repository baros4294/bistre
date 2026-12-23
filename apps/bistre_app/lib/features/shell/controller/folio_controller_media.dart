import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/calm_chime.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/feed/plain_preview.dart';
import 'assistant_tool_config.dart';
import 'folio_controller_base.dart';
import 'folio_controller_boot.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';
import 'media_voice_store.dart';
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
  ValueNotifier<int> get liveVoiceTranscriptNotifier =>
      media.liveVoiceTranscriptNotifier;
  String? get speakingNodeId => media.speakingNodeId;
  bool get dictatingActive => media.dictatingActive;
  bool get liveVoiceActive => media.liveVoiceSessionId != null;
  bool get liveVoiceConnecting => media.liveVoiceConnecting;
  String? get liveVoiceSessionId => media.liveVoiceSessionId;
  String get liveVoiceState => media.liveVoiceState;
  String? get liveVoiceError => media.liveVoiceError;
  String get liveVoiceTranscript => media.liveVoiceTranscript;

  /// Whether the transcript line is the user's words (else the model's).
  bool get liveVoiceTranscriptIsUser => media.liveVoiceTranscriptIsUser;

  // --- Multi-key Vault Reveal & Management ---

  Future<List<String>> loadProviderApiKeys(String providerId) {
    final pending = catalog.pendingDeletes.effectiveApiKeys(providerId);
    if (pending != null) return Future<List<String>>.value(pending);
    return runNonFatal(
      'load_provider_api_keys',
      () => gateway.getProviderApiKeys(providerId),
      const <String>[],
    );
  }

  int _ttsEpoch = 0;

  // Fail closed: never overwrite existing keys when the OS vault cannot be read.
  Future<List<String>?> _readProviderKeysOrFail(String id) =>
      guardNullable(() async => List.of(await gateway.getProviderApiKeys(id)));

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
    existing.insert(0, existing.removeAt(index));
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  // --- Persisted Fetched Models Cache (format v1, rebuilt on mismatch) ---

  static const int _kCachedModelsFormatVersion = 1;

  Future<void> loadCachedModelsForProviders() async {
    final ids = [
      for (final p in catalog.providers)
        if (!catalog.modelsByProvider.containsKey(p.id)) p.id,
    ];
    if (ids.isEmpty) return;
    var loaded = false;
    await runBoundedConcurrency<String>(ids, (id) async {
      if (!session.disposed && await _loadCachedModelsEntry(id)) loaded = true;
    });
    if (loaded && !session.disposed) notify(StoreMask.catalog);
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
      final dec = jsonDecode(raw);
      if (dec is! Map<String, Object?> ||
          dec['v'] != _kCachedModelsFormatVersion ||
          dec['models'] is! List<Object?>)
        return false;
      final list = <EngineProviderModel>[
        for (final item in dec['models']! as List<Object?>)
          if (item case {'id': final String rawId})
            if (rawId.trim() case final id when id.isNotEmpty)
              EngineProviderModel(
                id: id,
                displayName:
                    item['displayName'] is String &&
                        (item['displayName']! as String).trim().isNotEmpty
                    ? (item['displayName']! as String).trim()
                    : id,
              ),
      ];
      if (list.isEmpty || session.disposed) return false;
      catalog.modelsByProvider[providerId] = list;
      return true;
    }, false);
  }

  Future<void> saveCachedModels(String id, List<EngineProviderModel> models) =>
      nonFatalVoid(
        'cached_models_save',
        () => gateway.setKvMeta(
          'provider.cached_models:$id',
          jsonEncode({
            'v': _kCachedModelsFormatVersion,
            'models': [
              for (final m in models)
                {'id': m.id, 'displayName': m.displayName},
            ],
          }),
        ),
      );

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

  Future<int> importThreadsFromFile(
    String filePath,
  ) => guardControllerToastOr<int>(this, 0, () async {
    final raw = await readFileStringCapped(File(filePath), kMaxImportJsonBytes);
    final count = await gateway.importThreadsJson(raw);
    threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
    await refreshHealthAndStorageStats(this);
    showToast(L10nKey.toastImported);
    notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
    return count;
  });

  Future<bool> exportSettingsToFile(
    String filePath, {
    bool notifySuccess = true,
  }) => guardControllerBoolToast(this, () async {
    await File(filePath).writeAsString(await gateway.exportSettingsJson());
  }, notifySuccess ? L10nKey.toastExported : null);

  Future<bool> importSettingsFromFile(String filePath) =>
      guardControllerToastOr<bool>(
        this,
        false,
        () async => importSettingsJson(
          await readFileStringCapped(File(filePath), kMaxImportJsonBytes),
        ),
      );

  /// Reloads every settings-backed collection after an import or reset so every view updates
  /// immediately without restarting Bistre.
  Future<void> _reloadAfterSettingsMutation() async {
    catalog.assistantTools.clear();
    final (assts, projs, rawUi) = await (
      gateway.listAssistants(),
      gateway.listProjects(),
      gateway.getKvMeta(kUiPrefsKvKey),
    ).wait;
    catalog.assistants = assts;
    catalog.projects = projs;
    prefs.uiPrefs = const UiDisplayPrefs();
    if (rawUi != null && rawUi.trim().isNotEmpty) {
      prefs.applyUiPrefsJson(rawUi, (e) => noteNonFatal('ui_prefs_reload', e));
    }
    await loadExtendedKvPrefs();
    await loadAgentWorkspaceConfig();
    await loadAllAssistantTools();
    await refreshLibrary();
    if (session.disposed) return;
    appearance.value = currentAppearance();
    await onLocaleSynced?.call(prefs.settings.locale);
    invalidateContextUsage();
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

  void _setAssistantToolsEntry(String id, AssistantToolConfig? config) =>
      config == null || config.isEmpty
      ? catalog.assistantTools.remove(id)
      : catalog.assistantTools[id] = config;

  Future<void> loadAllAssistantTools() => runBoundedConcurrency<String>(
    <String>[for (final a in catalog.assistants) a.id],
    (assistantId) => nonFatalVoid('load_assistant_tools', () async {
      if (session.disposed) return;
      final raw = await gateway.getKvMeta(
        '${AssistantToolConfig.kvPrefix}$assistantId',
      );
      if (session.disposed) return;
      _setAssistantToolsEntry(
        assistantId,
        AssistantToolConfig.fromJsonString(raw),
      );
    }),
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
        if (config.isEmpty
            ? !catalog.assistantTools.containsKey(cleanId)
            : identical(catalog.assistantTools[cleanId], config)) {
          _setAssistantToolsEntry(cleanId, prev);
        }
      },
    );
    if (ok && !session.disposed) invalidateContextUsage();
  }

  Future<void> setEffectiveTrustPreset(String preset) {
    final normalized = _normalizePreset(preset);
    final asst = activeAssistant;
    return asst != null && activeAssistantHasToolOverrides
        ? saveAssistantTools(
            asst.id,
            activeAssistantTools.copyWith(trustPreset: normalized),
          )
        : updateSettings(
            prefs.settings.copyWith(trustPreset: normalized),
            quiet: true,
          );
  }

  Future<void> setEffectiveWebSearchEndpoint(String endpoint) async {
    final clean = endpoint.trim();
    final needTrust = clean.isNotEmpty && effectiveTrustPreset == 'off';
    final asst = activeAssistant;
    if (asst != null && activeAssistantHasToolOverrides) {
      return saveAssistantTools(
        asst.id,
        activeAssistantTools.copyWith(
          webSearchEndpoint: clean,
          trustPreset: needTrust
              ? 'guided_craft'
              : activeAssistantTools.trustPreset,
        ),
      );
    }
    if (clean.isNotEmpty &&
        _normalizePreset(prefs.settings.trustPreset) == 'off') {
      await updateSettings(
        prefs.settings.copyWith(trustPreset: 'guided_craft'),
        quiet: true,
      );
    }
    await setWebSearchEndpoint(clean);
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
      nonFatalVoid('list_storage_files', () async {
        catalog.storageFiles = await gateway.listStorageFiles();
        catalog.storageStats = await gateway.getStorageStats();
        notify(StoreMask.catalog);
      });

  Future<void> deleteStorageFile(String relPath) => guardVoid(() async {
    await gateway.deleteStorageFile(relPath);
    await refreshStorageFiles();
  });

  Future<int> cleanUnusedStorageFiles() => guardOr(0, () async {
    final freed = await gateway.cleanUnusedStorageFiles();
    await refreshStorageFiles();
    if (prefs.settingsOpen) clearSettingsDiagnostic();
    showToast(L10nKey.toastStorageCleaned);
    return freed;
  });

  // --- OS Dictation Mic ---

  static const String _kDictateStatusPrefix = '__bistre_status:';
  static const int _kFallbackPcmMinBytes = 16000 * 2 ~/ 4;

  void _notifyVoiceControls() {
    if (session.disposed) return;
    voiceControlsState.value++;
    syncAndroidVoiceService(this);
  }

  void _setSpeakingNodeId(String? nodeId) {
    media.speakingNodeId = nodeId;
    if (!session.disposed) syncAndroidVoiceService(this);
  }

  void _setLiveVoiceTranscript(String text, {required bool isUser}) {
    if (session.disposed) return;
    media
      ..liveVoiceTranscript = text
      ..liveVoiceTranscriptIsUser = isUser;
    liveVoiceTranscriptNotifier.value++;
  }

  Future<String?> _captureAndTranscribeFallback(int seq) async {
    if (!BistreDesktopHost.canCaptureMic) return null;
    final done = Completer<bool>();
    session.chatState.dictationFallbackCompleter = done;
    final rawPcm = await captureDictationMicPcm(
      done: done,
      isActive: () => session.chatState.dictationSeq == seq,
      onCleared: () {
        if (session.chatState.dictationFallbackCompleter == done) {
          session.chatState.dictationFallbackCompleter = null;
        }
      },
    );
    if (rawPcm == null) {
      showToast(L10nKey.voiceDictateMicUnavailable, tone: ToastTone.error);
      return null;
    }
    if (rawPcm.isEmpty || session.disposed) return null;
    if (rawPcm.length < _kFallbackPcmMinBytes) {
      showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }
    try {
      final text = (await gateway.transcribeDictationAudio(
        CalmChime.allocateMonoPcm16Wav(rawPcm.length, sampleRateHz: 16000)
          ..setRange(44, 44 + rawPcm.length, rawPcm),
      )).trim();
      if (text.isNotEmpty) return text;
      showToast(L10nKey.voiceDictateNoSpeech);
    } catch (e) {
      noteNonFatal('dictate_audio_fallback', e);
      showToast(
        L10nKey.byKey[FolioControllerBase.extractDiagKey(e)] ??
            L10nKey.voiceDictateMicUnavailable,
        tone: ToastTone.error,
      );
    }
    return null;
  }

  Future<String?> _readRawDictation() =>
      !BistreDesktopHost.canDictate && BistreDesktopHost.canCaptureMic
      ? Future<String?>.value('${_kDictateStatusPrefix}mic_unavailable')
      : BistreDesktopHost.dictateVoiceOnce();

  Future<String?> dictateVoiceOnce() async {
    if (media.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) await stopLiveVoice();
    final seq = ++session.chatState.dictationSeq;
    session.chatState.dictationPaused = false;
    media.dictatingActive = true;
    showToast(L10nKey.voicePillListeningToast);
    _notifyVoiceControls();
    try {
      final raw = await _readRawDictation();
      if (session.chatState.dictationSeq != seq) return null;
      final text = (raw ?? '').trim();
      if (text.startsWith(_kDictateStatusPrefix)) {
        switch (text.substring(_kDictateStatusPrefix.length)) {
          case 'mic_unavailable':
            if (!media.dictatingActive) return null;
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
        _notifyVoiceControls();
      }
    }
  }

  Future<void> _endDictation({required bool pause}) async {
    if (pause) session.chatState.dictationSeq++;
    final pending = session.chatState.dictationFallbackCompleter;
    session.chatState
      ..dictationFallbackCompleter = null
      ..dictationPaused = pause;
    media.dictatingActive = false;
    _notifyVoiceControls();
    if (pending != null && !pending.isCompleted) {
      pending.complete(!pause);
      if (!pause) return;
    }
    await BistreDesktopHost.stopVoiceDictation();
  }

  Future<void> pauseDictation() => _endDictation(pause: true);

  Future<void> resumeDictation() async {
    session.chatState.dictationPaused = false;
    _notifyVoiceControls();
    await continueDictationIntoComposer();
  }

  Future<void> stopDictation() => _endDictation(pause: false);

  Future<void> continueDictationIntoComposer() async {
    final heard = await dictateVoiceOnce();
    if (heard != null && heard.isNotEmpty) insertDraftText(heard);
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
    if (media.speakingNodeId == nodeId) return stopSpeaking();
    await stopSpeaking();
    final plain = markdownToPlainText(text).trim();
    if (plain.isEmpty) return;
    final epoch = ++_ttsEpoch;
    _setSpeakingNodeId(nodeId);
    try {
      if (readAloudModel case final speech?) {
        final wav = await gateway.synthesizeSpeech(
          providerId: speech.provider.id,
          modelId: speech.modelId,
          text: plain,
        );
        if (_ttsEpoch != epoch || session.disposed) return;
        if (wav.isNotEmpty &&
            await BistreDesktopHost.playWavBytes(
              wav,
              waitForCompletion: true,
            )) {
          return;
        }
      }
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } catch (e) {
      noteNonFatal('speak_assistant_message', e);
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } finally {
      if (_ttsEpoch == epoch && media.speakingNodeId == nodeId) {
        _setSpeakingNodeId(null);
      }
    }
  }

  Future<void> stopSpeaking() async {
    _ttsEpoch++;
    _setSpeakingNodeId(null);
    await BistreDesktopHost.stopAudioPlayback();
  }

  Future<void> toggleLiveVoiceSession() async {
    if (media.liveVoiceConnecting) return;
    if (media.liveVoiceSessionId != null) return stopLiveVoice();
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
    final realtime =
        provider.dialect == 'openai' || provider.dialect == 'google_gemini';
    session.chatState.liveVoiceHandsFree = !realtime;
    media.liveVoiceError = null;
    _setLiveVoiceTranscript('', isUser: false);
    if (!realtime) {
      media.liveVoiceSessionId = 'hands_free';
      return runHandsFreeVoiceTurn();
    }
    media
      ..liveVoiceConnecting = true
      ..liveVoiceState = 'connecting';
    _notifyVoiceControls();
    try {
      final sid = await gateway.startLiveVoiceSession(
        providerId: provider.id,
        modelId: model,
        voice: '',
        systemPrompt:
            threadStore.activeThread?.systemPromptOverride ??
            activeAssistant?.systemPrompt ??
            '',
      );
      if (session.disposed) {
        unawaited(gateway.stopLiveVoiceSession(sid));
        return;
      }
      media.liveVoiceSessionId = sid;
      BistreDesktopHost.attachMicPcmListener((pcm) {
        if (media.liveVoiceSessionId case final id?) {
          unawaited(
            gateway.sendLiveVoicePcmChunk(sessionId: id, pcmBase64: pcm),
          );
        }
      });
      final micStarted = await BistreDesktopHost.startMicCapture();
      if (session.disposed || media.liveVoiceSessionId != sid) {
        BistreDesktopHost.detachMicPcmListener();
        if (micStarted) await BistreDesktopHost.stopMicCapture();
        return;
      }
      if (!micStarted) {
        await stopLiveVoice();
        media
          ..liveVoiceState = 'error'
          ..liveVoiceError = 'diag.voice.mic_unavailable';
      }
    } catch (e) {
      media
        ..liveVoiceSessionId = null
        ..liveVoiceState = 'error'
        ..liveVoiceError = FolioControllerBase.extractDiagKey(e);
    } finally {
      media.liveVoiceConnecting = false;
      _notifyVoiceControls();
    }
  }

  Future<void> runHandsFreeVoiceTurn() async {
    if (media.liveVoiceSessionId != 'hands_free') return;
    media.liveVoiceState = 'listening';
    _notifyVoiceControls();
    var heard = (await _readRawDictation() ?? '').trim();
    if (media.liveVoiceSessionId != 'hands_free') return;
    if (heard == '${_kDictateStatusPrefix}mic_unavailable' &&
        BistreDesktopHost.canCaptureMic) {
      final seq = ++session.chatState.dictationSeq;
      heard = (await _captureAndTranscribeFallback(seq) ?? '').trim();
      if (media.liveVoiceSessionId != 'hands_free' || heard.isEmpty) return;
    } else if (heard.isEmpty || heard.startsWith(_kDictateStatusPrefix)) {
      final micErr = heard.endsWith('mic_unavailable');
      showToast(
        micErr
            ? L10nKey.voiceDictateMicUnavailable
            : L10nKey.voiceDictateNoSpeech,
        tone: micErr ? ToastTone.error : ToastTone.info,
      );
      return;
    }
    _setLiveVoiceTranscript(heard, isUser: true);
    await submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final sid = media.liveVoiceSessionId;
    final wasHandsFree = session.chatState.liveVoiceHandsFree;
    final pendingFallback = session.chatState.dictationFallbackCompleter;
    session.chatState
      ..liveVoiceHandsFree = false
      ..dictationFallbackCompleter = null;
    media
      ..liveVoiceSessionId = null
      ..liveVoiceState = 'idle'
      ..liveVoiceError = null;
    _setLiveVoiceTranscript('', isUser: false);
    if (pendingFallback != null && !pendingFallback.isCompleted) {
      pendingFallback.complete(false);
    }
    if (wasHandsFree) await BistreDesktopHost.stopVoiceDictation();
    BistreDesktopHost.detachMicPcmListener();
    await BistreDesktopHost.stopMicCapture();
    await BistreDesktopHost.stopAudioPlayback();
    if (sid != null && sid != 'hands_free') {
      await nonFatalVoid(
        'stop_live_voice',
        () => gateway.stopLiveVoiceSession(sid),
      );
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event) {
    if ((media.liveVoiceSessionId == null && !media.liveVoiceConnecting) ||
        (media.liveVoiceSessionId != null &&
            event.sessionId != media.liveVoiceSessionId))
      return;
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
    _notifyVoiceControls();
  }

  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (event.sessionId != media.liveVoiceSessionId) return;
    final isUser = event.role == 'user';
    final reset =
        event.isFinal ||
        isUser != media.liveVoiceTranscriptIsUser ||
        media.liveVoiceTranscript.length > 600;
    _setLiveVoiceTranscript(
      reset ? event.text : '${media.liveVoiceTranscript}${event.text}',
      isUser: isUser,
    );
  }

  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) {
    if (event.sessionId != media.liveVoiceSessionId) return;
    try {
      final wav = base64Decode(event.wavBase64);
      if (wav.isNotEmpty) unawaited(BistreDesktopHost.playWavBytes(wav));
    } on FormatException catch (e) {
      noteNonFatal('live_voice_audio_decode', e);
    }
  }
}
