import 'dart:async';
import 'dart:convert';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/providers/provider_verify_helper.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';

part 'provider_discovery_probes.dart';

abstract class _ProviderCatalogBase {
  _ProviderCatalogBase(this._folio);

  static final RegExp _kKeyDelimRe = RegExp(r'[\s,;]+');

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  void _autoFillCatalog(String providerId, String? modelId) {
    if (_ses.disposed || modelId == null || modelId.trim().isEmpty) return;
    unawaited(
      _folio.modelCatalogController.autoFillModelFromCatalog(
        providerId,
        modelId,
      ),
    );
  }

  bool _clearCatalogDiag() {
    final had = _prefs.settingsOpen
        ? _ses.settingsDiagnostic != null
        : _ses.lastDiagnosticKey != null;
    if (_prefs.settingsOpen) {
      _ses.clearSettingsDiagnostic();
    } else {
      _ses.lastDiagnosticKey = null;
    }
    return had;
  }

  Future<void> _reloadProvidersAndNotify(
    L10nKey toast,
    int mask, {
    bool reloadSettings = false,
  }) async {
    _cat.providers = await _gw.listProviders();
    if (_ses.disposed) return;
    if (reloadSettings) {
      final settings = await _gw.loadSettings();
      if (_ses.disposed) return;
      _folio.replaceSettings(settings);
    }
    _clearCatalogDiag();
    _folio.showToast(toast);
    _folio.notify(mask);
  }

  Future<void> _patchActiveModel(String providerId, String modelId) async {
    for (final (k, v) in [
      ('active_provider_id', providerId),
      ('active_model_id', modelId),
    ]) {
      await _folio.applySettingMutation(
        EngineSettingMutation.textValue(k, v),
        quiet: true,
        notifyUi: false,
      );
    }
  }
}

