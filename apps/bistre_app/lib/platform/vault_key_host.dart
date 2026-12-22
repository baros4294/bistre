import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Typed outcome of requesting the Android Keystore-wrapped vault data key.
sealed class AndroidVaultKeyResult {
  const AndroidVaultKeyResult();
}

final class AndroidVaultKeyNotApplicable extends AndroidVaultKeyResult {
  const AndroidVaultKeyNotApplicable();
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

/// Android only: unwraps the secret vault data key via Android Keystore (`VaultKeyStore.kt`, ADR-0010).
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
    if (bytes != null && bytes.isNotEmpty) return AndroidVaultKeyReady(bytes);
    return const AndroidVaultKeyFailure(
      code: 'vault_key_empty',
      permanent: false,
      message: 'Android Keystore returned an empty vault key',
    );
  } on PlatformException catch (e) {
    final permanent =
        (e.details is Map && (e.details as Map)['permanent'] == true) ||
        e.code == 'vault_key_permanently_invalidated';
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

/// Best-effort in-place zeroing of a Dart vault-key buffer (read-only platform views are skipped).
void wipeVaultKeyBytes(Uint8List? bytes) {
  if (bytes == null || bytes.isEmpty) return;
  try {
    bytes.fillRange(0, bytes.length, 0);
  } on UnsupportedError {
    return;
  }
}
