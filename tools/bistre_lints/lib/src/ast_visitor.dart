import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_critical_red.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/notifier_decls.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_notifier_write.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Runs all path-scoped rules in a single AST pass over [unit].
List<LintViolation> lintCompilationUnit(
  CompilationUnit unit, {
  required String filePath,
  NotifierDeclTable notifierTable = NotifierDeclTable.empty,
}) {
  final relPath = repoRelativePath(filePath);
  if (isGeneratedDartPath(relPath)) return const <LintViolation>[];

  final inAppFile = isBistreAppFilePath(relPath);
  final inAppLib = isBistreAppLibPath(relPath);
  final inCatchEnforced = isCatchEnforcedPath(relPath);
  if (!inAppFile && !inAppLib && !inCatchEnforced) {
    return const <LintViolation>[];
  }

  final knownNotifiers = inAppLib
      ? <String>{
          ...notifierTable.publicNotifierNames,
          ...collectUnitNotifierNames(
            unit,
            notifierTypes: notifierTable.notifierTypes,
          ),
        }
      : const <String>{};

  final visitor = _SinglePassLintVisitor(
    unit: unit,
    relPath: relPath,
    inAppFile: inAppFile,
    inAppLib: inAppLib,
    inDesignLib: isBistreDesignLibPath(relPath),
    inCatchEnforced: inCatchEnforced,
    allowSyncIo: ForbidSyncIoInFeaturesRule.isAllowlistedPath(relPath),
    prefixes: collectImportPrefixes(unit),
    knownNotifiers: knownNotifiers,
  );
  unit.accept(visitor);
  return visitor.violations;
}

class _SinglePassLintVisitor extends RecursiveAstVisitor<void> {
  _SinglePassLintVisitor({
    required this.unit,
    required this.relPath,
    required this.inAppFile,
    required this.inAppLib,
    required this.inDesignLib,
    required this.inCatchEnforced,
    required this.allowSyncIo,
    required this.prefixes,
    required this.knownNotifiers,
  });

  final CompilationUnit unit;
  final String relPath;
  final bool inAppFile;
  final bool inAppLib;
  final bool inDesignLib;
  final bool inCatchEnforced;
  final bool allowSyncIo;
  final Set<String> prefixes;
  final Set<String> knownNotifiers;
  final List<LintViolation> violations = <LintViolation>[];

  void _report(AstNode node, BistreLintCode code) {
    final loc = unit.lineInfo.getLocation(node.offset);
    violations.add(
      LintViolation(
        filePath: relPath,
        line: loc.lineNumber,
        column: loc.columnNumber,
        code: code,
      ),
    );
  }

  void _reportIf(bool hit, AstNode node, BistreLintCode code) {
    if (hit) _report(node, code);
  }

  @override
  void visitImportDirective(ImportDirective node) {
    _reportIf(
      inAppFile && ForbidUiKitsRule.isForbiddenUri(node.uri.stringValue),
      node,
      ForbidUiKitsRule.code,
    );
    super.visitImportDirective(node);
  }

  @override
  void visitExportDirective(ExportDirective node) {
    _reportIf(
      inAppFile && ForbidUiKitsRule.isForbiddenUri(node.uri.stringValue),
      node,
      ForbidUiKitsRule.code,
    );
    super.visitExportDirective(node);
  }

