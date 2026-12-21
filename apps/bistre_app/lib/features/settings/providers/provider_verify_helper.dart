import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/folio_provider_configs.dart';

/// Shared live-verification + rollback helpers for onboarding credentials in [FolioCatalogMixin].
Future<void> _finalizeVerified(
  FolioControllerBase ctrl,
  String providerId,
  List<EngineProviderModel> models,
  L10nKey toastKey,
  Future<void> Function(String, List<EngineProviderModel>) autoSelect,
) async {
  ctrl.catalog.modelsByProvider[providerId] = models;
  unawaited(ctrl.saveCachedModels(providerId, models));
  ctrl.catalog.providers = await ctrl.gateway.listProviders();
  ctrl.replaceSettings(await ctrl.gateway.loadSettings());
  await autoSelect(providerId, models);
  final provider = ctrl.catalog.providers
      .where((p) => p.id == providerId)
      .firstOrNull;
  final active = ctrl.activeProvider;
  if (provider != null && (active == null || !active.isReady)) {
    final model = provider.defaultModel.trim().isNotEmpty
        ? provider.defaultModel.trim()
        : (pickDefaultTextModel(models) ?? '');
    await ctrl.applySettingsPatch(
      (s) => s.copyWith(activeProviderId: providerId, activeModelId: model),
      showSavedToast: false,
      notifyUi: false,
    );
  }
  ctrl.session.lastDiagnosticKey = null;
  ctrl.showToast(toastKey);
  ctrl.notify(StoreMask.providerSettings);
}

Future<void> _rollbackProviders(
  FolioControllerBase ctrl,
  String tag,
  Future<void> Function() undo,
) async {
  try {
    await undo();
  } catch (err) {
    ctrl.noteNonFatal(tag, err);
  }
  try {
    ctrl.catalog.providers = await ctrl.gateway.listProviders();
  } catch (err) {
    ctrl.noteNonFatal('rollback_list_providers', err);
  }
}

/// Persists [rawKey], verifies via `fetchProviderModels`, and rolls back on failure.
Future<bool> verifyProviderApiKeyFlow(
  FolioControllerBase ctrl,
  String providerId,
  String rawKey,
  Future<void> Function(String, List<EngineProviderModel>) autoSelect,
) async {
  final trimmed = rawKey.trim();
  if (trimmed.isEmpty) return false;
  var stored = false;
  try {
    await ctrl.gateway.setProviderApiKey(
      providerId: providerId,
      apiKey: trimmed,
    );
    stored = true;
    final models = await ctrl.gateway.fetchProviderModels(providerId);
    if (ctrl.session.disposed) return false;
    await _finalizeVerified(
      ctrl,
      providerId,
      models,
      L10nKey.toastKeySaved,
      autoSelect,
    );
    return true;
  } catch (e) {
    if (stored) {
      await _rollbackProviders(
        ctrl,
        'rollback_api_key',
        () => ctrl.gateway.clearProviderApiKey(providerId),
      );
    }
    ctrl.fail(e);
    return false;
  }
}

/// Creates a local/custom provider, verifies via `fetchProviderModels`, and deletes it on failure.
Future<EngineProvider?> verifyCustomProviderFlow(
  FolioControllerBase ctrl, {
  required String name,
  required String dialect,
  required String baseUrl,
  required String defaultModel,
  required String iconSlug,
  String? apiKey,
  required Future<void> Function(String, List<EngineProviderModel>) autoSelect,
}) async {
  if (name.trim().isEmpty || baseUrl.trim().isEmpty) return null;
  EngineProvider? created;
  try {
    created = await ctrl.gateway.createProvider(
      name: name.trim(),
      dialect: dialect,
      baseUrl: baseUrl.trim(),
      defaultModel: defaultModel.trim(),
      iconSlug: iconSlug.trim(),
      customIconPath: '',
      apiKey: apiKey != null && apiKey.trim().isNotEmpty ? apiKey.trim() : null,
    );
    final models = await ctrl.gateway.fetchProviderModels(created.id);
    if (ctrl.session.disposed) return null;
    await _finalizeVerified(
      ctrl,
      created.id,
      models,
      L10nKey.toastProviderAdded,
      autoSelect,
    );
    final id = created.id;
    return ctrl.catalog.providers.where((p) => p.id == id).firstOrNull ??
        created;
  } catch (e) {
    if (created case final c?) {
      await _rollbackProviders(
        ctrl,
        'rollback_provider',
        () => ctrl.gateway.deleteProvider(c.id),
      );
    }
    ctrl.fail(e);
    return null;
  }
}
