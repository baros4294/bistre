import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/lint_rule.dart';

/// Quarantines synchronous `dart:io` filesystem `*Sync` calls out of `apps/bistre_app/lib/**`
/// so UI and host code never stall the Flutter UI isolate on disk I/O.
abstract final class ForbidSyncIoInFeaturesRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_sync_io_in_features',
    'Synchronous dart:io filesystem call is forbidden inside apps/bistre_app/lib/**.',
    correctionMessage: 'Use async dart:io APIs or move host I/O to Rust bistre-core; never call *Sync filesystem methods on the UI isolate.',
  );

  static const Set<String> forbiddenSyncMethods = <String>{
    'existsSync',
    'readAsStringSync',
    'readAsBytesSync',
    'readAsLinesSync',
    'writeAsStringSync',
    'writeAsBytesSync',
    'createSync',
    'deleteSync',
    'listSync',
    'lengthSync',
    'statSync',
    'renameSync',
    'copySync',
    'openSync',
    'resolveSymbolicLinksSync',
    'lastModifiedSync',
    'setLastModifiedSync',
    'lastAccessedSync',
    'setLastAccessedSync',
    'isFileSync',
    'isDirectorySync',
    'isLinkSync',
    'typeSync',
    'identicalSync',
  };

  /// Monotonically shrinking pre-2E baseline for untouched non-feature `*Sync` files.
  /// `lib/features/**` has ZERO allowlisted files.
  static const Set<String> _pre2eSyncIoAllowlist = <String>{
    'apps/bistre_app/lib/design/primitives/bistre_icons.dart',
    'apps/bistre_app/lib/app/bistre_app_bootstrap.dart',
    'apps/bistre_app/lib/platform/crash_recorder.dart',
    'apps/bistre_app/lib/platform/desktop_host.dart',
    'apps/bistre_app/lib/platform/host_bridge.dart',
    'apps/bistre_app/lib/platform/host_memory.dart',
  };

  static bool isAllowlistedPath(String repoRelPath) =>
      _pre2eSyncIoAllowlist.contains(repoRelPath);

  /// Pure helper for unit tests and CLI visitor.
  static bool isViolation(MethodInvocation node, {String? repoRelPath}) {
    if (repoRelPath != null && _pre2eSyncIoAllowlist.contains(repoRelPath)) {
      return false;
    }
    return forbiddenSyncMethods.contains(node.methodName.name);
  }
}
