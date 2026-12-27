import 'dart:convert';
import 'dart:typed_data';

import '../platform/vault_key_host.dart';
import 'api.dart' as frb;
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_render_projection.dart';
import 'engine_settings_projection.dart';
import 'record_bin.dart';

export 'engine_settings_projection.dart';

/// Shared binary RPC dispatch helper for `FrbBistreEngineGateway` and its domain mixins.
Future<T> frbRpcBin<T>(
  String method,
  T Function(Uint8List) decode, [
  List<Object?> params = const [],
]) async {
  if (kNetworkRpcMethods.contains(method)) {
    await ensureAndroidTlsVerifierInitialized();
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
  Future<Object?> _catalogRpc(String method, List<Object?> params) async =>
      jsonDecode(
        await frb.rpcCall(method: method, paramsJson: jsonEncode(params)),
      );

  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) async => switch (await _catalogRpc('lookup_model_catalog_info', [
    providerId,
    modelId,
  ])) {
    final Map<String, Object?> v => EngineModelCatalogInfo.fromJson(v),
    _ => null,
  };

  Future<Map<String, EngineModelCatalogInfo>> resolveProviderModelCatalog(
    String providerId,
    List<String> modelIds,
  ) async {
    final raw = await _catalogRpc('resolve_provider_model_catalog', [
      providerId,
      modelIds,
    ]);
    if (raw is! Map<Object?, Object?>) return const {};
    return <String, EngineModelCatalogInfo>{
      for (final e in raw.entries)
        if (e.key is String && e.value is Map<Object?, Object?>)
          e.key! as String: EngineModelCatalogInfo.fromJson(
            (e.value! as Map<Object?, Object?>).cast<String, Object?>(),
          ),
    };
  }

  Future<List<EngineProviderModel>> fetchProviderModels(
    String providerId,
  ) async => [
    for (final item
        in (await _catalogRpc('fetch_provider_models', [providerId]))!
            as List<Object?>)
      EngineProviderModel.fromJson(item! as Map<String, Object?>),
  ];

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
      paramsJson: jsonEncode([mutation.toJson()]),
    ),
  );

  Future<EngineRenderProjection> getThreadRenderProjection(
    EngineRenderProjectionRequest request,
  ) async => EngineRenderProjection.fromBin(
    await frb.rpcCallBin(
      method: 'get_thread_render_projection',
      paramsJson: jsonEncode([request.toJson()]),
    ),
  );

  Future<EngineUnfoldBranchResult> unfoldBranch(
    EngineUnfoldBranchRequest request,
  ) async => EngineUnfoldBranchResult.fromBin(
    await frb.rpcCallBin(
      method: 'unfold_branch',
      paramsJson: jsonEncode([request.toJson()]),
    ),
  );
}
