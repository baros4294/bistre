import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Typed outcome of requesting the Android Keystore-wrapped vault data key.
sealed class AndroidVaultKeyResult {
  const AndroidVaultKeyResult();
}

/// Returned on non-Android platforms (Windows uses DPAPI, Linux resolves its key in Rust).
final class AndroidVaultKeyNotApplicable extends AndroidVaultKeyResult {
  const AndroidVaultKeyNotApplicable();
}

/// Keystore unwrapped the 32-byte vault key successfully.
final class AndroidVaultKeyReady extends AndroidVaultKeyResult {
  const AndroidVaultKeyReady(this.bytes);

  final Uint8List bytes;
}

/// Keystore failed to provide the vault key; preserves the typed Kotlin error code and
/// permanence flag so callers can distinguish transient lockouts from permanent invalidation.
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
    final msg = message?.trim();
    if (msg == null || msg.isEmpty) {
      return '$code ($kind)';
    }
    return '$code ($kind): $msg';
  }
}

/// Android only: returns the secret vault's data key, unwrapped by the Android Keystore in
/// `VaultKeyStore.kt` (ADR-0010). The Rust core seals every vault entry with it; Dart only
/// carries the opaque bytes into `initRuntime` / `unlockVault` and wipes mutable copies right after.
///
/// Returns [AndroidVaultKeyNotApplicable] on non-Android platforms and [AndroidVaultKeyFailure]
/// with the typed `PlatformException` code and permanence flag when Keystore unwrap fails.
Future<AndroidVaultKeyResult> obtainAndroidVaultKey({
  @visibleForTesting bool? isAndroidOverride,
  @visibleForTesting MethodChannel? channelOverride,
}) async {
  if (!(isAndroidOverride ?? Platform.isAndroid)) {
    return const AndroidVaultKeyNotApplicable();
  }
  final channel =
      channelOverride ?? const MethodChannel('dev.bistre.app/vault_key');
  try {
    final bytes = await channel.invokeMethod<Uint8List>('obtainDataKey');
    if (bytes == null || bytes.isEmpty) {
      return const AndroidVaultKeyFailure(
        code: 'vault_key_empty',
        permanent: false,
        message: 'Android Keystore returned an empty vault key',
      );
    }
    return AndroidVaultKeyReady(bytes);
  } on PlatformException catch (e) {
    final details = e.details;
    final permanentFlag = details is Map && details['permanent'] == true;
    final permanent =
        permanentFlag || e.code == 'vault_key_permanently_invalidated';
    debugPrint(
      '[bistre] vault key unavailable: ${e.code} (permanent=$permanent) ${e.message}',
    );
    return AndroidVaultKeyFailure(
      code: e.code,
      permanent: permanent,
      message: e.message,
    );
  } on MissingPluginException catch (e) {
    debugPrint('[bistre] vault key channel missing: ${e.message}');
    return AndroidVaultKeyFailure(
      code: 'vault_key_channel_missing',
      permanent: false,
      message: e.message,
    );
  }
}

/// Best-effort in-place zeroing of a Dart vault-key buffer.
///
/// Flutter's platform-channel reply buffers are wrapped as unmodifiable `ByteData` views
/// (`_wrapUnmodifiableByteData`), so `ReadBuffer.getUint8List` yields an unmodifiable
/// `Uint8List` view that cannot be written in Dart (the Kotlin side zeroes its own copy after
/// encoding, and Rust keeps a zeroizing copy). Mutable buffers (such as tests) are zeroed.
void wipeVaultKeyBytes(Uint8List? bytes) {
  if (bytes == null || bytes.isEmpty) return;
  try {
    bytes.fillRange(0, bytes.length, 0);
  } on UnsupportedError {
    // Platform-channel reply views are read-only by Flutter engine design.
    return;
  }
}
