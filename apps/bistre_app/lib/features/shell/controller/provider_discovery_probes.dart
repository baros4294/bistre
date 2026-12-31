part of 'provider_catalog_controller.dart';

mixin _ProviderDiscoveryProbes on _ProviderCatalogBase {
  Future<void> _maybeAutoFetchModels(String providerId) =>
      _folio.nonFatalVoid('auto_fetch_models', () async {
        if ((await loadProviderAdvanced(providerId)).autoFetchModels &&
            !_ses.disposed) {
          await fetchModelsForProvider(providerId);
        }
      });

  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  }) async {
    if (_ses.disposed) return null;
    _cat.loadingModelsProviderId = providerId;
    final diagCleared = _clearCatalogDiag();
    _folio.notify(StoreMask.catalog | (diagCleared ? StoreMask.session : 0));
    try {
      final list = await _gw.fetchProviderModels(providerId);
      if (_ses.disposed) return null;
      _cat.modelsByProvider[providerId] = list;
      _cat.loadingModelsProviderId = null;
      unawaited(
        _folio.modelCatalogController.saveCachedModels(providerId, list),
      );
      final autoSelected = await _autoSelectFetchedModelIfUnset(
        providerId,
        list,
      );
      if (_ses.disposed) return null;
      _folio.notify(
        autoSelected ? StoreMask.providerSettings : StoreMask.catalog,
      );
      return list.length;
    } catch (e) {
      _cat.loadingModelsProviderId = null;
      if (_ses.disposed) return null;
      _folio.fail(e);
      if (showErrorToast) {
        final p = _providerById(providerId);
        final url = p == null
            ? ''
            : _gw.resolveProviderEndpoint(p.dialect, p.baseUrl).modelsUrl;
        _folio.showToast(
          L10nKey.toastProviderConnectionFailed,
          args: <String, Object?>{'url': url},
          tone: ToastTone.error,
          duration: const Duration(seconds: 6),
        );
      }
      return null;
    }
  }

  EngineProvider? _providerById(String id) =>
      _cat.providers.where((p) => p.id == id).firstOrNull;

  Future<bool> _autoSelectFetchedModelIfUnset(
    String providerId,
    List<EngineProviderModel> list,
  ) {
    final provider = _providerById(providerId);
    final picked = provider != null && provider.defaultModel.trim().isEmpty
        ? pickDefaultTextModel(list)
        : null;
    if (_ses.disposed || picked == null) return Future<bool>.value(false);
    return _folio.runNonFatal<bool>('auto_select_model', () async {
      await _gw.updateProvider(providerId: providerId, defaultModel: picked);
      if (_ses.disposed) return false;
      _cat.providers = await _gw.listProviders();
      if (_ses.disposed) return false;
      final s = _prefs.settings;
      final cur = s.activeProviderId.trim();
      if (cur.isEmpty ||
          (cur == providerId && s.activeModelId.trim().isEmpty)) {
        await _patchActiveModel(
          cur.isEmpty ? providerId : s.activeProviderId,
          s.activeModelId.trim().isEmpty ? picked : s.activeModelId,
        );
      }
      _autoFillCatalog(providerId, picked);
      return true;
    }, false);
  }

  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => _gw.resolveProviderEndpoint(dialect, baseUrl);

  EngineDialectDescriptor? dialectDescriptor(String dialect) =>
      _gw.dialectDescriptors().where((d) => d.id == dialect).firstOrNull;

  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      _folio.runNonFatal('load_provider_adv', () async {
        final m = decodeKvJsonMap(
          await _gw.getKvMeta('provider.adv:$providerId'),
        );
        return m == null
            ? const ProviderAdvancedConfig()
            : ProviderAdvancedConfig.fromWireMap(m);
      }, const ProviderAdvancedConfig());

  Future<bool> saveProviderAdvanced(
    String providerId,
    ProviderAdvancedConfig cfg, {
    bool invalidateContextLimit = true,
  }) async {
    final key = 'provider.adv:$providerId', body = jsonEncode(cfg.toWireMap());
    final ok = await persistControllerKv(_folio, key, body);
    if (ok && !_ses.disposed) {
      if (invalidateContextLimit) _cat.contextLimitModel = '';
      _cat.providerAdvancedRevision++;
      _folio.notify(StoreMask.provider);
    }
    return ok;
  }

  ProviderConnectionProbe? probeForProvider(String providerId) =>
      _cat.providerProbes[providerId];

  Future<void> testProviderConnection(String providerId) async {
    final prior = _cat.providerProbes[providerId];
    if (_ses.disposed || (prior?.probing ?? false)) return;
    _cat.providerProbes[providerId] = ProviderConnectionProbe(
      probing: true,
      ok: prior?.ok,
      latencyMs: prior?.latencyMs,
      modelCount: prior?.modelCount,
      probedAtMs: prior?.probedAtMs,
    );
    _folio.notify(StoreMask.catalog);
    final sw = Stopwatch()..start();
    final count = await fetchModelsForProvider(
      providerId,
      showErrorToast: true,
    );
    sw.stop();
    if (_ses.disposed) return;
    final elapsedMs = sw.elapsedMilliseconds;
    _cat.providerProbes[providerId] = ProviderConnectionProbe(
      ok: count != null,
      latencyMs: elapsedMs,
      modelCount: count,
      diagnosticKey: count == null ? _ses.lastDiagnosticKey : null,
      diagnosticDetail: count == null ? _ses.diagnosticFor(null)?.detail : null,
      probedAtMs: _folio.clock().millisecondsSinceEpoch,
    );
    _folio.notify(StoreMask.catalog);
    if (count != null) {
      _folio.showToast(
        L10nKey.toastProviderConnectionOk,
        args: <String, Object?>{'durationMs': elapsedMs, 'count': count},
        tone: ToastTone.ok,
      );
    }
  }

  Future<(String, String)> loadProviderOverrides(String providerId) =>
      _folio.runNonFatal('provider_overrides_load', () async {
        final m = decodeKvJsonMap(
          await _gw.getKvMeta('provider.overrides:$providerId'),
        );
        return (
          m?['headers_json'] as String? ?? '',
          m?['body_json'] as String? ?? '',
        );
      }, ('', ''));

  Future<bool> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => _folio.guardBool(() async {
    await _gw.saveProviderOverrides(
      providerId: providerId,
      headersJson: headersJson,
      bodyJson: bodyJson,
    );
    if (_ses.disposed) return;
    _folio.showToast(L10nKey.toastSettingsSaved);
    _folio.notify(StoreMask.catalog);
  });
}
