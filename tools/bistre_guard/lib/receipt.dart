import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'ledger.dart' show verificationDir;
import 'policy_lock.dart';
import 'sha256.dart';

/// Location of the HMAC-signed tree-SHA verification receipt (gitignored).
const String receiptRelPath = '$verificationDir/receipt.json';

/// Machine-local HMAC key stored inside `.git/` (outside the working tree).
const String _receiptKeyGitPath = '.git/bistre-receipt.key';

/// Computes the current Git HEAD commit SHA and HEAD tree SHA.
({String headSha, String treeSha})? readGitHeadTree(Directory repoRoot) {
  final headRes = Process.runSync('git', const <String>[
    'rev-parse',
    'HEAD',
  ], workingDirectory: repoRoot.path);
  final treeRes = Process.runSync('git', const <String>[
    'rev-parse',
    'HEAD^{tree}',
  ], workingDirectory: repoRoot.path);
  if (headRes.exitCode != 0 || treeRes.exitCode != 0) return null;
  return (
    headSha: (headRes.stdout as String).trim(),
    treeSha: (treeRes.stdout as String).trim(),
  );
}

bool isWorkingTreeClean(Directory repoRoot) {
  final res = Process.runSync('git', const <String>[
    'status',
    '--porcelain',
  ], workingDirectory: repoRoot.path);
  return res.exitCode == 0 && (res.stdout as String).trim().isEmpty;
}

Uint8List _loadOrCreateReceiptKey(Directory repoRoot) {
  final keyFile = File('${repoRoot.path}/$_receiptKeyGitPath');
  if (keyFile.existsSync()) {
    final existing = keyFile.readAsBytesSync();
    if (existing.length >= 32) return existing;
  }
  final rng = Random.secure();
  final key = Uint8List.fromList(
    List<int>.generate(32, (_) => rng.nextInt(256)),
  );
  keyFile.parent.createSync(recursive: true);
  keyFile.writeAsBytesSync(key, flush: true);
  return key;
}

String _receiptSigningPayload({
  required String treeSha,
  required String headSha,
  required String policyLockSha256,
  required bool ffiTested,
  required String timestampUtc,
}) => '$treeSha|$headSha|$policyLockSha256|$ffiTested|$timestampUtc';

/// Writes an HMAC-SHA256 signed verification receipt bound to the exact Git tree SHA and
/// `.guard/policy.lock.json` SHA-256.
Map<String, Object?> writeVerificationReceipt(
  Directory repoRoot, {
  required String treeSha,
  required String headSha,
  required bool ffiTested,
}) {
  final lockFile = File('${repoRoot.path}/$policyLockRelPath');
  final policySha = lockFile.existsSync()
      ? sha256Hex(lockFile.readAsBytesSync())
      : '';
  final timestampUtc = DateTime.now().toUtc().toIso8601String();
  final key = _loadOrCreateReceiptKey(repoRoot);
  final payload = _receiptSigningPayload(
    treeSha: treeSha,
    headSha: headSha,
    policyLockSha256: policySha,
    ffiTested: ffiTested,
    timestampUtc: timestampUtc,
  );
  final hmac = hmacSha256Hex(key, utf8.encode(payload));

  final receipt = <String, Object?>{
    'schema_version': 1,
    'tree_sha': treeSha,
    'head_sha': headSha,
    'policy_lock_sha256': policySha,
    'ffi_tested': ffiTested,
    'timestamp_utc': timestampUtc,
    'hmac_sha256': hmac,
  };
  final file = File('${repoRoot.path}/$receiptRelPath')
    ..parent.createSync(recursive: true);
  file.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(receipt)}\n',
    flush: true,
  );
  return receipt;
}

/// Verifies the HMAC-SHA256 receipt matches [expectedTreeSha], current policy lock SHA-256,
/// and (when [requireFfiTested] is true) recorded a real FFI round-trip pass.
String? verifyVerificationReceipt(
  Directory repoRoot, {
  required String expectedTreeSha,
  required bool requireFfiTested,
}) {
  final file = File('${repoRoot.path}/$receiptRelPath');
  if (!file.existsSync()) {
    return 'Missing verification receipt at $receiptRelPath.';
  }
  final keyFile = File('${repoRoot.path}/$_receiptKeyGitPath');
  if (!keyFile.existsSync()) {
    return 'Missing receipt HMAC key at $_receiptKeyGitPath.';
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(file.readAsStringSync());
  } on FormatException catch (e) {
    return 'Malformed verification receipt JSON: $e';
  }
  if (decoded is! Map<String, dynamic>) {
    return 'Verification receipt root must be a JSON object.';
  }
  final treeSha = decoded['tree_sha'];
  final headSha = decoded['head_sha'];
  final policySha = decoded['policy_lock_sha256'];
  final ffiTested = decoded['ffi_tested'];
  final timestampUtc = decoded['timestamp_utc'];
  final hmac = decoded['hmac_sha256'];
  if (treeSha is! String ||
      headSha is! String ||
      policySha is! String ||
      ffiTested is! bool ||
      timestampUtc is! String ||
      hmac is! String) {
    return 'Verification receipt is missing required fields.';
  }
  if (treeSha != expectedTreeSha) {
    return 'Receipt tree SHA ($treeSha) does not match pushed tree SHA ($expectedTreeSha).';
  }
  final lockFile = File('${repoRoot.path}/$policyLockRelPath');
  final currentPolicySha = lockFile.existsSync()
      ? sha256Hex(lockFile.readAsBytesSync())
      : '';
  if (policySha != currentPolicySha) {
    return 'Receipt policy_lock_sha256 does not match current $policyLockRelPath.';
  }
  if (requireFfiTested && !ffiTested) {
    return 'Push modifies crates/** but receipt did not run mandatory real FFI round-trip test.';
  }
  final expectedHmac = hmacSha256Hex(
    keyFile.readAsBytesSync(),
    utf8.encode(
      _receiptSigningPayload(
        treeSha: treeSha,
        headSha: headSha,
        policyLockSha256: policySha,
        ffiTested: ffiTested,
        timestampUtc: timestampUtc,
      ),
    ),
  );
  if (!constantTimeEquals(hmac, expectedHmac)) {
    return 'Verification receipt HMAC-SHA256 signature is invalid (forged or tampered receipt).';
  }
  return null;
}