/// Direct provider configuration, API key vault, verification, endpoint
/// resolution, and custom HTTP override controller.
class ProviderCatalogController extends _ProviderCatalogBase
    with _ProviderDiscoveryProbes {
  ProviderCatalogController(super.folio);

  Future<EngineProvider?> _runProviderCreate(
    Future<EngineProvider> Function() create, {
    required bool reloadSettings,
  }) => _folio.guardNullable(() async {
    final created = await create();
    if (_ses.disposed) return null;
    await _reloadProvidersAndNotify(
      L10nKey.toastProviderAdded,
      reloadSettings ? StoreMask.providerSettings : StoreMask.providerSync,
      reloadSettings: reloadSettings,
    );
    if (!_ses.disposed && created.hasCredentials) {
      unawaited(_maybeAutoFetchModels(created.id));
    }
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

  Future<bool> verifyAndSaveProviderConfig({
    required EngineProvider provider,
    required String baseUrl,
    required String defaultModel,
    String? apiKey,
  }) async {
    final ok = await verifyExistingProviderFlow(
      _folio,
      provider: provider,
      baseUrl: baseUrl,
      defaultModel: defaultModel,
      apiKey: apiKey,
      autoSelect: _autoSelectFetchedModelIfUnset,
    );
    if (ok) _autoFillCatalog(provider.id, defaultModel);
    return ok;
  }

  Future<bool> _mutateProviderApiKey(
    String providerId,
    Future<void> Function() op,
    L10nKey toast, {
    bool autoFetch = false,
  }) => _folio.guardBool(() async {
    await op();
    if (_ses.disposed) return;
    _cat.providerKeysRevision++;
    await _reloadProvidersAndNotify(
      toast,
      StoreMask.providerSettings,
      reloadSettings: true,
    );
    if (autoFetch && !_ses.disposed) {
      unawaited(_maybeAutoFetchModels(providerId));
    }
  });

  Future<bool> saveProviderApiKey(String providerId, String rawKey) async =>
      rawKey.trim().isEmpty
      ? false
      : _mutateProviderApiKey(
          providerId,
          () => _gw.setProviderApiKey(
            providerId: providerId,
            apiKey: rawKey.trim(),
          ),
          L10nKey.toastKeySaved,
          autoFetch: true,
        );

  Future<void> clearProviderApiKey(String providerId) => _mutateProviderApiKey(
    providerId,
    () => _gw.clearProviderApiKey(providerId),
    L10nKey.toastKeyRemoved,
  );

  Future<List<String>> loadProviderApiKeys(String providerId) =>
      _folio.runNonFatal(
        'load_provider_api_keys',
        () => _gw.getProviderApiKeys(providerId),
        const <String>[],
      );

  Future<bool> _editProviderApiKeys(
    String providerId,
    bool Function(List<String> keys) mutate,
  ) async {
    final existing = await _folio.guardNullable(
      () async => List.of(await _gw.getProviderApiKeys(providerId)),
    );
    if (existing == null || !mutate(existing)) return false;
    if (existing.isEmpty) {
      await clearProviderApiKey(providerId);
      return true;
    }
    return saveProviderApiKey(providerId, existing.join('\n'));
  }

  Future<bool> addProviderApiKey(String providerId, String rawInput) {
    final clean = rawInput.trim();
    if (clean.isEmpty) return Future<bool>.value(false);
    return _editProviderApiKeys(providerId, (keys) {
      for (final part in clean.split(_ProviderCatalogBase._kKeyDelimRe)) {
        if (part.isNotEmpty && !keys.contains(part)) keys.add(part);
      }
      return keys.isNotEmpty;
    });
  }

  Future<bool> removeProviderApiKeyAt(String providerId, int index) =>
      _editProviderApiKeys(providerId, (keys) {
        if (index < 0 || index >= keys.length) return false;
        keys.removeAt(index);
        return true;
      });

  Future<bool> promoteProviderApiKey(String providerId, int index) =>
      _editProviderApiKeys(providerId, (keys) {
        if (index <= 0 || index >= keys.length) return false;
        keys.insert(0, keys.removeAt(index));
        return true;
      });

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
    if (_ses.disposed) return;
    if (activate || _prefs.settings.activeProviderId == providerId) {
      await _patchActiveModel(
        providerId,
        updated.defaultModel.isNotEmpty
            ? updated.defaultModel
            : _prefs.settings.activeModelId,
      );
    }
    if (_ses.disposed) return;
    await _reloadProvidersAndNotify(
      L10nKey.toastSettingsSaved,
      StoreMask.providerSettings,
    );
    _autoFillCatalog(providerId, defaultModel);
  });

  void _recordAndFillModel(String providerId, String modelId) {
    unawaited(
      _folio.modelCatalogController.recordRecentModel(providerId, modelId),
    );
    _autoFillCatalog(providerId, modelId);
  }

  Future<bool> setActiveProviderAndModel(
    String providerId,
    String modelId, {
    bool forOpenChat = false,
  }) => _folio.guardOr(false, () async {
    final cleanModel = modelId.trim(), active = _ts.activeThread;
    if (forOpenChat && active == null) return false;
    Future<void> patchThread(String id) async {
      final updated = await _gw.updateThread(
        threadId: id,
        providerIdOverride: providerId,
        modelIdOverride: cleanModel,
      );
      if (!_ses.disposed) _ts.upsertThread(updated);
    }

    if (forOpenChat) {
      await patchThread(active!.id);
      if (_ses.disposed) return false;
      _ses.clearDiagnosticFor(active.id);
      _recordAndFillModel(providerId, cleanModel);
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
    if (_ses.disposed) return false;
    _recordAndFillModel(providerId, cleanModel);
    final a = _folio.activeAssistant;
    final hasOverride =
        active != null &&
        [
          active.providerIdOverride,
          active.modelIdOverride,
          a?.defaultProviderId,
          a?.defaultModelId,
        ].any((v) => v?.trim().isNotEmpty ?? false);
    if (hasOverride) await patchThread(active.id);
    if (_ses.disposed) return false;
    await _reloadProvidersAndNotify(
      L10nKey.toastSettingsSaved,
      StoreMask.providerSettings | (hasOverride ? StoreMask.thread : 0),
    );
    return true;
  });

  Future<void> deleteProvider(String providerId) => _folio.guardVoid(() async {
    await _gw.deleteProvider(providerId);
    if (_ses.disposed) return;
    await _folio.modelCatalogController.clearProviderModelCache(providerId);
    await _reloadProvidersAndNotify(
      L10nKey.toastProviderDeleted,
      StoreMask.provider | StoreMask.prefs,
      reloadSettings: true,
    );
  });
}
