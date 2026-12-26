import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/async_panel_state.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/prompt_library_ops.dart';
import '../../settings/agent/mcp_json_import.dart';
import '../../settings/providers/provider_verify_helper.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

/// Direct provider, model catalog, assistant, skill, MCP, memory, cron, OTA,
/// and storage-file controller.
///
/// Calls [BistreEngineGateway] directly for all mutations (including deletes)
/// with no undo-timer queues.
class CatalogController {
  CatalogController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  // --- Providers & API Keys ---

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

  Future<void> copyProviderShareCode(
    EngineProvider provider, {
    bool includeApiKey = false,
  }) => _folio.guardVoid(
    () async => _folio.copyText(
      await _gw.exportProviderShareCode(
        providerId: provider.id,
        includeApiKey: includeApiKey,
      ),
    ),
  );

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
  }) => verifyCustomProviderFlow(
    _folio,
    name: name,
    dialect: dialect,
    baseUrl: baseUrl,
    defaultModel: defaultModel,
    iconSlug: iconSlug,
    apiKey: apiKey,
    autoSelect: _autoSelectFetchedModelIfUnset,
  );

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
      unawaited(recordRecentModel(providerId, cleanModel));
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
    unawaited(recordRecentModel(providerId, cleanModel));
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
    await clearProviderModelCache(providerId);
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
      unawaited(saveCachedModels(providerId, list));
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
          final m? => ProviderAdvancedConfig.fromJson(m),
          null => const ProviderAdvancedConfig(),
        };
      }, const ProviderAdvancedConfig());

  Future<bool> saveProviderAdvanced(
    String providerId,
    ProviderAdvancedConfig cfg,
  ) async {
    final ok = await persistControllerKv(
      _folio,
      'provider.adv:$providerId',
      jsonEncode(cfg.toJson()),
    );
    if (ok && !_ses.disposed) {
      _cat.contextLimitModel = '';
      _folio.notify(StoreMask.provider);
    }
    return ok;
  }

  Future<void> testProviderConnection(String providerId) async {
    final sw = Stopwatch()..start();
    final count = await fetchModelsForProvider(
      providerId,
      showErrorToast: true,
    );
    sw.stop();
    if (count != null) {
      _folio.showToast(
        L10nKey.toastProviderConnectionOk,
        args: <String, Object?>{
          'durationMs': sw.elapsedMilliseconds,
          'count': count,
        },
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

  // --- Model Catalog Cache & Preferences ---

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

  Future<void> saveDefaultModels(DefaultModelsConfig next) => persistOptimistic(
    _folio,
    next,
    () => _cat.defaultModels,
    (v) => _cat.defaultModels = v,
    () => persistControllerKv(
      _folio,
      'settings.default_models',
      jsonEncode(next.toJson()),
    ),
    savedToastKey: L10nKey.toastSettingsSaved,
    notifyMask: StoreMask.provider,
  );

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
                  final Map<Object?, Object?> cat =>
                    EngineModelCatalogInfo.fromJson(cat.cast()),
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
                  if (m.catalog != null) 'catalog': m.catalog!.toJson(),
                },
            ],
          }),
        ),
      );

  Future<void> refreshCachedModelCatalogs() async {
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

  Future<void> refreshCatalogPrices() async {
    await _gw.refreshPrices();
    await refreshCachedModelCatalogs();
  }

  Future<void> refreshPrices() => _folio.guardVoid(refreshCatalogPrices);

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
    _cat.pruneProviderModelPrefs(providerId);
    await _folio.nonFatalVoid(
      'cached_models_clear',
      () => _gw.setKvMeta('provider.cached_models:$providerId', ''),
    );
  }

  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) => _folio.runNonFatal('lookup_model_catalog_info', () async {
    var info = await _gw.lookupModelCatalogInfo(providerId, modelId);
    if (info == null) {
      await _gw.refreshPrices();
      info = await _gw.lookupModelCatalogInfo(providerId, modelId);
    }
    return info;
  }, null);

  // --- Assistants & Per-Assistant Tool Overrides ---

  EngineAssistant? _assistantById(String id) =>
      _cat.assistants.where((a) => a.id == id).firstOrNull;

  Future<void> _reloadAssistants() async =>
      _cat.assistants = await _gw.listAssistants();

  Future<void> selectAssistant(String assistantId) async {
    _cat.activeAssistantId = assistantId;
    final assistant = _assistantById(assistantId);
    final active = _ts.activeThread;
    if (active != null && assistant != null) {
      if (_prefs.uiPrefs.newChatOnAssistantSwitch &&
          active.assistantId != assistantId &&
          _folio.visibleBranchNodes.isNotEmpty) {
        return _folio.createNewFolio(assistantId: assistantId);
      }
      try {
        final updated = await _gw.updateThread(
          threadId: active.id,
          assistantId: assistant.id,
        );
        if (_ses.disposed) return;
        _ts.upsertThread(updated);
      } catch (e) {
        _ses.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      }
    }
    _folio.notify(
      StoreMask.provider |
          StoreMask.thread |
          StoreMask.session |
          _folio.settingsController.dismissSettingsForChatMask(),
    );
  }

  Future<bool> createCustomAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String iconSlug = '',
    String defaultProviderId = '',
    String defaultModelId = '',
    int? temperatureMilli,
    int? maxOutputTokens,
    int? topPMilli,
  }) async {
    if (name.trim().isEmpty) return false;
    return _folio.guardBool(() async {
      final created = await _gw.createAssistant(
        name: name.trim(),
        roleSubtitle: roleSubtitle.trim(),
        systemPrompt: systemPrompt.trim(),
        defaultMode: 'act',
        badgeCode: '',
      );
      if ((iconSlug + defaultProviderId + defaultModelId).isNotEmpty ||
          (temperatureMilli ?? maxOutputTokens ?? topPMilli) != null) {
        await _gw.updateAssistant(
          assistantId: created.id,
          iconSlug: iconSlug,
          defaultProviderId: defaultProviderId,
          defaultModelId: defaultModelId,
          temperatureMilli: temperatureMilli,
          maxOutputTokens: maxOutputTokens,
          topPMilli: topPMilli,
        );
      }
      await _reloadAssistants();
      await selectAssistant(created.id);
      _folio.showToast(L10nKey.toastAssistantCreated);
    });
  }

  Future<bool> updateAssistant({
    required String assistantId,
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String? iconSlug,
    String? defaultProviderId,
    String? defaultModelId,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) async {
    if (name.trim().isEmpty) return false;
    return _folio.guardBool(() async {
      await _gw.updateAssistant(
        assistantId: assistantId,
        name: name.trim(),
        roleSubtitle: roleSubtitle.trim(),
        systemPrompt: systemPrompt.trim(),
        iconSlug: iconSlug,
        defaultProviderId: defaultProviderId,
        defaultModelId: defaultModelId,
        temperatureMilli: temperatureMilli,
        clearTemperature: clearTemperature,
        maxOutputTokens: maxOutputTokens,
        clearMaxOutputTokens: clearMaxOutputTokens,
        topPMilli: topPMilli,
        clearTopP: clearTopP,
      );
      await _reloadAssistants();
      _folio.showToast(L10nKey.toastAssistantUpdated);
      _folio.notify(StoreMask.provider);
    });
  }

  Future<bool> duplicateAssistant(String assistantId, String name) async =>
      switch (_assistantById(assistantId)) {
        final s? => createCustomAssistant(
          name: name,
          roleSubtitle: s.roleSubtitle,
          systemPrompt: s.systemPrompt,
          iconSlug: s.iconSlug,
          defaultProviderId: s.defaultProviderId,
          defaultModelId: s.defaultModelId,
          temperatureMilli: s.temperatureMilli,
          maxOutputTokens: s.maxOutputTokens,
          topPMilli: s.topPMilli,
        ),
        null => false,
      };

  Future<bool> deleteAssistant(String assistantId) => _folio.guardBool(
    () async {
      await _gw.deleteAssistant(assistantId);
      _cat.assistantTools.remove(assistantId);
      await _reloadAssistants();
      _ts.threads = await _gw.listThreads();
      _ts.syncActiveThreadFromList();
      final fallbackId = _cat.assistants.firstOrNull?.id ?? 'default_assistant';
      final activeThreadAssistant = _ts.activeThread?.assistantId;
      if (_cat.activeAssistantId == assistantId ||
          !_cat.assistants.any((a) => a.id == _cat.activeAssistantId)) {
        _cat.activeAssistantId =
            (activeThreadAssistant != null &&
                _cat.assistants.any((a) => a.id == activeThreadAssistant))
            ? activeThreadAssistant
            : fallbackId;
      }
      _folio.showToast(L10nKey.toastAssistantDeleted);
      _folio.notify(StoreMask.provider | StoreMask.thread);
    },
  );

  Future<String> assistantGreeting(String assistantId) => _folio.runNonFatal(
    'assistant_greeting_load',
    () async => await _gw.getKvMeta('$kGreetingKvPrefix$assistantId') ?? '',
    '',
  );

  Future<void> setAssistantGreeting(String assistantId, String text) =>
      _folio.guardVoid(
        () => _gw.setKvMeta('$kGreetingKvPrefix$assistantId', text.trim()),
      );

  AssistantToolConfig assistantToolsFor(String assistantId) =>
      _cat.assistantTools[assistantId] ?? AssistantToolConfig.empty;

  AssistantToolConfig get activeAssistantTools {
    final id = _folio.activeAssistant?.id ?? '';
    return id.isEmpty ? AssistantToolConfig.empty : assistantToolsFor(id);
  }

  bool get activeAssistantHasToolOverrides =>
      activeAssistantTools.hasCustomOverrides;

  String _normalizePreset(String raw) =>
      (raw == 'parchment' || raw == 'parchment_safe') ? 'strict' : raw;

  String get effectiveTrustPreset => _normalizePreset(
    activeAssistantTools.trustPreset ?? _prefs.settings.trustPreset,
  );

  String get effectiveWebSearchEndpoint =>
      activeAssistantTools.webSearchEndpoint ?? _cat.webSearchEndpoint;

  void _setAssistantToolsEntry(String id, AssistantToolConfig? config) =>
      config == null || config.isEmpty
      ? _cat.assistantTools.remove(id)
      : _cat.assistantTools[id] = config;

  Future<void> loadAllAssistantTools() => runBoundedConcurrency<String>(
    <String>[for (final a in _cat.assistants) a.id],
    (assistantId) => _folio.nonFatalVoid('load_assistant_tools', () async {
      if (_ses.disposed) return;
      final raw = await _gw.getKvMeta(
        '${AssistantToolConfig.kvPrefix}$assistantId',
      );
      if (_ses.disposed) return;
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
    final prev = _cat.assistantTools[cleanId];
    _setAssistantToolsEntry(cleanId, config);
    _folio.notify(StoreMask.catalogComposer);
    final ok = await persistControllerKv(
      _folio,
      '${AssistantToolConfig.kvPrefix}$cleanId',
      config.isEmpty ? '' : config.toJsonString(),
      revert: () {
        if (config.isEmpty
            ? !_cat.assistantTools.containsKey(cleanId)
            : identical(_cat.assistantTools[cleanId], config)) {
          _setAssistantToolsEntry(cleanId, prev);
        }
      },
    );
    if (ok && !_ses.disposed) _folio.invalidateContextUsage();
  }

  Future<void> setEffectiveTrustPreset(String preset) {
    final normalized = _normalizePreset(preset);
    final asst = _folio.activeAssistant;
    return asst != null && activeAssistantHasToolOverrides
        ? saveAssistantTools(
            asst.id,
            activeAssistantTools.copyWith(trustPreset: normalized),
          )
        : _folio.applySettingMutation(
            EngineSettingMutation.textValue('trust_preset', normalized),
            quiet: true,
          );
  }

  Future<void> setEffectiveWebSearchEndpoint(String endpoint) async {
    final clean = endpoint.trim();
    final needTrust = clean.isNotEmpty && effectiveTrustPreset == 'off';
    final asst = _folio.activeAssistant;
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
    if (needTrust) {
      await _folio.applySettingMutation(
        const EngineSettingMutation.textValue('trust_preset', 'guided_craft'),
        quiet: true,
      );
    }
    await setWebSearchEndpoint(clean);
  }

  Future<void> setWebSearchEndpoint(String url) =>
      persistWebSearchEndpoint(_folio, url);

  // --- Library, Chat Files, Checkpoints, Skills & Prompts ---

  List<EngineChatFile> get chatFiles =>
      _cat.library.chatFilesSlot.threadId == _ts.activeThread?.id
      ? _cat.library.chatFiles
      : const <EngineChatFile>[];

  bool get chatFilesLoading => _cat.library.chatFilesSlot.loading;
  Object? get chatFilesError => _cat.library.chatFilesSlot.error;
  bool get checkpointsLoading => _cat.library.checkpointsSlot.loading;
  Object? get checkpointsError => _cat.library.checkpointsSlot.error;

  Future<int> _loadSlot<T>(
    AsyncLoadSlot slot,
    String op,
    int mask,
    Future<T> Function(String threadId) fetch,
    void Function(T data) apply, {
    bool notifyChanges = true,
    int? generation,
  }) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return 0;
    final seq = slot.begin();
    bool stale() =>
        !_folio.isCurrentThread(threadId, generation) || seq != slot.seq;
    if (notifyChanges &&
        SchedulerBinding.instance.schedulerPhase !=
            SchedulerPhase.persistentCallbacks) {
      _folio.notify(mask);
    }
    try {
      final data = await fetch(threadId);
      if (stale()) return 0;
      apply(data);
      slot.succeed(threadId);
    } catch (e) {
      _folio.noteNonFatal(op, e);
      if (stale()) return 0;
      slot.fail(e);
    }
    if (notifyChanges) _folio.notify(mask);
    return mask;
  }

  List<EngineSkillIndex> get appSkills => _cat.library.appSkills;
  bool get installingSkill => _cat.library.installingSkill;
  bool get dataWipePending => _cat.library.wipePending;

  List<PromptPreset> get promptPresets {
    final systemPrompts = _cat.library.promptTemplates
        .where((p) => p.isSystemScope && !p.isHidden)
        .toList(growable: false);
    if (_cat.library.promptsLoaded || systemPrompts.isNotEmpty) {
      return <PromptPreset>[
        for (final p in systemPrompts)
          PromptPreset(id: p.id, name: p.title, text: p.body),
      ];
    }
    final raw = _prefs.settings.promptPresetsJson;
    if (_cat.library.presetsSourceJson != raw) {
      _cat.library
        ..presetsSourceJson = raw
        ..presets = _parsePresets(raw);
    }
    return _cat.library.presets;
  }

  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => _loadSlot<List<EngineChatFile>>(
    _cat.library.chatFilesSlot,
    'chat_files',
    StoreMask.catalog,
    _gw.listChatFiles,
    (files) => _cat.library.chatFiles = files,
    notifyChanges: notifyOnComplete,
    generation: generation,
  );

  Future<void> refreshCheckpoints() => _loadSlot<List<EngineCheckpoint>>(
    _cat.library.checkpointsSlot,
    'checkpoints_refresh',
    StoreMask.thread,
    _gw.listCheckpoints,
    (cps) => _ts.checkpoints = cps,
  );

  Future<void> ensureLibraryLoaded() async {
    if (_cat.library.loaded) return;
    _cat.library.loaded = true;
    await refreshLibrary();
  }

  Future<void> refreshLibrary() =>
      _folio.nonFatalVoid('library_refresh', () async {
        final raw = _prefs.settings.promptPresetsJson;
        final prompts = await _gw.listPromptTemplates(includeHidden: true);
        _cat.library
          ..loaded = true
          ..promptsLoaded = true
          ..appSkills = await _gw.listAppSkills()
          ..wipePending = await _gw.dataWipePending()
          ..promptTemplates = List<EnginePromptTemplate>.unmodifiable(prompts)
          ..presetsSourceJson = raw
          ..presets = _parsePresets(raw);
        _folio.notify(StoreMask.catalogComposer);
      });

  List<PromptPreset> _parsePresets(String? raw) {
    final decoded = tryDecodeJson(
      raw,
      (e) => _folio.noteNonFatal('prompt_presets_parse', e),
    );
    if (decoded is! List) return const <PromptPreset>[];
    return <PromptPreset>[
      for (final item in decoded.take(kMaxPromptPresets))
        if (item case {'name': final String name, 'text': final String text})
          PromptPreset(name: name, text: text),
    ];
  }

  Future<bool> installSkill(String source) async {
    final clean = source.trim();
    if (clean.isEmpty || _cat.library.installingSkill) return false;
    _cat.library.installingSkill = true;
    _folio.notify(StoreMask.catalog);
    try {
      return await _mutateAppSkills(
        () => _gw.installSkill(clean),
        L10nKey.toastSkillInstalled,
        tone: ToastTone.ok,
      );
    } finally {
      _cat.library.installingSkill = false;
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<bool> _mutateAppSkills(
    Future<void> Function() action,
    L10nKey toast, {
    ToastTone tone = ToastTone.info,
  }) => _folio.guardBool(() async {
    await action();
    _cat.library.appSkills = await _gw.listAppSkills();
    _cat.discoveredSkills = await _gw.discoverSkills(
      threadId: _ts.activeThread?.id,
    );
    _folio.showToast(toast, tone: tone);
    _folio.notify(StoreMask.catalogComposer);
  });

  Future<void> saveReplyAsSkill(EngineNode node) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return;
    await _mutateAppSkills(
      () => _gw.saveReplyAsSkill(threadId: threadId, nodeId: node.id),
      L10nKey.toastSkillSaved,
      tone: ToastTone.ok,
    );
  }

  Future<void> removeAppSkill(EngineSkillIndex skill) => _mutateAppSkills(
    () => _gw.removeAppSkill(skill.path),
    L10nKey.toastDeleted,
  );

  Future<void> _setDataWipe(Future<void> Function() action) =>
      _folio.guardVoid(() async {
        await action();
        _cat.library.wipePending = await _gw.dataWipePending();
        _folio.notify(StoreMask.catalog);
      });

  Future<void> requestDataWipe() => _setDataWipe(_gw.requestDataWipe);
  Future<void> cancelDataWipe() => _setDataWipe(_gw.cancelDataWipe);

  Future<void> savePromptPreset(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final firstLine = clean.split('\n').first.trim();
    final name = firstLine.characters.take(kPromptPresetNameChars).toString();
    final existing = _cat.library.promptTemplates
        .where((p) => p.isSystemScope && p.title == name && !p.isBuiltin)
        .firstOrNull;
    await _folio.savePromptTemplate(
      EnginePromptTemplate(
        id: existing?.id ?? '',
        title: name,
        body: clean,
        tags: existing?.tags ?? const <String>[],
        scope: 'system',
      ),
    );
  }

  Future<void> deletePromptPreset(PromptPreset preset) async {
    final targetId = preset.id.isNotEmpty
        ? preset.id
        : _cat.library.promptTemplates
              .where((p) => p.isSystemScope && p.title == preset.name)
              .firstOrNull
              ?.id;
    if (targetId != null) {
      await _folio.deletePromptTemplate(targetId, showDeletedToast: false);
    }
  }

  // --- MCP Servers ---

  Future<bool> hasMcpToken(String serverId) => _folio.runNonFatal(
    'mcp_token_load',
    () => _gw.hasMcpToken(serverId),
    false,
  );

  Future<bool> setMcpToken(String serverId, String token) =>
      guardControllerBoolToast(
        _folio,
        () => _gw.setMcpToken(serverId: serverId, token: token.trim()),
        L10nKey.toastSettingsSaved,
        ToastTone.ok,
      );

  Future<bool> _persistMcpList(
    List<EngineMcpServerConfig> list, {
    L10nKey? toast,
  }) => persistControllerKv(
    _folio,
    'agent.mcp_servers',
    jsonEncode([for (final s in list) s.toJson()]),
    savedToastKey: toast,
  );

  Future<void> persistMcpServers({L10nKey? toast}) async {
    if (await _persistMcpList(_cat.mcpServers, toast: toast)) {
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<void> addMcpServer(EngineMcpServerConfig server) async {
    final list = _cat.mcpServers;
    if (await _persistMcpList([
      ...list,
      server,
    ], toast: L10nKey.toastSettingsSaved)) {
      _cat.mcpServers = [...list, server.withoutPlaintextEnv()];
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<void> removeMcpServer(String serverId) async {
    final next = _cat.mcpServers
        .where((s) => s.id != serverId)
        .toList(growable: false);
    if (await _persistMcpList(next, toast: L10nKey.toastDeleted)) {
      _cat.mcpServers = next;
      _folio.notify(StoreMask.catalog);
    }
  }

  Future<EngineMcpRegistryPage?> searchMcpRegistry(
    String query, {
    String? cursor,
  }) => _folio.runNonFatal(
    'mcp_registry',
    () => _gw.searchMcpRegistry(query, cursor: cursor),
    null,
  );

  Future<McpDiscoveryOutcome> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async {
    try {
      final report = await _gw.discoverMcpServer(server);
      _cat.mcpCachedTools = {
        ..._cat.mcpCachedTools,
        server.id: List.unmodifiable(report.toolNames.toSet().toList()..sort()),
      };
      if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
      _folio.notify(StoreMask.catalog);
      return (report: report, failure: null);
    } catch (e) {
      _folio.noteNonFatal('mcp_discover', e);
      final detail = FolioControllerBase.extractDiagDetail(e);
      return (
        report: null,
        failure: (
          diagnosticKey: FolioControllerBase.extractDiagKey(e),
          detail: detail,
          reason: FolioControllerBase.extractDiagReason(detail),
        ),
      );
    }
  }

  Future<int> importMcpJsonText(String rawJson) =>
      _folio.runNonFatal('mcp_import', () async {
        final entries = parseMcpJsonEntries(
          rawJson,
          fallbackName: _folio.tKey(L10nKey.settingsAgentMcpImportedDefault),
        );
        if (entries.isEmpty) return 0;
        for (final entry in entries) {
          await addMcpServer(entry.server);
          final token = entry.bearerToken;
          if (token != null &&
              token.isNotEmpty &&
              _cat.mcpServers.any((s) => s.id == entry.server.id)) {
            await setMcpToken(entry.server.id, token);
          }
        }
        _folio.showToast(L10nKey.toastSettingsSaved, tone: ToastTone.ok);
        return entries.length;
      }, 0);

  Future<int> importMcpJsonFile(String filePath) => _folio.runNonFatal(
    'mcp_import',
    () async => importMcpJsonText(
      await readFileStringCapped(File(filePath), kMaxMcpConfigBytes),
    ),
    0,
  );

  // --- Memory, Progressive Skills & Cron Jobs ---

  List<EngineMemoryEntry> get memoryEntries => _cat.memoryEntries;
  List<EngineSkillIndex> get discoveredSkills => _cat.discoveredSkills;
  List<EngineSkillStateEntry> get skillsState => _cat.skillsState;
  List<EngineCronJob> get cronJobs => _cat.cronJobs;

  Future<void> refreshMemorySkillsAndCron() => refreshAgentWorkspace(_folio);

  Future<void> refreshDiscoveredSkills() =>
      _folio.nonFatalVoid('skills_discover', () async {
        final tid = _ts.activeThread?.id;
        final skills = await _gw.discoverSkills(threadId: tid);
        if (_ses.disposed || _ts.activeThread?.id != tid) return;
        _cat.discoveredSkills = skills;
        _folio.notify(StoreMask.catalogComposer);
      });

  Future<void> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  }) => runSetSkillEnabled(
    _folio,
    slug: slug,
    enabled: enabled,
    threadId: threadId,
  );

  Future<String> loadSkillBody(String skillPath, {String? threadId}) async {
    final clean = skillPath.trim();
    if (clean.isEmpty) return '';
    final tid = threadId ?? _ts.activeThread?.id;
    try {
      return await _gw.loadSkillBody(clean, threadId: tid);
    } catch (e) {
      _folio.fail(e, threadId: _prefs.settingsOpen ? null : tid);
      return '';
    }
  }

  Future<void> _upsertMem(
    String scope,
    String scopeId,
    String key,
    String content, {
    String? id,
    bool pinned = false,
    L10nKey? toast,
  }) => _folio.guardVoid(() async {
    await _gw.upsertMemoryEntry(
      id: id,
      scope: scope,
      scopeId: scopeId,
      key: key,
      content: content,
      pinned: pinned,
    );
    _cat.memoryEntries = await _gw.listMemoryEntries();
    if (toast != null) _folio.showToast(toast);
    _folio.invalidateContextUsage();
    _folio.notify(StoreMask.catalog);
  });

  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
    String scopeId = 'default',
  }) async {
    final c = content.trim();
    if (c.isEmpty) return;
    await _upsertMem(
      scope,
      scopeId,
      'note_${DateTime.now().millisecondsSinceEpoch}',
      c,
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> updateMemoryEntry(EngineMemoryEntry e, String content) async {
    final c = content.trim();
    if (c.isEmpty || c == e.content) return;
    await _upsertMem(
      e.scope,
      e.scopeId,
      e.key,
      c,
      id: e.id,
      pinned: e.pinned,
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> toggleMemoryPinned(EngineMemoryEntry e) => _upsertMem(
    e.scope,
    e.scopeId,
    e.key,
    e.content,
    id: e.id,
    pinned: !e.pinned,
  );

  Future<void> deleteMemoryEntry(String id) => _folio.guardVoid(() async {
    await _gw.deleteMemoryEntry(id);
    _cat.memoryEntries = await _gw.listMemoryEntries();
    _folio.showToast(L10nKey.toastDeleted);
    _folio.invalidateContextUsage();
    _folio.notify(StoreMask.catalog);
  });

  Future<void> _upsertCron(EngineCronJob job, {L10nKey? toast}) =>
      _folio.guardVoid(() async {
        await _gw.upsertCronJob(job);
        _cat.cronJobs = await _gw.listCronJobs();
        if (toast != null) _folio.showToast(toast);
        _folio.invalidateContextUsage();
        _folio.notify(StoreMask.catalog);
      });

  Future<void> createCronJob({
    required String name,
    required String scheduleExpr,
    required String prompt,
    String workspaceId = 'default',
  }) => _upsertCron(
    EngineCronJob(
      name: name.trim(),
      workspaceId: workspaceId,
      scheduleExpr: scheduleExpr.trim(),
      prompt: prompt.trim(),
      assistantId: _folio.activeAssistantId,
      unattendedPolicy: _prefs.settings.unattendedPolicy,
      useWorktree: _prefs.settings.unattendedPolicy == 'sandbox_worktree_auto',
    ),
    toast: L10nKey.toastSettingsSaved,
  );

  Future<void> toggleCronJobEnabled(EngineCronJob job, bool enabled) =>
      _upsertCron(
        EngineCronJob(
          id: job.id,
          name: job.name,
          workspaceId: job.workspaceId,
          assistantId: job.assistantId,
          scheduleExpr: job.scheduleExpr,
          prompt: job.prompt,
          mode: job.mode,
          unattendedPolicy: job.unattendedPolicy,
          useWorktree: job.useWorktree,
          enabled: enabled,
          nextRunMs: job.nextRunMs,
          lastRunId: job.lastRunId,
          lastStatus: job.lastStatus,
        ),
      );

  Future<void> deleteCronJob(String jobId) => _folio.guardVoid(() async {
    await _gw.deleteCronJob(jobId);
    _cat.cronJobs = await _gw.listCronJobs();
    _folio.showToast(L10nKey.toastDeleted);
    _folio.invalidateContextUsage();
    _folio.notify(StoreMask.catalog);
  });

  // --- OTA Updates & Storage Files ---

  String? get lastOtaDiagnostic => _cat.lastOtaDiagnostic;
  String? get lastOtaDetail => _cat.lastOtaDetail;
  List<EngineStorageFileEntry> get storageFiles => _cat.storageFiles;

  bool get showUpdateBanner =>
      ((_cat.updateCheck?.updateAvailable ?? false) ||
          _cat.stagingUpdate ||
          _cat.installingUpdate ||
          _cat.pendingUpdateVersion != null) &&
      !_cat.updateBannerDismissed;

  void dismissUpdateBanner() {
    if (_cat.updateBannerDismissed) return;
    _cat.updateBannerDismissed = true;
    _folio.notify(StoreMask.catalog);
  }

  void _clearOtaError() => _cat.lastOtaDiagnostic = _cat.lastOtaDetail = null;

  void _recordOtaError(Object e) {
    _cat.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
    _cat.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
  }

  Future<void> _runOtaOp(
    Future<void> Function() body, {
    bool silent = false,
  }) async {
    try {
      await body();
    } catch (e) {
      if (!silent) _recordOtaError(e);
    }
  }

  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) async {
    if (_cat.checkingUpdates) return;
    _cat.checkingUpdates = true;
    if (!background) _clearOtaError();
    _folio.notify(StoreMask.catalog);
    await _runOtaOp(
      () async => _cat.updateCheck = await _gw.checkForUpdates(
        feedUrlOverride: feedUrlOverride,
      ),
      silent: background,
    );
    _cat.checkingUpdates = false;
    _folio.notify(StoreMask.catalog);
  }

  Future<void> stageAvailableUpdate() => _stageUpdateImpl(reinstall: false);
  Future<void> reinstallCurrentVersion() => _stageUpdateImpl(reinstall: true);

  Future<void> _stageUpdateImpl({required bool reinstall}) async {
    final check = _cat.updateCheck;
    if (check == null || _cat.stagingUpdate) return;
    final ver = reinstall ? check.currentVersion : check.latestVersion;
    _cat
      ..stagingUpdate = true
      ..updateBannerDismissed = false;
    _clearOtaError();
    _folio.updateDownloadProgress.value = UpdateDownloadProgress(
      version: ver,
      downloadedBytes: 0,
      totalBytes: check.downloadSizeBytes,
      phase: 'downloading',
    );
    _folio.notify(StoreMask.catalog);
    try {
      await (reinstall ? _gw.reinstallUpdate : _gw.stageUpdate)(ver);
      if (_ses.disposed) return;
      _cat
        ..pendingUpdateVersion = ver
        ..updateBannerDismissed = false;
    } catch (e) {
      if (_ses.disposed) return;
      _recordOtaError(e);
      _folio.showToast(
        L10nKey.toastUpdateStageFailed,
        tone: ToastTone.error,
        actionKey: L10nKey.settingsOtaOpenUpdates,
        onAction: () =>
            _folio.openSettingsAt(SettingsTab.data, sectionKey: 'updates'),
        duration: const Duration(seconds: 6),
      );
    } finally {
      if (!_ses.disposed) {
        _cat.stagingUpdate = false;
        _folio.updateDownloadProgress.value = null;
        _folio.notify(StoreMask.catalog);
      }
    }
  }

  Future<void> loadPendingUpdate() async {
    await _runOtaOp(
      () async => _cat.pendingUpdateVersion = await _gw.pendingUpdateVersion(),
    );
    _folio.notify(StoreMask.catalog);
  }

  Future<void> installUpdate() async {
    if (_cat.installingUpdate || _cat.pendingUpdateVersion == null) return;
    _cat.installingUpdate = true;
    _clearOtaError();
    _folio.notify(StoreMask.catalog);
    await _runOtaOp(() async {
      final apk = await _gw.installStagedUpdate();
      if (apk.isEmpty) {
        _cat.pendingUpdateVersion = null;
        await ServicesBinding.instance.exitApplication(AppExitType.cancelable);
      } else if (!await BistreDesktopHost.installUpdate(apk)) {
        throw Exception('diag.ota.install_failed');
      }
    });
    _cat.installingUpdate = false;
    _folio.notify(StoreMask.catalog);
  }

  Future<void> refreshStorageFiles() =>
      _folio.nonFatalVoid('list_storage_files', () async {
        _cat.storageFiles = await _gw.listStorageFiles();
        _cat.storageStats = await _gw.getStorageStats();
        _folio.notify(StoreMask.catalog);
      });

  Future<void> deleteStorageFile(String relPath) => _folio.guardVoid(() async {
    await _gw.deleteStorageFile(relPath);
    await refreshStorageFiles();
  });

  Future<int> cleanUnusedStorageFiles() => _folio.guardOr(0, () async {
    final freed = await _gw.cleanUnusedStorageFiles();
    await refreshStorageFiles();
    if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
    _folio.showToast(L10nKey.toastStorageCleaned);
    return freed;
  });
}

/// Forwarding facade on [FolioController] delegating to [CatalogController].
extension CatalogControllerFacade on FolioController {
  Future<EngineProvider?> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    String customIconPath = '',
    String? apiKey,
  }) => catalogController.createProvider(
    name: name,
    dialect: dialect,
    baseUrl: baseUrl,
    defaultModel: defaultModel,
    iconSlug: iconSlug,
    customIconPath: customIconPath,
    apiKey: apiKey,
  );
  Future<void> copyProviderShareCode(
    EngineProvider provider, {
    bool includeApiKey = false,
  }) => catalogController.copyProviderShareCode(
    provider,
    includeApiKey: includeApiKey,
  );
  Future<EngineProvider?> importProviderShareCode(String code) =>
      catalogController.importProviderShareCode(code);
  Future<bool> verifyAndSaveProviderApiKey(String providerId, String rawKey) =>
      catalogController.verifyAndSaveProviderApiKey(providerId, rawKey);
  Future<EngineProvider?> verifyAndCreateCustomProvider({
    required String name,
    required String baseUrl,
    required String defaultModel,
    String dialect = 'custom_openai',
    String iconSlug = 'server',
    String? apiKey,
  }) => catalogController.verifyAndCreateCustomProvider(
    name: name,
    baseUrl: baseUrl,
    defaultModel: defaultModel,
    dialect: dialect,
    iconSlug: iconSlug,
    apiKey: apiKey,
  );
  Future<void> clearProviderApiKey(String providerId) =>
      catalogController.clearProviderApiKey(providerId);
  Future<List<String>> loadProviderApiKeys(String providerId) =>
      catalogController.loadProviderApiKeys(providerId);
  Future<bool> addProviderApiKey(String providerId, String rawInput) =>
      catalogController.addProviderApiKey(providerId, rawInput);
  Future<bool> removeProviderApiKeyAt(String providerId, int index) =>
      catalogController.removeProviderApiKeyAt(providerId, index);
  Future<bool> promoteProviderApiKey(String providerId, int index) =>
      catalogController.promoteProviderApiKey(providerId, index);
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
  }) => catalogController.saveProviderConfig(
    providerId: providerId,
    name: name,
    baseUrl: baseUrl,
    defaultModel: defaultModel,
    isEnabled: isEnabled,
    useServerStateCache: useServerStateCache,
    iconSlug: iconSlug,
    customIconPath: customIconPath,
    activate: activate,
  );
  Future<bool> setActiveProviderAndModel(
    String providerId,
    String modelId, {
    bool forOpenChat = false,
  }) => catalogController.setActiveProviderAndModel(
    providerId,
    modelId,
    forOpenChat: forOpenChat,
  );
  Future<void> deleteProvider(String providerId) =>
      catalogController.deleteProvider(providerId);
  EngineDialectDescriptor? dialectDescriptor(String dialect) =>
      catalogController.dialectDescriptor(dialect);
  Future<bool> saveProviderAdvanced(
    String providerId,
    ProviderAdvancedConfig cfg,
  ) => catalogController.saveProviderAdvanced(providerId, cfg);
  Future<void> testProviderConnection(String providerId) =>
      catalogController.testProviderConnection(providerId);
  Future<(String, String)> loadProviderOverrides(String providerId) =>
      catalogController.loadProviderOverrides(providerId);
  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => catalogController.saveProviderOverrides(
    providerId: providerId,
    headersJson: headersJson,
    bodyJson: bodyJson,
  );
  DefaultModelsConfig get defaultModels => catalogController.defaultModels;
  Future<void> saveDefaultModels(DefaultModelsConfig next) =>
      catalogController.saveDefaultModels(next);
  Future<void> loadCachedModelsForProviders() =>
      catalogController.loadCachedModelsForProviders();
  Future<void> ensureCachedModelsLoaded(String providerId) =>
      catalogController.ensureCachedModelsLoaded(providerId);
  Future<void> refreshCachedModelCatalogs() =>
      catalogController.refreshCachedModelCatalogs();
  Future<void> loadModelPickerPrefs({bool force = false}) =>
      catalogController.loadModelPickerPrefs(force: force);
  Future<void> toggleFavoriteModel(String providerId, String modelId) =>
      catalogController.toggleFavoriteModel(providerId, modelId);
  Future<void> removeModelForProvider(String providerId, String modelId) =>
      catalogController.removeModelForProvider(providerId, modelId);
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) => catalogController.lookupModelCatalogInfo(providerId, modelId);
  Future<void> selectAssistant(String assistantId) =>
      catalogController.selectAssistant(assistantId);
  Future<bool> createCustomAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String iconSlug = '',
    String defaultProviderId = '',
    String defaultModelId = '',
    int? temperatureMilli,
    int? maxOutputTokens,
    int? topPMilli,
  }) => catalogController.createCustomAssistant(
    name: name,
    roleSubtitle: roleSubtitle,
    systemPrompt: systemPrompt,
    iconSlug: iconSlug,
    defaultProviderId: defaultProviderId,
    defaultModelId: defaultModelId,
    temperatureMilli: temperatureMilli,
    maxOutputTokens: maxOutputTokens,
    topPMilli: topPMilli,
  );
  Future<bool> updateAssistant({
    required String assistantId,
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String? iconSlug,
    String? defaultProviderId,
    String? defaultModelId,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) => catalogController.updateAssistant(
    assistantId: assistantId,
    name: name,
    roleSubtitle: roleSubtitle,
    systemPrompt: systemPrompt,
    iconSlug: iconSlug,
    defaultProviderId: defaultProviderId,
    defaultModelId: defaultModelId,
    temperatureMilli: temperatureMilli,
    clearTemperature: clearTemperature,
    maxOutputTokens: maxOutputTokens,
    clearMaxOutputTokens: clearMaxOutputTokens,
    topPMilli: topPMilli,
    clearTopP: clearTopP,
  );
  Future<bool> duplicateAssistant(String assistantId, String name) =>
      catalogController.duplicateAssistant(assistantId, name);
  Future<bool> deleteAssistant(String assistantId) =>
      catalogController.deleteAssistant(assistantId);
  Future<String> assistantGreeting(String assistantId) =>
      catalogController.assistantGreeting(assistantId);
  Future<void> setAssistantGreeting(String assistantId, String text) =>
      catalogController.setAssistantGreeting(assistantId, text);
  AssistantToolConfig assistantToolsFor(String assistantId) =>
      catalogController.assistantToolsFor(assistantId);
  AssistantToolConfig get activeAssistantTools =>
      catalogController.activeAssistantTools;
  bool get activeAssistantHasToolOverrides =>
      catalogController.activeAssistantHasToolOverrides;
  String get effectiveTrustPreset => catalogController.effectiveTrustPreset;
  String get effectiveWebSearchEndpoint =>
      catalogController.effectiveWebSearchEndpoint;
  Future<void> saveAssistantTools(
    String assistantId,
    AssistantToolConfig config,
  ) => catalogController.saveAssistantTools(assistantId, config);
  Future<void> setEffectiveTrustPreset(String preset) =>
      catalogController.setEffectiveTrustPreset(preset);
  Future<void> setEffectiveWebSearchEndpoint(String endpoint) =>
      catalogController.setEffectiveWebSearchEndpoint(endpoint);
  List<EngineChatFile> get chatFiles => catalogController.chatFiles;
  bool get chatFilesLoading => catalogController.chatFilesLoading;
  Object? get chatFilesError => catalogController.chatFilesError;
  bool get checkpointsLoading => catalogController.checkpointsLoading;
  Object? get checkpointsError => catalogController.checkpointsError;
  List<EngineSkillIndex> get appSkills => catalogController.appSkills;
  bool get installingSkill => catalogController.installingSkill;
  bool get dataWipePending => catalogController.dataWipePending;
  List<PromptPreset> get promptPresets => catalogController.promptPresets;
  Future<void> ensureLibraryLoaded() => catalogController.ensureLibraryLoaded();
  Future<bool> installSkill(String source) =>
      catalogController.installSkill(source);
  Future<void> saveReplyAsSkill(EngineNode node) =>
      catalogController.saveReplyAsSkill(node);
  Future<void> removeAppSkill(EngineSkillIndex skill) =>
      catalogController.removeAppSkill(skill);
  Future<void> requestDataWipe() => catalogController.requestDataWipe();
  Future<void> cancelDataWipe() => catalogController.cancelDataWipe();
  Future<void> savePromptPreset(String text) =>
      catalogController.savePromptPreset(text);
  Future<void> deletePromptPreset(PromptPreset preset) =>
      catalogController.deletePromptPreset(preset);
  Future<bool> hasMcpToken(String serverId) =>
      catalogController.hasMcpToken(serverId);
  Future<void> removeMcpServer(String serverId) =>
      catalogController.removeMcpServer(serverId);
  Future<EngineMcpRegistryPage?> searchMcpRegistry(
    String query, {
    String? cursor,
  }) => catalogController.searchMcpRegistry(query, cursor: cursor);
  Future<McpDiscoveryOutcome> discoverMcpServer(EngineMcpServerConfig server) =>
      catalogController.discoverMcpServer(server);
  Future<int> importMcpJsonText(String rawJson) =>
      catalogController.importMcpJsonText(rawJson);
  Future<int> importMcpJsonFile(String filePath) =>
      catalogController.importMcpJsonFile(filePath);
  List<EngineMemoryEntry> get memoryEntries => catalogController.memoryEntries;
  List<EngineSkillIndex> get discoveredSkills =>
      catalogController.discoveredSkills;
  List<EngineSkillStateEntry> get skillsState => catalogController.skillsState;
  List<EngineCronJob> get cronJobs => catalogController.cronJobs;
  Future<void> refreshMemorySkillsAndCron() =>
      catalogController.refreshMemorySkillsAndCron();
  Future<void> refreshDiscoveredSkills() =>
      catalogController.refreshDiscoveredSkills();
  Future<void> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  }) => catalogController.setSkillEnabled(
    slug: slug,
    enabled: enabled,
    threadId: threadId,
  );
  Future<String> loadSkillBody(String skillPath, {String? threadId}) =>
      catalogController.loadSkillBody(skillPath, threadId: threadId);
  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
    String scopeId = 'default',
  }) => catalogController.addMemoryEntry(
    content: content,
    scope: scope,
    scopeId: scopeId,
  );
  Future<void> updateMemoryEntry(EngineMemoryEntry e, String content) =>
      catalogController.updateMemoryEntry(e, content);
  Future<void> toggleMemoryPinned(EngineMemoryEntry e) =>
      catalogController.toggleMemoryPinned(e);
  Future<void> deleteMemoryEntry(String id) =>
      catalogController.deleteMemoryEntry(id);
  Future<void> createCronJob({
    required String name,
    required String scheduleExpr,
    required String prompt,
    String workspaceId = 'default',
  }) => catalogController.createCronJob(
    name: name,
    scheduleExpr: scheduleExpr,
    prompt: prompt,
    workspaceId: workspaceId,
  );
  Future<void> toggleCronJobEnabled(EngineCronJob job, bool enabled) =>
      catalogController.toggleCronJobEnabled(job, enabled);
  Future<void> deleteCronJob(String jobId) =>
      catalogController.deleteCronJob(jobId);
  String? get lastOtaDiagnostic => catalogController.lastOtaDiagnostic;
  String? get lastOtaDetail => catalogController.lastOtaDetail;
  List<EngineStorageFileEntry> get storageFiles =>
      catalogController.storageFiles;
  bool get showUpdateBanner => catalogController.showUpdateBanner;
  void dismissUpdateBanner() => catalogController.dismissUpdateBanner();
  Future<void> stageAvailableUpdate() =>
      catalogController.stageAvailableUpdate();
  Future<void> reinstallCurrentVersion() =>
      catalogController.reinstallCurrentVersion();
  Future<void> installUpdate() => catalogController.installUpdate();
  Future<void> refreshStorageFiles() => catalogController.refreshStorageFiles();
  Future<void> deleteStorageFile(String relPath) =>
      catalogController.deleteStorageFile(relPath);
  Future<int> cleanUnusedStorageFiles() =>
      catalogController.cleanUnusedStorageFiles();
}
