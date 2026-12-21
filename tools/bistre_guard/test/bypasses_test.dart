import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/dead_code_audit.dart';
import 'package:bistre_guard/git_hooks.dart';
import 'package:bistre_guard/guard_violation.dart';
import 'package:bistre_guard/ledger.dart';
import 'package:bistre_guard/runner/guard_cli_report.dart';
import 'package:bistre_guard/sha256.dart';
import 'package:test/test.dart';

Directory _tmpRepo(Map<String, String> files) {
  final root = Directory.systemTemp.createTempSync('bistre_bypass_test_');
  addTearDown(() => root.deleteSync(recursive: true));
  for (final e in files.entries) {
    File('${root.path}/${e.key}')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(e.value);
  }
  return root;
}

void main() {
  test('SHA-256 and HMAC-SHA256 match standard RFC test vectors', () {
    expect(
      sha256StringHex('abc'),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(
      hmacSha256Hex(
        utf8.encode('key'),
        utf8.encode('The quick brown fox jumps over the lazy dog'),
      ),
      'f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8',
    );
  });

  test('dead_code_audit catches self-referencing dead files, dead non-widget classes, and apps/bistre_app/lib/app/bistre_app.dart', () {
    final root = _tmpRepo(<String, String>{
      'apps/bistre_app/lib/main.dart':
          "import 'features/chat/live.dart';\nvoid main() { LiveUsed(); }\n",
      'apps/bistre_app/lib/features/chat/live.dart': '''
class LiveUsed {}
class DeadNonWidgetHelper {
  const DeadNonWidgetHelper();
}
''',
      // Self-matching basename bug: mentions its own filename in a comment!
      'apps/bistre_app/lib/features/chat/orphan.dart': '''
// orphan.dart — self reference must NOT mask this dead file!
class OrphanClass {}
''',
      // Old hardcoded bistre_app.dart exemption removed.
      'apps/bistre_app/lib/app/bistre_app.dart': 'class UnusedApp {}\n',
    });
    final dead = scanDeadPublicSymbols(root);
    final described = dead.map((d) => d.describe()).join('\n');
    expect(described, contains('dead-dart-file'));
    expect(described, contains('orphan.dart'));
    expect(described, contains('bistre_app.dart'));
    expect(described, contains('dead-dart-class'));
    expect(described, contains('DeadNonWidgetHelper'));
    expect(described, isNot(contains('LiveUsed')));
  });

  test('JSONL violation serialization emits file, line, rule, severity, and fix_hint', () {
    final v = GuardViolation.fromLegacyError(
      '[policy-lock] clippy.toml:1 SHA-256 mismatch',
    );
    final decoded = jsonDecode(v.toJsonLine()) as Map<String, dynamic>;
    expect(decoded['file'], 'clippy.toml');
    expect(decoded['line'], 1);
    expect(decoded['rule'], 'policy-lock');
    expect(decoded['severity'], 'error');
    expect(decoded['fix_hint'], isA<String>());
    expect((decoded['fix_hint'] as String).isNotEmpty, isTrue);
  });

  test(
    'unforgeable HMAC receipt rejects forged tree SHA or missing FFI flag',
    () {
      final root = _tmpRepo(<String, String>{
        policyLockRelPath: '{"schema_version":1}\n',
      });
      writeVerificationReceipt(
        root,
        treeSha: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        headSha: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        ffiTested: false,
      );
      expect(
        verifyVerificationReceipt(
          root,
          expectedTreeSha: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          requireFfiTested: false,
        ),
        isNull,
      );
      expect(
        verifyVerificationReceipt(
          root,
          expectedTreeSha: 'cccccccccccccccccccccccccccccccccccccccc',
          requireFfiTested: false,
        ),
        contains('does not match pushed tree SHA'),
      );
      expect(
        verifyVerificationReceipt(
          root,
          expectedTreeSha: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          requireFfiTested: true,
        ),
        contains('mandatory real FFI'),
      );

      // Forged receipt with tampered ffi_tested=true -> HMAC must fail!
      final receiptFile = File('${root.path}/$receiptRelPath');
      final tampered =
          jsonDecode(receiptFile.readAsStringSync()) as Map<String, dynamic>;
      tampered['ffi_tested'] = true;
      receiptFile.writeAsStringSync(jsonEncode(tampered));
      expect(
        verifyVerificationReceipt(
          root,
          expectedTreeSha: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          requireFfiTested: true,
        ),
        contains('HMAC-SHA256 signature is invalid'),
      );
    },
  );

  test(
    'resolveNativeGuardBinary rejects stale binaries when autoBuild is false',
    () {
      final tmp = Directory.systemTemp.createTempSync('bistre_ast_stale_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final ext = Platform.isWindows ? '.exe' : '';
      final srcFile = File('${tmp.path}/tools/bistre-lint-ast/src/main.rs')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('fn main() {}\n');
      File('${tmp.path}/tools/bistre-lint-ast/Cargo.toml')
          .writeAsStringSync('[package]\nname = "bistre-lint-ast"\n');
      final releaseBin = File('${tmp.path}/target/release/bistre-lint-ast$ext')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(const <int>[0]);
      final debugBin = File('${tmp.path}/target/debug/bistre-lint-ast$ext')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(const <int>[0]);

      final now = DateTime.now();
      final staleTime = now.subtract(const Duration(minutes: 5));
      releaseBin.setLastModifiedSync(staleTime);
      debugBin.setLastModifiedSync(staleTime);
      srcFile.setLastModifiedSync(now);

      expect(resolveNativeGuardBinary(tmp, autoBuild: false), isNull);

      releaseBin.setLastModifiedSync(now.add(const Duration(seconds: 5)));
      expect(
        resolveNativeGuardBinary(tmp, autoBuild: false)?.path,
        releaseBin.path,
      );
    },
  );

  test(
    'git hooks use native pre-commit and content-hashed AOT pre-push runner',
    () {
      final repoRoot = File('../../AGENTS.md').existsSync()
          ? Directory('../..')
          : Directory('.');
      final preCommit = File('${repoRoot.path}/.githooks/pre-commit')
          .readAsStringSync();
      final prePush = File('${repoRoot.path}/.githooks/pre-push')
          .readAsStringSync();

      expect(preCommit, isNot(contains('.bistre-local/bin/bistre_guard')));
      expect(preCommit, contains('bistre-lint-ast'));
      expect(preCommit, contains('--pre-commit'));
      expect(prePush, isNot(contains('.bistre-local/bin/bistre_guard')));
      expect(prePush, contains('tools/bistre_guard/scripts/run_aot.sh'));
      expect(prePush, contains('bistre_guard pre-push'));
    },
  );
}
