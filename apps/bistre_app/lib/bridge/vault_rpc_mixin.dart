import 'dart:convert';
import 'dart:typed_data';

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
      final raw = jsonDecode(
        await frb.initRuntime(dataDir: dataDir, vaultKey: key),
      ) as Map<String, Object?>;
      if (keyResult is AndroidVaultKeyFailure) {
        raw['vault_detail'] = keyResult.diagnosticDetail;
      }
      return EngineHealth.fromJson(raw);
    } finally {
      wipeVaultKeyBytes(key);
    }
  }

  @override
  Future<String> unlockVault({String? keyBase64}) async =>
      (await frbRpcRaw('unlock_vault', [
            keyBase64 ?? await _resolveAndroidVaultKeyBase64(),
          ]))!
          as String;

  @override
  Future<String> resetVault({required bool confirm, String? keyBase64}) async =>
      (await frbRpcRaw('reset_vault', [
            confirm,
            keyBase64 ?? await _resolveAndroidVaultKeyBase64(),
          ]))!
          as String;

  Future<String?> _resolveAndroidVaultKeyBase64() async =>
      switch (await obtainAndroidVaultKey()) {
        AndroidVaultKeyNotApplicable() => null,
        AndroidVaultKeyReady(:final bytes) => _encodeAndWipe(bytes),
        AndroidVaultKeyFailure(:final diagnosticDetail) => throw StateError(
          'Android vault key unavailable: $diagnosticDetail',
        ),
      };

  String _encodeAndWipe(Uint8List bytes) {
    try {
      return base64Encode(bytes);
    } finally {
      wipeVaultKeyBytes(bytes);
    }
  }
}
