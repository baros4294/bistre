import 'dart:async';
import 'dart:convert';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/providers/provider_verify_helper.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';

/// Direct provider configuration, API key vault, verification, endpoint
/// resolution, and custom HTTP override controller.
class ProviderCatalogController {
  ProviderCatalogController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  void _autoFillCatalog(String providerId, String? modelId) {
    if (modelId != null && modelId.trim().isNotEmpty) {
      unawaited(
        _folio.modelCatalogController.autoFillModelFromCatalog(
          providerId,
          modelId,
        ),
      );
    }
  }

  void _clearCatalogDiag() => _prefs.settingsOpen
      ? _ses.clearSettingsDiagnostic()
      : _ses.lastDiagnosticKey = null;

  Future<void> _reloadProvidersAndNotify(
    L10nKey toast,
    int mask, {
    bool reloadSettings = false,
  }) async {
    _cat.providers = await _gw.listProviders();
    if (reloadSettings) _folio.replaceSettings(await _gw.loadSettings());
    _clearCatalogDiag();
    _folio.showToast(toast);
    _folio.notify(mask);
  }

  Future<EngineProvider?> _runProviderCreate(
    Future<EngineProvider> Function() create, {
    required bool reloadSettings,
  }) => _folio.guardNullable(() async {
    final created = await create();
    await _reloadProvidersAndNotify(
      L10nKey.toastProviderAdded,
      reloadSettings ? StoreMask.providerSettings : StoreMask.providerSync,
      reloadSettings: reloadSettings,
    );
    if (created.hasCredentials) unawaited(_maybeAutoFetchModels(created.id));
    _autoFillCatalog(created.id, created.defaultModel);
    return created;
  });

