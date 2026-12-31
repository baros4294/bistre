import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_base.dart';
import '../../shell/controller/folio_controller_models.dart';

const int _kMaxCustomHeaders = 32;
const int _kMaxCustomHeaderValueBytes = 4096;
const int _kMaxCustomBodyBytes = 64 * 1024;

const Set<String> _kReservedHeaders = <String>{
  'accept',
  'anthropic-beta',
  'anthropic-version',
  'api-key',
  'authorization',
  'connection',
  'content-length',
  'content-type',
  'cookie',
  'host',
  'keep-alive',
  'proxy-authorization',
  'te',
  'transfer-encoding',
  'upgrade',
  'x-api-key',
  'x-goog-api-key',
};

const Set<String?> _kConnectionDiagKeys = <String?>{
  null,
  'diag.provider.request_failed',
  'diag.network.unreachable',
  'diag.network.timeout',
};

final RegExp _kHeaderTokenRe = RegExp(r"^[A-Za-z0-9!#$%&'*+\-.^_`|~]+$");
final RegExp _kControlCharRe = RegExp(r'[\x00-\x1F\x7F]');
final RegExp _kZeroWidthRe = RegExp(r'[\u200B-\u200D\uFEFF]');

/// Returns true when [raw] is an `http://` or `https://` URL with a non-empty host.
bool isValidServerUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  final scheme = uri?.scheme.toLowerCase();
  return (scheme == 'http' || scheme == 'https') &&
      (uri?.host.isNotEmpty ?? false);
}

/// Formats `host[:port]` for plain-language connection diagnostics.
String displayServerHost(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return url.trim();
  return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
}

/// Moves keyboard focus to [index] inside [focusNodes] when in bounds.
void focusProviderField(List<FocusNode> focusNodes, int index) {
  if (index >= 0 && index < focusNodes.length) {
    focusNodes[index].requestFocus();
  }
}

/// Validates provider setup fields and returns the first failing `(index, message)`.
(int, String)? validateProviderSetupFields({
  required BistreLocalizationController l10n,
  String? name,
  required String baseUrl,
  int nameIndex = 0,
  int urlIndex = 1,
  bool requireName = false,
}) {
  if (requireName && (name == null || name.trim().isEmpty)) {
    return (nameIndex, l10n.t(L10nKey.providerSetupErrorName));
  }
  if (!isValidServerUrl(baseUrl)) {
    return (urlIndex, l10n.t(L10nKey.providerSetupErrorUrl));
  }
  return null;
}

/// Resolves a plain-language error banner message after provider verification or save fails.
String resolveProviderVerifyError(
  BistreLocalizationController l10n,
  String? diagnosticKey, {
  required bool verify,
  String? providerName,
  String? serverHost,
}) {
  if (verify &&
      providerName != null &&
      providerName.trim().isNotEmpty &&
      serverHost != null &&
      serverHost.trim().isNotEmpty &&
      _kConnectionDiagKeys.contains(diagnosticKey)) {
    return l10n.t(L10nKey.providerSetupErrorUnreachable, <String, Object?>{
      'provider': providerName.trim(),
      'host': l10n.isolateLtr(serverHost.trim()),
    });
  }
  return l10n.t(
    L10nKey.tryFromKey(diagnosticKey) ?? L10nKey.providerSetupErrorSave,
  );
}

/// Validates custom HTTP headers JSON before calling `saveProviderOverrides`.
String? validateProviderHeadersJson(
  String raw,
  BistreLocalizationController l10n,
) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(trimmed);
  } on FormatException {
    return l10n.t(L10nKey.providerHeadersInvalidJson);
  }
  if (decoded is! Map<String, Object?>) {
    return l10n.t(L10nKey.providerHeadersInvalidJson);
  }
  if (decoded.length > _kMaxCustomHeaders) {
    return l10n.t(L10nKey.diagProviderHeadersInvalid);
  }
  for (final entry in decoded.entries) {
    final value = entry.value;
    if (value is! String) return l10n.t(L10nKey.providerHeadersInvalidJson);
    if (!_isValidCustomHeader(entry.key, value)) {
      return l10n.t(L10nKey.diagProviderHeadersInvalid);
    }
  }
  return null;
}

