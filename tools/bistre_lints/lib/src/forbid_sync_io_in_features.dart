import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Quarantines synchronous `dart:io` filesystem `*Sync` calls out of `lib/features/**`
/// so UI feature code never stalls the Flutter UI isolate on disk I/O.
class ForbidSyncIoInFeaturesRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_sync_io_in_features',
    'Synchronous dart:io filesystem call is forbidden inside lib/features/**.',
    correctionMessage: 'Use async filesystem APIs or move host I/O behind lib/platform/ or Rust bistre-core.',
    severity: DiagnosticSeverity.ERROR,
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

  /// Temporary shrinking pre-2B baseline for legacy sync I/O in FolioController parts.
  static const Set<String> _pre2bSyncIoAllowlist = <String>{
    'apps/bistre_app/lib/features/shell/controller/folio_controller_studio.dart',
    'apps/bistre_app/lib/features/shell/controller/folio_controller_extras.dart',
  };

  ForbidSyncIoInFeaturesRule()
    : super(
        name: 'bistre_forbid_sync_io_in_features',
        description: 'Quarantines dart:io *Sync filesystem calls out of apps/bistre_app/lib/features/**.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreFeaturesLib(context)) return;
    registry.addMethodInvocation(this, _SyncIoVisitor(this, context));
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(MethodInvocation node, {String? repoRelPath}) {
    if (repoRelPath != null && _pre2bSyncIoAllowlist.contains(repoRelPath)) {
      return false;
    }
    return forbiddenSyncMethods.contains(node.methodName.name);
  }
}

class _SyncIoVisitor extends SimpleAstVisitor<void> {
  _SyncIoVisitor(this.rule, this.context);

  final AnalysisRule rule;
  final RuleContext context;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final repoRelPath = repoRelativePath(normalizedRulePath(context));
    if (ForbidSyncIoInFeaturesRule.isViolation(
      node,
      repoRelPath: repoRelPath,
    )) {
      rule.reportAtNode(node);
    }
  }
}
