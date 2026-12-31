import 'dart:async';
import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../../bridge/wire_map_helpers.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';

/// Manages cached provider model lists, catalog pricing refresh, default model
/// assignments, model picker favorites/recents, and model metadata lookup.
class ModelCatalogController {
  ModelCatalogController(this._folio);

  final FolioController _folio;
  final Map<String, int> _autoFillEpoch = <String, int>{};

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;

  DefaultModelsConfig get defaultModels => _cat.defaultModels;

  ({EngineProvider provider, String modelId})? get readAloudModel {
    final dm = _cat.defaultModels;
    final model = dm.speechModelId.trim();
    if (model.isEmpty) return null;
    final provider = _folio.providers
        .where((p) => p.id == dm.speechProviderId)
        .firstOrNull;
    return provider == null ? null : (provider: provider, modelId: model);
  }

  Future<void> saveDefaultModels(DefaultModelsConfig next) async {
    final prev = _cat.defaultModels;
    await persistOptimistic(
      _folio,
      next,
      () => _cat.defaultModels,
      (v) => _cat.defaultModels = v,
      () => persistControllerKv(
        _folio,
        'settings.default_models',
        jsonEncode(next.toWireMap()),
      ),
      savedToastKey: L10nKey.toastSettingsSaved,
      notifyMask: StoreMask.provider,
    );
    _autoFillChangedDefaultSlots(prev, next);
  }

  void _autoFillChangedDefaultSlots(
    DefaultModelsConfig prev,
    DefaultModelsConfig next,
  ) {
    final fallbackPid = _folio.activeProvider?.id ?? '';
    final slots = <(String, String, String, String)>[
      (
        next.globalProviderId.isNotEmpty ? next.globalProviderId : fallbackPid,
        next.globalModelId,
        prev.globalProviderId.isNotEmpty ? prev.globalProviderId : fallbackPid,
        prev.globalModelId,
      ),
      (
        next.titleProviderId,
        next.titleModelId,
        prev.titleProviderId,
        prev.titleModelId,
      ),
      (
        next.summaryProviderId,
        next.summaryModelId,
        prev.summaryProviderId,
        prev.summaryModelId,
      ),
      (
        next.translationProviderId,
        next.translationModelId,
        prev.translationProviderId,
        prev.translationModelId,
      ),
      (
        next.speechProviderId,
        next.speechModelId,
        prev.speechProviderId,
        prev.speechModelId,
      ),
      (
        next.sttProviderId,
        next.sttModelId,
        prev.sttProviderId,
        prev.sttModelId,
      ),
    ];
    for (final (pid, mid, prevPid, prevMid) in slots) {
      if (pid.trim().isNotEmpty &&
          mid.trim().isNotEmpty &&
          (pid != prevPid || mid != prevMid)) {
        unawaited(autoFillModelFromCatalog(pid, mid));
      }
    }
  }

  Future<void> loadCachedModelsForProviders() async {
    final ids = [
      for (final p in _cat.providers)
        if (!_cat.modelsByProvider.containsKey(p.id)) p.id,
    ];
    if (ids.isEmpty) return;
    var loaded = false;
    await runBoundedConcurrency<String>(ids, (id) async {
      if (!_ses.disposed && await _loadCachedModelsEntry(id)) loaded = true;
    });
    if (loaded && !_ses.disposed) _folio.notify(StoreMask.catalog);
  }

