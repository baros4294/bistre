import 'dart:convert';
import 'dart:typed_data';

import '../platform/vault_key_contract.dart';
import 'api.dart' as frb;
import 'engine_catalog_rpc.dart';
import 'engine_records.dart';
import 'record_bin.dart';

/// Runtime vault unlock and confirmed archive/reset gateway surface.
abstract interface class EngineVaultGateway {
  Future<String> unlockVault({String? keyBase64});
  Future<String> resetVault({required bool confirm, String? keyBase64});
}

/// Mixin implementing `unlock_vault`, `reset_vault`, and vault-keyed runtime init.
mixin FrbVaultRpcMixin implements EngineVaultGateway {
  Future<EngineHealth> initRuntimeWithVaultKey(
    String dataDir, {
    Future<AndroidVaultKeyResult>? preloadedKey,
  }) async {
    final keyResult = await (preloadedKey ?? VaultKeyHooks.obtainKey());
    VaultKeyHooks.markDeferredVaultPending(
      keyResult is AndroidVaultKeyDeferred,
    );
    final key = keyResult is AndroidVaultKeyReady ? keyResult.bytes : null;
    try {
      await frb.initRuntime(dataDir: dataDir, vaultKey: key);
      final health = await frbRpcBin('health', decodeHealthBin);
      if (keyResult is AndroidVaultKeyFailure) {
        return EngineHealth(
          coreVersion: health.coreVersion,
          schemaVersion: health.schemaVersion,
          walModeActive: health.walModeActive,
          threadCount: health.threadCount,
          nodeCount: health.nodeCount,
          activeRuns: health.activeRuns,
          statusKey: health.statusKey,
          vaultState: health.vaultState,
          vaultDetail: keyResult.diagnosticDetail,
        );
      }
      return health;
    } finally {
      wipeVaultKeyBytes(key);
    }
  }

  @override
  Future<String> unlockVault({String? keyBase64}) async => frbRpcStr(
    'unlock_vault',
    [keyBase64 ?? await _resolveAndroidVaultKeyBase64()],
  );

  @override
  Future<String> resetVault({required bool confirm, String? keyBase64}) async =>
      frbRpcStr('reset_vault', [
        confirm,
        keyBase64 ?? await _resolveAndroidVaultKeyBase64(),
      ]);

  Future<String?> _resolveAndroidVaultKeyBase64() async =>
      switch (await VaultKeyHooks.obtainKey()) {
        AndroidVaultKeyNotApplicable() || AndroidVaultKeyDeferred() => null,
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