  Future<EngineProvider?> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    String customIconPath = '',
    String? apiKey,
  }) async {
    if (name.trim().isEmpty || baseUrl.trim().isEmpty) return null;
    final rawKey = apiKey?.trim();
    return _runProviderCreate(
      () => _gw.createProvider(
        name: name.trim(),
        dialect: dialect,
        baseUrl: baseUrl.trim(),
        defaultModel: defaultModel.trim(),
        iconSlug: iconSlug.trim(),
        customIconPath: customIconPath.trim(),
        apiKey: rawKey != null && rawKey.isNotEmpty ? rawKey : null,
      ),
      reloadSettings: true,
    );
  }

  Future<EngineProvider?> importProviderShareCode(String code) async =>
      code.trim().isEmpty
      ? null
      : _runProviderCreate(
          () => _gw.importProviderShareCode(code.trim()),
          reloadSettings: false,
        );

  Future<bool> verifyAndSaveProviderApiKey(String providerId, String rawKey) =>
      verifyProviderApiKeyFlow(
        _folio,
        providerId,
        rawKey,
        _autoSelectFetchedModelIfUnset,
      );

  Future<EngineProvider?> verifyAndCreateCustomProvider({
    required String name,
    required String baseUrl,
    required String defaultModel,
    String dialect = 'custom_openai',
    String iconSlug = 'server',
    String? apiKey,
  }) async {
    final created = await verifyCustomProviderFlow(
      _folio,
      name: name,
      dialect: dialect,
      baseUrl: baseUrl,
      defaultModel: defaultModel,
      iconSlug: iconSlug,
      apiKey: apiKey,
      autoSelect: _autoSelectFetchedModelIfUnset,
    );
    if (created != null) _autoFillCatalog(created.id, created.defaultModel);
    return created;
  }

  Future<bool> saveProviderApiKey(String providerId, String rawKey) async {
    if (rawKey.trim().isEmpty) return false;
    return _folio.guardBool(() async {
      await _gw.setProviderApiKey(
        providerId: providerId,
        apiKey: rawKey.trim(),
      );
      _cat.providerKeysRevision++;
      await _reloadProvidersAndNotify(
        L10nKey.toastKeySaved,
        StoreMask.providerSettings,
        reloadSettings: true,
      );
      unawaited(_maybeAutoFetchModels(providerId));
    });
  }

  Future<void> clearProviderApiKey(String providerId) =>
      _folio.guardVoid(() async {
        await _gw.clearProviderApiKey(providerId);
        _cat.providerKeysRevision++;
        await _reloadProvidersAndNotify(
          L10nKey.toastKeyRemoved,
          StoreMask.providerSettings,
          reloadSettings: true,
        );
      });

  Future<List<String>> loadProviderApiKeys(String providerId) =>
      _folio.runNonFatal(
        'load_provider_api_keys',
        () => _gw.getProviderApiKeys(providerId),
        const <String>[],
      );

  Future<List<String>?> _readProviderKeysOrFail(String id) => _folio
      .guardNullable(() async => List.of(await _gw.getProviderApiKeys(id)));

  Future<bool> addProviderApiKey(String providerId, String rawInput) async {
    final clean = rawInput.trim();
    if (clean.isEmpty) return false;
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

  Future<bool> removeProviderApiKeyAt(String providerId, int index) async {
    final existing = await _readProviderKeysOrFail(providerId);
    if (existing == null || index < 0 || index >= existing.length) return false;
    existing.removeAt(index);
    if (existing.isEmpty) {
      await clearProviderApiKey(providerId);
      return true;
    }
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  Future<bool> promoteProviderApiKey(String providerId, int index) async {
    final existing = await _readProviderKeysOrFail(providerId);
    if (existing == null || index <= 0 || index >= existing.length) {
      return false;
    }
    existing.insert(0, existing.removeAt(index));
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  Future<void> _patchActiveModel(String providerId, String modelId) async {
    await _folio.applySettingMutation(
      EngineSettingMutation.textValue('active_provider_id', providerId),
      quiet: true,
      notifyUi: false,
    );
    await _folio.applySettingMutation(
      EngineSettingMutation.textValue('active_model_id', modelId),
      quiet: true,
      notifyUi: false,
    );
  }

  Future<bool> saveProviderConfig({
    required String providerId,
    String? name,
    String? baseUrl,
    String? defaultModel,
    bool? isEnabled,
    bool? useServerStateCache,
    String? iconSlug,
    String? customIconPath,
    bool activate = false,
  }) => _folio.guardBool(() async {
    final updated = await _gw.updateProvider(
      providerId: providerId,
      name: name,
      baseUrl: baseUrl,
      defaultModel: defaultModel,
      isEnabled: isEnabled,
      useServerStateCache: useServerStateCache,
      iconSlug: iconSlug,
      customIconPath: customIconPath,
    );
    if (activate || _prefs.settings.activeProviderId == providerId) {
      await _patchActiveModel(
        providerId,
        updated.defaultModel.isNotEmpty
            ? updated.defaultModel
            : _prefs.settings.activeModelId,
      );
    }
    await _reloadProvidersAndNotify(
      L10nKey.toastSettingsSaved,
      StoreMask.providerSettings,
    );
    _autoFillCatalog(providerId, defaultModel);
  });

  Future<bool> setActiveProviderAndModel(
    String providerId,
    String modelId, {
    bool forOpenChat = false,
  }) => _folio.guardOr(false, () async {
    final cleanModel = modelId.trim();
    final active = _ts.activeThread;
    Future<EngineThread> updateModel(String id) => _gw.updateThread(
      threadId: id,
      providerIdOverride: providerId,
      modelIdOverride: cleanModel,
    );
    if (forOpenChat) {
      if (active == null) return false;
      final updated = await updateModel(active.id);
      if (_ses.disposed) return false;
      _ts.upsertThread(updated);
      _ses.clearDiagnosticFor(active.id);
      unawaited(
        _folio.modelCatalogController.recordRecentModel(providerId, cleanModel),
      );
      _autoFillCatalog(providerId, cleanModel);
      _folio.showToast(L10nKey.toastSettingsSaved);
      _folio.notify(StoreMask.thread | StoreMask.sessionComposer);
      return true;
    }
    if (cleanModel.isNotEmpty) {
      await _gw.updateProvider(
        providerId: providerId,
        defaultModel: cleanModel,
      );
    }
    await _patchActiveModel(providerId, cleanModel);
    unawaited(
      _folio.modelCatalogController.recordRecentModel(providerId, cleanModel),
    );
    _autoFillCatalog(providerId, cleanModel);
    final assistant = _folio.activeAssistant;
    final hasOverride =
        active != null &&
        [
          active.providerIdOverride,
          active.modelIdOverride,
          assistant?.defaultProviderId,
          assistant?.defaultModelId,
        ].any((v) => v?.trim().isNotEmpty ?? false);
    if (hasOverride) _ts.upsertThread(await updateModel(active.id));
    await _reloadProvidersAndNotify(
      L10nKey.toastSettingsSaved,
      StoreMask.providerSettings | (hasOverride ? StoreMask.thread : 0),
    );
    return true;
  });

  Future<void> deleteProvider(String providerId) => _folio.guardVoid(() async {
    await _gw.deleteProvider(providerId);
    _cat.providers = await _gw.listProviders();
    _folio.replaceSettings(await _gw.loadSettings());
    await _folio.modelCatalogController.clearProviderModelCache(providerId);
    _folio.showToast(L10nKey.toastProviderDeleted);
    _folio.notify(StoreMask.provider | StoreMask.prefs);
  });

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
    _cat.loadingModelsProviderId = providerId;
    _clearCatalogDiag();
    _folio.notify(StoreMask.session | StoreMask.catalog);
    try {
      final list = await _gw.fetchProviderModels(providerId);
      _cat.modelsByProvider[providerId] = list;
      _cat.loadingModelsProviderId = null;
      unawaited(
        _folio.modelCatalogController.saveCachedModels(providerId, list),
      );
      await _autoSelectFetchedModelIfUnset(providerId, list);
      _folio.notify(StoreMask.providerSettings);
      return list.length;
    } catch (e) {
      _cat.loadingModelsProviderId = null;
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

  Future<void> _autoSelectFetchedModelIfUnset(
    String providerId,
    List<EngineProviderModel> list,
  ) {
    final provider = _providerById(providerId);
    final picked = provider != null && provider.defaultModel.trim().isEmpty
        ? pickDefaultTextModel(list)
        : null;
    if (_ses.disposed || picked == null) return Future<void>.value();
    return _folio.nonFatalVoid('auto_select_model', () async {
      await _gw.updateProvider(providerId: providerId, defaultModel: picked);
      if (_ses.disposed) return;
      _cat.providers = await _gw.listProviders();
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
    });
  }

  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => _gw.resolveProviderEndpoint(dialect, baseUrl);

  EngineDialectDescriptor? dialectDescriptor(String dialect) =>
      _gw.dialectDescriptors().where((d) => d.id == dialect).firstOrNull;

  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      _folio.runNonFatal('load_provider_adv', () async {
        final raw = await _gw.getKvMeta('provider.adv:$providerId');
        return switch (decodeKvJsonMap(raw)) {
          final m? => ProviderAdvancedConfig.fromWireMap(m),
          null => const ProviderAdvancedConfig(),
        };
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
    final probedAtMs = _folio.clock().millisecondsSinceEpoch;
    final elapsedMs = sw.elapsedMilliseconds;
    _cat.providerProbes[providerId] = ProviderConnectionProbe(
      ok: count != null,
      latencyMs: elapsedMs,
      modelCount: count,
      diagnosticKey: count == null ? _ses.lastDiagnosticKey : null,
      diagnosticDetail: count == null ? _ses.diagnosticFor(null)?.detail : null,
      probedAtMs: probedAtMs,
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
        return m == null
            ? ('', '')
            : (
                m['headers_json'] as String? ?? '',
                m['body_json'] as String? ?? '',
              );
      }, ('', ''));

  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => _folio.guardVoid(() async {
    await _gw.saveProviderOverrides(
      providerId: providerId,
      headersJson: headersJson,
      bodyJson: bodyJson,
    );
    _folio.showToast(L10nKey.toastSettingsSaved);
    _folio.notify(StoreMask.catalog);
  });
}