  static EngineModelCatalogInfo _parseCachedCatalogInfo(
    Map<String, Object?> m,
  ) {
    final rawDur = m['durations_s'];
    return EngineModelCatalogInfo(
      contextWindow: wireOptInt(m['context_window']),
      maxOutputTokens: wireOptInt(m['max_output_tokens']),
      inputPerMtokMicros: wireOptInt(m['input_per_mtok_micros']),
      outputPerMtokMicros: wireOptInt(m['output_per_mtok_micros']),
      cachedInputPerMtokMicros: wireOptInt(m['cached_input_per_mtok_micros']),
      cacheWritePerMtokMicros: wireOptInt(m['cache_write_per_mtok_micros']),
      cacheWrite1hPerMtokMicros: wireOptInt(
        m['cache_write_1h_per_mtok_micros'],
      ),
      reasoningPerMtokMicros: wireOptInt(m['reasoning_per_mtok_micros']),
      reasoning: wireOptBool(m['reasoning']),
      supportsTools: wireOptBool(m['supports_tools']),
      effortLevels: wireStrList(m['effort_levels']),
      writesText: wireBool(m['writes_text'], true),
      writesImages: wireBool(m['writes_images']),
      writesVideo: wireBool(m['writes_video']),
      writesAudio: wireBool(m['writes_audio']),
      writesEmbeddings: wireBool(m['writes_embeddings']),
      defaultVoice: m['default_voice'] as String?,
      aspectRatios: wireStrList(m['aspect_ratios']),
      resolutions: wireStrList(m['resolutions']),
      durationsS: [
        if (rawDur is List<Object?>)
          for (final n in rawDur)
            if (n is num) n.toInt(),
      ],
      readsImages: wireOptBool(m['reads_images']),
      readsAudio: wireOptBool(m['reads_audio']),
      readsVideo: wireOptBool(m['reads_video']),
      readsPdf: wireOptBool(m['reads_pdf']),
    );
  }

