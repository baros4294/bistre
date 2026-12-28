import 'dart:convert';
import 'dart:typed_data';

/// Typed outcome of requesting the Android Keystore-wrapped vault data key.
sealed class AndroidVaultKeyResult {
  const AndroidVaultKeyResult();
}

final class AndroidVaultKeyNotApplicable extends AndroidVaultKeyResult {
  const AndroidVaultKeyNotApplicable();
}

final class AndroidVaultKeyDeferred extends AndroidVaultKeyResult {
  const AndroidVaultKeyDeferred();
}

final class AndroidVaultKeyReady extends AndroidVaultKeyResult {
  const AndroidVaultKeyReady(this.bytes);
  final Uint8List bytes;
}

final class AndroidVaultKeyFailure extends AndroidVaultKeyResult {
  const AndroidVaultKeyFailure({
    required this.code,
    required this.permanent,
    this.message,
  });

  final String code;
  final bool permanent;
  final String? message;

  String get diagnosticDetail {
    final kind = permanent ? 'permanent' : 'transient';
    final msg = message?.trim() ?? '';
    return msg.isEmpty ? '$code ($kind)' : '$code ($kind): $msg';
  }
}

/// Best-effort in-place zeroing of a Dart vault-key buffer (read-only platform views are skipped).
void wipeVaultKeyBytes(Uint8List? bytes) {
  if (bytes == null || bytes.isEmpty) return;
  try {
    bytes.fillRange(0, bytes.length, 0);
  } on UnsupportedError {
    return;
  }
}

/// Entrypoint-wired Android vault key and TLS verifier hooks.
///
/// Desktop entrypoints leave these unset so `vault_key_host.dart` is never
/// pulled into desktop AOT snapshots. Android entrypoints register the live
/// Android Keystore and JNI TLS hooks at startup.
class VaultKeyHooks {
  VaultKeyHooks._();

  static AndroidVaultKeyResult? Function()? _takePrewarmed;
  static Future<AndroidVaultKeyResult> Function()? _obtainKey;
  static Future<void> Function()? _ensureTlsVerifier;
  static bool _deferredVaultPending = false;
  static Future<void>? _deferredUnlockInFlight;

  static void register({
    required AndroidVaultKeyResult? Function() takePrewarmed,
    required Future<AndroidVaultKeyResult> Function() obtainKey,
    required Future<void> Function() ensureTlsVerifier,
  }) {
    _takePrewarmed = takePrewarmed;
    _obtainKey = obtainKey;
    _ensureTlsVerifier = ensureTlsVerifier;
  }

  static bool get isDeferredVaultPending => _deferredVaultPending;

  static void markDeferredVaultPending(bool pending) {
    _deferredVaultPending = pending;
  }

  static AndroidVaultKeyResult? takePrewarmed() => _takePrewarmed?.call();

  static Future<AndroidVaultKeyResult> obtainKey() =>
      _obtainKey?.call() ??
      Future<AndroidVaultKeyResult>.value(const AndroidVaultKeyNotApplicable());

  static Future<void> ensureVaultUnlockedIfDeferred(
    Future<void> Function(String keyBase64) unlockVault,
  ) {
    if (!_deferredVaultPending) return Future<void>.value();
    final inFlight = _deferredUnlockInFlight;
    if (inFlight != null) return inFlight;
    final future = () async {
      try {
        switch (await obtainKey()) {
          case AndroidVaultKeyNotApplicable() || AndroidVaultKeyDeferred():
            _deferredVaultPending = false;
          case AndroidVaultKeyReady(:final bytes):
            final b64 = () {
              try {
                return base64Encode(bytes);
              } finally {
                wipeVaultKeyBytes(bytes);
              }
            }();
            await unlockVault(b64);
            _deferredVaultPending = false;
          case AndroidVaultKeyFailure(:final diagnosticDetail):
            throw StateError(
              'Android vault key unavailable: $diagnosticDetail',
            );
        }
      } finally {
        _deferredUnlockInFlight = null;
      }
    }();
    _deferredUnlockInFlight = future;
    return future;
  }

  static Future<void> ensureTlsVerifierInitialized() =>
      _ensureTlsVerifier?.call() ?? Future<void>.value();
}
