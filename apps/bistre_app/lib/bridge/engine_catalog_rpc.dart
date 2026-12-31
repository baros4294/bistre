import 'dart:convert';
import 'dart:typed_data';

import '../platform/vault_key_contract.dart';
import 'api.dart' as frb;
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_render_projection.dart';
import 'engine_settings_projection.dart';
import 'engine_usage.dart';
import 'record_bin.dart';

export 'engine_settings_projection.dart';

/// Shared binary RPC dispatch helper for `FrbBistreEngineGateway` and its domain mixins.
Future<T> frbRpcBin<T>(
  String method,
  T Function(Uint8List) decode, [
  List<Object?> params = const [],
]) async {
  if (kNetworkRpcMethods.contains(method)) {
    await VaultKeyHooks.ensureTlsVerifierInitialized();
  }
  if (kVaultWriteRpcMethods.contains(method)) {
    await ensureDeferredAndroidVaultUnlocked();
  }
  return decode(
    await frb.rpcCallBin(
      method: method,
      paramsJson: params.isEmpty ? 'null' : jsonEncode(params),
    ),
  );
}

Future<String?> frbRpcOptStr(String m, [List<Object?> p = const []]) async =>
    (await frbRpcJson(m, p)) as String?;

Future<List<String>> frbRpcStrList(
  String m, [
  List<Object?> p = const [],
]) async => ((await frbRpcJson(m, p))! as List<Object?>).cast<String>();

String frbNormalizeMode(String raw) => raw == 'plan' ? 'plan' : 'act';

Map<String, Object?> frbWithClearables(
  Map<String, Object?> m,
  List<(String, bool, Object?)> xs,
) {
  for (final (k, c, v) in xs) {
    if (c || v != null) m[k] = c ? null : v;
  }
  return m;
}

/// Narrow model-catalog gateway implemented by [EngineCatalogGateway].
abstract interface class EngineModelCatalogGateway {
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  );
  Future<Map<String, EngineModelCatalogInfo>> resolveProviderModelCatalog(
    String providerId,
    List<String> modelIds,
  );
  Future<List<EngineProviderModel>> fetchProviderModels(String providerId);
  Future<DefaultModelsConfig> getDefaultModels();
}

/// Mixin implementing model-catalog RPCs on [FrbBistreEngineGateway].
mixin FrbModelCatalogRpcMixin {
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) => frbRpcBin('lookup_model_catalog_info', decodeOptModelCatalogInfoBin, [
    providerId,
    modelId,
  ]);

  Future<Map<String, EngineModelCatalogInfo>> resolveProviderModelCatalog(
    String providerId,
    List<String> modelIds,
  ) => frbRpcBin('resolve_provider_model_catalog', decodeModelCatalogMapBin, [
    providerId,
    modelIds,
  ]);

  Future<List<EngineProviderModel>> fetchProviderModels(String providerId) =>
      frbRpcBin('fetch_provider_models', decodeProviderModelsBin, [providerId]);

  Future<DefaultModelsConfig> getDefaultModels() =>
      frbRpcBin('get_default_models', decodeDefaultModelsBin);

  Future<EngineSettingsProjection> getSettingsProjection() async =>
      EngineSettingsProjection.fromBin(
        await frb.rpcCallBin(
          method: 'get_settings_projection',
          paramsJson: 'null',
        ),
      );

  Future<EngineSettingMutationResult> applySettingMutation(
    EngineSettingMutation mutation,
  ) async => EngineSettingMutationResult.fromBin(
    await frb.rpcCallBin(
      method: 'apply_setting_mutation',
      paramsJson: jsonEncode([mutation.toWireMap()]),
    ),
  );

  Future<EngineRenderProjection> getThreadRenderProjection(
    EngineRenderProjectionRequest request,
  ) async => EngineRenderProjection.fromBin(
    await frb.rpcCallBin(
      method: 'get_thread_render_projection',
      paramsJson: jsonEncode([request.toWireMap()]),
    ),
  );

  Future<EngineUnfoldBranchResult> unfoldBranch(
    EngineUnfoldBranchRequest request,
  ) async => EngineUnfoldBranchResult.fromBin(
    await frb.rpcCallBin(
      method: 'unfold_branch',
      paramsJson: jsonEncode([request.toWireMap()]),
    ),
  );

  Future<List<WalletUsageBucket>> walletUsageByPurpose({
    required int sinceUnixMs,
  }) async {
    final raw = await frbRpcJson('wallet_usage_by_purpose', [sinceUnixMs]);
    if (raw is! List<Object?>) {
      throw const FormatException('wallet_usage_by_purpose: expected list');
    }
    return decodeWalletUsageBuckets(raw);
  }

  Future<WalletSpendBreakdown> walletSpendBreakdown({
    required int sinceUnixMs,
  }) async {
    final raw = await frbRpcJson('wallet_spend_breakdown', [sinceUnixMs]);
    if (raw is! Map<String, Object?>) {
      throw const FormatException('wallet_spend_breakdown: expected map');
    }
    return WalletSpendBreakdown.fromWireMap(raw);
  }

  Future<String> exportWalletLedger({
    required int sinceUnixMs,
    required String format,
  }) => frbRpcStr('export_wallet_ledger', [sinceUnixMs, format]);
}