  @override
  void visitCatchClause(CatchClause node) {
    _reportIf(
      inCatchEnforced && ForbidEmptyCatchRule.isEmptyCatch(node),
      node,
      ForbidEmptyCatchRule.code,
    );
    super.visitCatchClause(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _reportIf(
      inCatchEnforced && ForbidEmptyCatchRule.isEmptyCatchErrorCall(node),
      node,
      ForbidEmptyCatchRule.code,
    );
    _reportIf(
      inAppLib && !allowSyncIo && ForbidSyncIoInFeaturesRule.isViolation(node),
      node,
      ForbidSyncIoInFeaturesRule.code,
    );
    _reportIf(
      inAppLib && ForbidLayoutAnimationsRule.isForbiddenSaveLayerCall(node),
      node,
      ForbidLayoutAnimationsRule.code,
    );
    if (inAppLib) _checkAppLibCall(node, node.argumentList);
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (inAppLib) _checkAppLibCall(node, node.argumentList);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (inAppLib) _checkAppLibMember(node);
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (inAppLib) _checkAppLibMember(node);
    super.visitPropertyAccess(node);
  }

  @override
  void visitBlockFunctionBody(BlockFunctionBody node) {
    if (inAppLib) {
      for (final v in RequireMountedBeforeNotifierWriteRule.findViolations(
        node,
        knownNotifierNames: knownNotifiers,
      )) {
        _report(v, RequireMountedBeforeNotifierWriteRule.code);
      }
    }
    super.visitBlockFunctionBody(node);
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    if (inAppLib) {
      final badPaint = RequireFiniteCustomPainterRule.findViolation(node);
      if (badPaint != null) {
        _report(badPaint, RequireFiniteCustomPainterRule.code);
      }
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    if (inAppLib) {
      _reportIf(
        ForbidHardcodedPresetsAndTemplatesRule.isForbiddenLiteral(node.value),
        node,
        ForbidHardcodedPresetsAndTemplatesRule.code,
      );
    }
    super.visitSimpleStringLiteral(node);
  }

  void _checkAppLibCall(AstNode node, ArgumentList args) {
    final t = extractCallTarget(node, prefixes);
    if (t != null) {
      _checkTargetCall(node, args, t);
    }
    _reportIf(
      ForbidUndisposedResourcesRule.isViolation(node, importPrefixes: prefixes),
      node,
      ForbidUndisposedResourcesRule.code,
    );
    for (final v in ForbidHardcodedUiStringsRule.findViolations(
      node,
      args,
      importPrefixes: prefixes,
    )) {
      _report(v, ForbidHardcodedUiStringsRule.code);
    }
  }

  void _checkTargetCall(
    AstNode node,
    ArgumentList args,
    ({String typeName, String? ctorName}) t,
  ) {
    _reportIf(
      ForbidLayoutAnimationsRule.isForbiddenWidget(t.typeName) ||
          (inDesignLib &&
              ForbidLayoutAnimationsRule.isForbiddenDesignTimer(
                t.typeName,
                t.ctorName,
              )) ||
          (!inDesignLib &&
              ForbidLayoutAnimationsRule.isForbiddenRawOverlayEntry(
                t.typeName,
              )) ||
          ForbidLayoutAnimationsRule.isStaticFadeTransition(
            t.typeName,
            args,
            prefixes,
          ),
      node,
      ForbidLayoutAnimationsRule.code,
    );
    _reportIf(
      ForbidNonDirectionalGeometryRule.isForbiddenEdgeInsetsCall(
        t.typeName,
        t.ctorName,
        args,
      ),
      node,
      ForbidNonDirectionalGeometryRule.code,
    );
    _reportIf(
      ForbidNonCriticalRedRule.isCallViolation(
        node,
        args,
        importPrefixes: prefixes,
        filePath: relPath,
      ),
      node,
      ForbidNonCriticalRedRule.code,
    );
  }

  void _checkAppLibMember(AstNode node) {
    final m = extractMemberAccess(node, prefixes);
    if (m == null) return;
    _reportIf(
      ForbidNonDirectionalGeometryRule.isForbiddenAlignmentMember(
        m.typeName,
        m.memberName,
      ),
      node,
      ForbidNonDirectionalGeometryRule.code,
    );
    _reportIf(
      ForbidLayoutAnimationsRule.isForbiddenClipMember(
        m.typeName,
        m.memberName,
      ),
      node,
      ForbidLayoutAnimationsRule.code,
    );
  }
}
