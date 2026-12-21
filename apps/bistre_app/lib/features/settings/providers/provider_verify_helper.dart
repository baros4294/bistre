import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/folio_controller_models.dart';

typedef _AutoSelectFn = Future<void> Function(
  String,
  List<EngineProviderModel>,
);

/// Shared live-verification + rollback helpers for onboarding credentials in [FolioCatalogMixin].
Future<bool> _runVerifiedFlow(
  FolioControllerBase ctrl, {
  required Future<String> Function() stage,
  required Future<void> Function(String id) undo,
  required String rollbackTag,
  required L10nKey toastKey,
  required _AutoSelectFn autoSelect,
}) async {
  String? stagedId;
  try {
    stagedId = await stage();
    final models = await ctrl.gateway.fetchProviderModels(stagedId);
    if (ctrl.session.disposed) return false;
    ctrl.catalog.modelsByProvider[stagedId] = models;
    unawaited(ctrl.saveCachedModels(stagedId, models));
    ctrl.catalog.providers = await ctrl.gateway.listProviders();
    ctrl.replaceSettings(await ctrl.gateway.loadSettings());
    await autoSelect(stagedId, models);
    final provider = ctrl.catalog.providers
        .where((p) => p.id == stagedId)
        .firstOrNull;
    final active = ctrl.activeProvider;
    if (provider != null && (active == null || !active.isReady)) {
      final model = provider.defaultModel.trim().isNotEmpty
          ? provider.defaultModel.trim()
          : (pickDefaultTextModel(models) ?? '');
      await ctrl.applySettingsPatch(
        (s) => s.copyWith(activeProviderId: stagedId, activeModelId: model),
        showSavedToast: false,
        notifyUi: false,
      );
    }
    ctrl.session.lastDiagnosticKey = null;
    ctrl.showToast(toastKey);
    ctrl.notify(StoreMask.providerSettings);
    return true;
  } catch (e) {
    if (stagedId case final id?) {
      await ctrl.nonFatalVoid(rollbackTag, () => undo(id));
      await ctrl.nonFatalVoid('rollback_list_providers', () async {
        ctrl.catalog.providers = await ctrl.gateway.listProviders();
      });
    }
    ctrl.fail(e);
    return false;
  }
}

/// Persists [rawKey], verifies via `fetchProviderModels`, and rolls back on failure.
Future<bool> verifyProviderApiKeyFlow(
  FolioControllerBase ctrl,
  String providerId,
  String rawKey,
  _AutoSelectFn autoSelect,
) async {
  final trimmed = rawKey.trim();
  if (trimmed.isEmpty) return false;
  await ctrl.catalog.pendingDeletes.commitApiKeyNow(ctrl, providerId);
  final ok = await _runVerifiedFlow(
    ctrl,
    stage: () async {
      await ctrl.gateway.setProviderApiKey(
        providerId: providerId,
        apiKey: trimmed,
      );
      return providerId;
    },
    undo: ctrl.gateway.clearProviderApiKey,
    rollbackTag: 'rollback_api_key',
    toastKey: L10nKey.toastKeySaved,
    autoSelect: autoSelect,
  );
  if (ok) ctrl.catalog.providerKeysRevision++;
  return ok;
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
  required _AutoSelectFn autoSelect,
}) async {
  if (name.trim().isEmpty || baseUrl.trim().isEmpty) return null;
  EngineProvider? created;
  final ok = await _runVerifiedFlow(
    ctrl,
    stage: () async {
      created = await ctrl.gateway.createProvider(
        name: name.trim(),
        dialect: dialect,
        baseUrl: baseUrl.trim(),
        defaultModel: defaultModel.trim(),
        iconSlug: iconSlug.trim(),
        customIconPath: '',
        apiKey: apiKey != null && apiKey.trim().isNotEmpty
            ? apiKey.trim()
            : null,
      );
      return created!.id;
    },
    undo: ctrl.gateway.deleteProvider,
    rollbackTag: 'rollback_provider',
    toastKey: L10nKey.toastProviderAdded,
    autoSelect: autoSelect,
  );
  return !ok || created == null
      ? null
      : ctrl.catalog.providers.where((p) => p.id == created!.id).firstOrNull ??
            created;
}

/// Consumes a one-shot Settings provider deep-link request and returns the matched provider.
EngineProvider? consumePendingProviderSelection(
  FolioControllerBase ctrl,
  List<EngineProvider> providers,
) {
  final requestedId = ctrl.prefs.pendingSettingsProviderId;
  if (requestedId == null) return null;
  ctrl.prefs.pendingSettingsProviderId = null;
  return providers.where((p) => p.id == requestedId).firstOrNull;
}