  Future<void> ensureCachedModelsLoaded(String providerId) async {
    if (await _loadCachedModelsEntry(providerId) && !_ses.disposed) {
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<bool> _loadCachedModelsEntry(String providerId) async {
    if (_cat.modelsByProvider.containsKey(providerId)) return false;
    return _folio.runNonFatal('cached_models_load', () async {
      final raw = await _gw.getKvMeta('provider.cached_models:$providerId');
      if (raw == null || raw.trim().isEmpty) return false;
      final dec = jsonDecode(raw);
      if (dec is! Map<String, Object?> ||
          dec['v'] != kCachedModelsFormatVersion ||
          dec['models'] is! List<Object?>) {
        return false;
      }
      final list = <EngineProviderModel>[
        for (final item in dec['models']! as List<Object?>)
          if (item case {'id': final String rawId})
            if (rawId.trim() case final id when id.isNotEmpty)
              EngineProviderModel(
                id: id,
                displayName: switch (item['displayName']) {
                  final String dn when dn.trim().isNotEmpty => dn.trim(),
                  _ => id,
                },
                catalog: switch (item['catalog']) {
                  final Map<Object?, Object?> cat => _parseCachedCatalogInfo(
                    cat.cast(),
                  ),
                  _ => null,
                },
              ),
      ];
      if (list.isEmpty || _ses.disposed) return false;
      _cat.modelsByProvider[providerId] = list;
      return true;
    }, false);
  }

  Future<void> saveCachedModels(String id, List<EngineProviderModel> models) =>
      _folio.nonFatalVoid(
        'cached_models_save',
        () => _gw.setKvMeta(
          'provider.cached_models:$id',
          jsonEncode({
            'v': kCachedModelsFormatVersion,
            'models': [
              for (final m in models)
                {
                  'id': m.id,
                  'displayName': m.displayName,
                  if (m.catalog != null) 'catalog': m.catalog!.toWireMap(),
                },
            ],
          }),
        ),
      );

  Future<void> _refreshCachedModelCatalogs() async {
    final entries = _cat.modelsByProvider.entries.toList(growable: false);
    if (entries.isEmpty) return;
    var updated = false;
    await runBoundedConcurrency<MapEntry<String, List<EngineProviderModel>>>(
      entries,
      (entry) async {
        if (_ses.disposed || entry.value.isEmpty) return;
        final resolved = await _folio.runNonFatal(
          'resolve_provider_model_catalog',
          () => _gw.resolveProviderModelCatalog(entry.key, [
            for (final m in entry.value) m.id,
          ]),
          const <String, EngineModelCatalogInfo>{},
        );
        if (_ses.disposed || resolved.isEmpty) return;
        final next = [
          for (final m in entry.value)
            resolved.containsKey(m.id) ? m.withCatalog(resolved[m.id]) : m,
        ];
        _cat.modelsByProvider[entry.key] = next;
        unawaited(saveCachedModels(entry.key, next));
        updated = true;
      },
    );
    if (updated && !_ses.disposed) _folio.notify(StoreMask.catalog);
  }

  Future<void> refreshPrices() => _folio.guardVoid(() async {
    await _gw.refreshPrices();
    await _refreshCachedModelCatalogs();
  });

  Future<void> loadModelPickerPrefs({bool force = false}) async {
    if (_cat.modelPickerPrefsLoaded && !force) return;
    await _folio.nonFatalVoid('model_picker_prefs_load', () async {
      final (rawFav, rawRec) = await (
        _gw.getKvMeta(kFavoriteModelsKvKey),
        _gw.getKvMeta(kRecentModelsKvKey),
      ).wait;
      if (_ses.disposed) return;
      final nextFav = parseCatalogModelRefsJson(rawFav),
          nextRec = parseCatalogModelRefsJson(rawRec, limit: kMaxRecentModels);
      final changed =
          force ||
          nextFav.length != _cat.favoriteModels.length ||
          nextRec.length != _cat.recentModels.length ||
          nextFav.isNotEmpty ||
          nextRec.isNotEmpty;
      _cat
        ..favoriteModels = nextFav
        ..recentModels = nextRec
        ..modelPickerPrefsLoaded = true;
      if (changed) _folio.notify(StoreMask.catalog);
    });
  }

  Future<void> _persistModelRefs(
    String tag,
    String kvKey,
    List<CatalogModelRef> refs,
  ) {
    _cat.modelPickerPrefsLoaded = true;
    _folio.notify(StoreMask.catalog);
    return _folio.nonFatalVoid(
      tag,
      () => _gw.setKvMeta(kvKey, encodeCatalogModelRefsJson(refs)),
    );
  }

  Future<void> toggleFavoriteModel(String providerId, String modelId) async {
    final pid = providerId.trim(), mid = modelId.trim();
    if (pid.isEmpty || mid.isEmpty) return;
    final current = List<CatalogModelRef>.of(_cat.favoriteModels);
    final idx = current.indexWhere(
      (r) => r.providerId == pid && r.modelId == mid,
    );
    idx >= 0
        ? current.removeAt(idx)
        : current.add((providerId: pid, modelId: mid));
    _cat.favoriteModels = current;
    await _persistModelRefs(
      'favorite_models_save',
      kFavoriteModelsKvKey,
      current,
    );
  }

  Future<void> recordRecentModel(String providerId, String modelId) async {
    final pid = providerId.trim(), mid = modelId.trim();
    if (pid.isEmpty || mid.isEmpty) return;
    final next = <CatalogModelRef>[
      (providerId: pid, modelId: mid),
      for (final r in _cat.recentModels)
        if (r.providerId != pid || r.modelId != mid) r,
    ].take(kMaxRecentModels).toList(growable: false);
    _cat.recentModels = next;
    await _persistModelRefs('recent_models_save', kRecentModelsKvKey, next);
  }

  Future<void> removeModelForProvider(String providerId, String modelId) async {
    final current = List<EngineProviderModel>.of(
      _cat.modelsByProvider[providerId] ?? const <EngineProviderModel>[],
    )..removeWhere((m) => m.id == modelId);
    _cat.modelsByProvider[providerId] = current;
    await saveCachedModels(providerId, current);
    _folio.notify(StoreMask.catalog);
  }

  Future<void> clearProviderModelCache(String providerId) async {
    _cat.modelsByProvider.remove(providerId);
    _cat.catalogInfoByKey.removeWhere((k, _) => k.startsWith('$providerId\n'));
    _cat.pruneProviderModelPrefs(providerId);
    await _folio.nonFatalVoid(
      'cached_models_clear',
      () => _gw.setKvMeta('provider.cached_models:$providerId', ''),
    );
  }

  Future<CatalogLookupResult> lookupModelCatalogInfo(
    String providerId,
    String modelId, {
    bool reportErrors = true,
  }) async {
    try {
      var info = await _gw.lookupModelCatalogInfo(providerId, modelId);
      if (info == null) {
        await _gw.refreshPrices();
        info = await _gw.lookupModelCatalogInfo(providerId, modelId);
      }
      return info == null
          ? const CatalogLookupNotFound()
          : CatalogLookupFound(info);
    } catch (e) {
      if (reportErrors) {
        _folio.fail(e);
      } else {
        _folio.noteNonFatal('auto_fill_catalog', e);
      }
      return const CatalogLookupFailed();
    }
  }

  /// Automatically populates catalog limits, output modality, pricing, and
  /// capabilities when a default model is selected. Uses a per-provider epoch
  /// so rapid model switches ignore stale in-flight lookups.
  Future<void> autoFillModelFromCatalog(
    String providerId,
    String modelId,
  ) async {
    final pid = providerId.trim(), mid = modelId.trim();
    if (_ses.disposed || pid.isEmpty || mid.isEmpty) return;
    final epoch = (_autoFillEpoch[pid] ?? 0) + 1;
    _autoFillEpoch[pid] = epoch;
    final result = await lookupModelCatalogInfo(pid, mid, reportErrors: false);
    if (_ses.disposed || _autoFillEpoch[pid] != epoch) return;
    if (result is! CatalogLookupFound) return;
    final info = result.info;
    _cat.catalogInfoByKey['$pid\n$mid'] = info;
    _updateCachedModelCatalog(pid, mid, info);
    final cfg = await _folio.providerCatalogController.loadProviderAdvanced(
      pid,
    );
    if (_ses.disposed || _autoFillEpoch[pid] != epoch) return;
    final existing = cfg.modelOverrides[mid];
    final effectiveOverride = existing == null
        ? const ModelConfigOverride().applyCatalogInfo(info)
        : existing.fillMissingFromCatalog(info);
    if (existing == null || effectiveOverride != existing) {
      final nextMap = Map<String, ModelConfigOverride>.from(cfg.modelOverrides)
        ..[mid] = effectiveOverride;
      await _folio.providerCatalogController.saveProviderAdvanced(
        pid,
        cfg.copyWith(modelOverrides: nextMap),
        invalidateContextLimit: false,
      );
      if (_ses.disposed || _autoFillEpoch[pid] != epoch) return;
    }
    if (_folio.activeProvider?.id == pid && _folio.activeModelId == mid) {
      _cat
        ..contextLimitEpoch = _cat.contextLimitEpoch + 1
        ..contextLimitModel = '$pid\n$mid'
        ..modelInfo = info
        ..contextLimit = effectiveOverride.contextLimit;
    }
    _folio.notify(StoreMask.provider | StoreMask.catalog);
  }

  void _updateCachedModelCatalog(
    String providerId,
    String modelId,
    EngineModelCatalogInfo info,
  ) {
    final existing = _cat.modelsByProvider[providerId];
    if (existing == null || existing.isEmpty) return;
    final idx = existing.indexWhere((m) => m.id == modelId);
    if (idx < 0) return;
    final next = List<EngineProviderModel>.of(existing);
    next[idx] = next[idx].withCatalog(info);
    _cat.modelsByProvider[providerId] = next;
    unawaited(saveCachedModels(providerId, next));
  }
}

/// Outcome of a user-triggered catalog lookup in model configuration.
sealed class CatalogLookupResult {
  const CatalogLookupResult();
}

final class CatalogLookupFound extends CatalogLookupResult {
  const CatalogLookupFound(this.info);
  final EngineModelCatalogInfo info;
}

final class CatalogLookupNotFound extends CatalogLookupResult {
  const CatalogLookupNotFound();
}

final class CatalogLookupFailed extends CatalogLookupResult {
  const CatalogLookupFailed();
}
