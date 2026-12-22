import 'dart:convert';

import '../platform/vault_key_host.dart';
import 'api.dart' as frb;
import 'engine_records.dart';

/// Runtime vault unlock and confirmed archive/reset gateway surface.
abstract interface class EngineVaultGateway {
  Future<String> unlockVault({String? keyBase64});
  Future<String> resetVault({required bool confirm, String? keyBase64});
}

/// Mixin implementing `unlock_vault`, `reset_vault`, and vault-keyed runtime init.
mixin FrbVaultRpcMixin implements EngineVaultGateway {
  Future<EngineHealth> initRuntimeWithVaultKey(String dataDir) async {
    final keyResult = await obtainAndroidVaultKey();
    final key = keyResult is AndroidVaultKeyReady ? keyResult.bytes : null;
    try {
      final health = EngineHealth.fromJson(
        jsonDecode(await frb.initRuntime(dataDir: dataDir, vaultKey: key))
            as Map<String, Object?>,
      );
      return keyResult is AndroidVaultKeyFailure
          ? health.copyWithVault(vaultDetail: keyResult.diagnosticDetail)
          : health;
    } finally {
      wipeVaultKeyBytes(key);
    }
  }

  Future<String> _vaultRpc(String method, List<Object?> params) async =>
      jsonDecode(
            await frb.rpcCall(method: method, paramsJson: jsonEncode(params)),
          )!
          as String;

  @override
  Future<String> unlockVault({String? keyBase64}) async => _vaultRpc(
    'unlock_vault',
    [keyBase64 ?? await _resolveAndroidVaultKeyBase64()],
  );

  @override
  Future<String> resetVault({required bool confirm, String? keyBase64}) async =>
      _vaultRpc('reset_vault', [
        confirm,
        keyBase64 ?? await _resolveAndroidVaultKeyBase64(),
      ]);

  Future<String?> _resolveAndroidVaultKeyBase64() async {
    final result = await obtainAndroidVaultKey();
    return switch (result) {
      AndroidVaultKeyNotApplicable() => null,
      AndroidVaultKeyReady(:final bytes) => () {
        try {
          return base64Encode(bytes);
        } finally {
          wipeVaultKeyBytes(bytes);
        }
      }(),
      AndroidVaultKeyFailure(:final code, :final permanent, :final message) =>
        throw StateError(
          'Android vault key unavailable ($code, permanent=$permanent): '
          '${message ?? 'no detail'}',
        ),
    };
  }
}
