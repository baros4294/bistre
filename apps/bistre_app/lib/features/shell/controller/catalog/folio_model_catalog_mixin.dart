import 'dart:async';
import 'dart:convert';

import '../../../../bridge/bistre_engine.dart';
import '../catalog_store.dart';
import '../folio_controller_base.dart';
import '../kv_persistence_helper.dart';

/// Persisted v2 provider model cache, batch catalog metadata refresh,
/// and favorite/recent model preferences for [FolioController].
mixin FolioModelCatalogMixin on FolioControllerBase {
  // --- Persisted Fetched Models Cache (format v2, rebuilt on mismatch) ---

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
          dec['v'] != kCachedModelsFormatVersion ||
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
                catalog: item['catalog'] is Map<Object?, Object?>
                    ? EngineModelCatalogInfo.fromJson(
                        (item['catalog']! as Map<Object?, Object?>)
                            .cast<String, Object?>(),
                      )
                    : null,
              ),
      ];
      if (list.isEmpty || session.disposed) return false;
      catalog.modelsByProvider[providerId] = list;
      return true;
    }, false);
  }

  @override
  Future<void> saveCachedModels(String id, List<EngineProviderModel> models) =>
      nonFatalVoid(
        'cached_models_save',
        () => gateway.setKvMeta(
          'provider.cached_models:$id',
          jsonEncode({
            'v': kCachedModelsFormatVersion,
            'models': [
              for (final m in models)
                {
                  'id': m.id,
                  'displayName': m.displayName,
                  if (m.catalog != null) 'catalog': m.catalog!.toJson(),
                },
            ],
          }),
        ),
      );

  /// Batch-refreshes cached model catalog metadata from core's `PricingRegistry` without calling
  /// any provider `/models` endpoint.
  Future<void> refreshCachedModelCatalogs() async {
    final entries = catalog.modelsByProvider.entries.toList(growable: false);
    if (entries.isEmpty) return;
    var updated = false;
    await runBoundedConcurrency<MapEntry<String, List<EngineProviderModel>>>(
      entries,
      (entry) async {
        if (session.disposed || entry.value.isEmpty) return;
        final resolved = await runNonFatal(
          'resolve_provider_model_catalog',
          () => gateway.resolveProviderModelCatalog(entry.key, [
            for (final m in entry.value) m.id,
          ]),
          const <String, EngineModelCatalogInfo>{},
        );
        if (session.disposed || resolved.isEmpty) return;
        final next = [
          for (final m in entry.value)
            resolved.containsKey(m.id) ? m.withCatalog(resolved[m.id]) : m,
        ];
        catalog.modelsByProvider[entry.key] = next;
        unawaited(saveCachedModels(entry.key, next));
        updated = true;
      },
    );
    if (updated && !session.disposed) notify(StoreMask.catalog);
  }

  @override
  Future<void> refreshPricesAndCatalogs() async {
    await gateway.refreshPrices();
    await refreshCachedModelCatalogs();
  }

  // --- Favorite & Recent Models Persistence ---

  Future<void> loadModelPickerPrefs({bool force = false}) async {
    if (catalog.modelPickerPrefsLoaded && !force) return;
    await nonFatalVoid('model_picker_prefs_load', () async {
      final (rawFav, rawRec) = await (
        gateway.getKvMeta(kFavoriteModelsKvKey),
        gateway.getKvMeta(kRecentModelsKvKey),
      ).wait;
      if (session.disposed) return;
      final nextFav = parseCatalogModelRefsJson(rawFav);
      final nextRec = parseCatalogModelRefsJson(
        rawRec,
        limit: kMaxRecentModels,
      );
      final changed =
          force ||
          nextFav.length != catalog.favoriteModels.length ||
          nextRec.length != catalog.recentModels.length ||
          nextFav.isNotEmpty ||
          nextRec.isNotEmpty;
      catalog
        ..favoriteModels = nextFav
        ..recentModels = nextRec
        ..modelPickerPrefsLoaded = true;
      if (changed) notify(StoreMask.catalog);
    });
  }

  Future<void> toggleFavoriteModel(String providerId, String modelId) async {
    final pid = providerId.trim();
    final mid = modelId.trim();
    if (pid.isEmpty || mid.isEmpty) return;
    final current = List<CatalogModelRef>.of(catalog.favoriteModels);
    final idx = current.indexWhere(
      (r) => r.providerId == pid && r.modelId == mid,
    );
    if (idx >= 0) {
      current.removeAt(idx);
    } else {
      current.add((providerId: pid, modelId: mid));
    }
    catalog
      ..favoriteModels = current
      ..modelPickerPrefsLoaded = true;
    notify(StoreMask.catalog);
    await nonFatalVoid(
      'favorite_models_save',
      () => gateway.setKvMeta(
        kFavoriteModelsKvKey,
        encodeCatalogModelRefsJson(current),
      ),
    );
  }

  @override
  Future<void> recordRecentModel(String providerId, String modelId) async {
    final pid = providerId.trim();
    final mid = modelId.trim();
    if (pid.isEmpty || mid.isEmpty) return;
    final next = <CatalogModelRef>[
      (providerId: pid, modelId: mid),
      for (final r in catalog.recentModels)
        if (r.providerId != pid || r.modelId != mid) r,
    ].take(kMaxRecentModels).toList(growable: false);
    catalog
      ..recentModels = next
      ..modelPickerPrefsLoaded = true;
    notify(StoreMask.catalog);
    await nonFatalVoid(
      'recent_models_save',
      () => gateway.setKvMeta(
        kRecentModelsKvKey,
        encodeCatalogModelRefsJson(next),
      ),
    );
  }

  Future<void> removeModelForProvider(String providerId, String modelId) async {
    final current = List<EngineProviderModel>.of(
      catalog.modelsByProvider[providerId] ?? const <EngineProviderModel>[],
    )..removeWhere((m) => m.id == modelId);
    catalog.modelsByProvider[providerId] = current;
    await saveCachedModels(providerId, current);
    notify(StoreMask.catalog);
  }

  @override
  Future<void> clearProviderModelCache(String providerId) async {
    catalog.modelsByProvider.remove(providerId);
    catalog.pruneProviderModelPrefs(providerId);
    await nonFatalVoid(
      'cached_models_clear',
      () => gateway.setKvMeta('provider.cached_models:$providerId', ''),
    );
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
}