bool _isValidCustomHeader(String rawKey, String rawValue) {
  final name = rawKey.trim().toLowerCase();
  if (name.isEmpty ||
      !_kHeaderTokenRe.hasMatch(name) ||
      _kReservedHeaders.contains(name)) {
    return false;
  }
  if (_kControlCharRe.hasMatch(rawValue)) return false;
  final clean = rawValue.replaceAll(_kZeroWidthRe, '').trim();
  if (clean.length > _kMaxCustomHeaderValueBytes) return false;
  for (final unit in clean.codeUnits) {
    if (unit < 0x20 || unit > 0x7E) return false;
  }
  return true;
}

/// Validates extra request body JSON before calling `saveProviderOverrides`.
String? validateProviderBodyJson(
  String raw,
  BistreLocalizationController l10n,
) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (utf8.encode(trimmed).length > _kMaxCustomBodyBytes) {
    return l10n.t(L10nKey.diagProviderBodyInvalid);
  }
  try {
    final decoded = jsonDecode(trimmed);
    return decoded is Map<String, Object?>
        ? null
        : l10n.t(L10nKey.diagProviderBodyInvalid);
  } on FormatException {
    return l10n.t(L10nKey.diagProviderBodyInvalid);
  }
}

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
    final (providers, settings) = await (
      ctrl.gateway.listProviders(),
      ctrl.gateway.loadSettings(),
    ).wait;
    ctrl.catalog.providers = providers;
    ctrl.replaceSettings(settings);
    await autoSelect(stagedId, models);
    final provider = providers.where((p) => p.id == stagedId).firstOrNull;
    if (provider != null && !(ctrl.activeProvider?.isReady ?? false)) {
      final dm = provider.defaultModel.trim();
      final nextModel = dm.isNotEmpty
          ? dm
          : (pickDefaultTextModel(models) ?? '');
      await ctrl.applySettingMutation(
        EngineSettingMutation.textValue('active_provider_id', stagedId),
        quiet: true,
        notifyUi: false,
      );
      await ctrl.applySettingMutation(
        EngineSettingMutation.textValue('active_model_id', nextModel),
        quiet: true,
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
      await ctrl.nonFatalVoid(
        'rollback_list_providers',
        () async => ctrl.catalog.providers = await ctrl.gateway.listProviders(),
      );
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
  final ok = await _runVerifiedFlow(
    ctrl,
    stage: () => ctrl.gateway
        .setProviderApiKey(providerId: providerId, apiKey: trimmed)
        .then((_) => providerId),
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
  final trimmedKey = apiKey?.trim();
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
        apiKey: trimmedKey != null && trimmedKey.isNotEmpty ? trimmedKey : null,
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

/// Updates an existing provider (typically keyless/local), verifies via
/// `fetchProviderModels`, and rolls back its config on failure.
Future<bool> verifyExistingProviderFlow(
  FolioControllerBase ctrl, {
  required EngineProvider provider,
  required String baseUrl,
  required String defaultModel,
  String? apiKey,
  required _AutoSelectFn autoSelect,
}) async {
  final cleanUrl = baseUrl.trim();
  if (cleanUrl.isEmpty) return false;
  final cleanModel = defaultModel.trim();
  final cleanKey = apiKey?.trim() ?? '';
  var stagedKey = false;
  final ok = await _runVerifiedFlow(
    ctrl,
    stage: () async {
      await ctrl.gateway.updateProvider(
        providerId: provider.id,
        baseUrl: cleanUrl,
        defaultModel: cleanModel,
        isEnabled: true,
      );
      if (cleanKey.isNotEmpty) {
        await ctrl.gateway.setProviderApiKey(
          providerId: provider.id,
          apiKey: cleanKey,
        );
        stagedKey = true;
      }
      return provider.id;
    },
    undo: (id) async {
      if (stagedKey && !provider.hasApiKey) {
        await ctrl.gateway.clearProviderApiKey(id);
      }
      await ctrl.gateway.updateProvider(
        providerId: id,
        baseUrl: provider.baseUrl,
        defaultModel: provider.defaultModel,
        isEnabled: provider.isEnabled,
      );
    },
    rollbackTag: 'rollback_provider_config',
    toastKey: L10nKey.toastSettingsSaved,
    autoSelect: autoSelect,
  );
  if (ok && stagedKey) ctrl.catalog.providerKeysRevision++;
  return ok;
}
