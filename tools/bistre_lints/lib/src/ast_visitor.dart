import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/forbid_ai_slop_chrome.dart';
import 'package:bistre_lints/src/forbid_deep_nesting.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_horizontal_extensible_chips.dart';
import 'package:bistre_lints/src/forbid_instant_transitions.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_critical_red.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_non_smooth_scroll.dart';
import 'package:bistre_lints/src/forbid_perf_slop_widgets.dart';
import 'package:bistre_lints/src/forbid_settings_multi_column.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/notifier_decls.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_notifier_write.dart';
import 'package:bistre_lints/src/require_tabular_telemetry.dart';
import 'package:bistre_lints/src/require_technical_input_ltr.dart';
import 'package:bistre_lints/src/target_path.dart';

typedef _CallCheck = bool Function(
  AstNode node,
  ArgumentList args, {
  Set<String>? importPrefixes,
});
typedef _PathCallCheck = bool Function(
  AstNode node,
  ArgumentList args, {
  Set<String>? importPrefixes,
  String? filePath,
});

const _callRules = <(BistreLintCode, _CallCheck)>[
  (ForbidPerfSlopWidgetsRule.code, ForbidPerfSlopWidgetsRule.isViolation),
  (ForbidInstantTransitionsRule.code, ForbidInstantTransitionsRule.isViolation),
  (RequireTechnicalInputLtrRule.code, RequireTechnicalInputLtrRule.isViolation),
  (RequireTabularTelemetryRule.code, RequireTabularTelemetryRule.isViolation),
];

const _pathCallRules = <(BistreLintCode, _PathCallCheck)>[
  (
    ForbidHorizontalExtensibleChipsRule.code,
    ForbidHorizontalExtensibleChipsRule.isViolation,
  ),
  (ForbidAiSlopChromeRule.code, ForbidAiSlopChromeRule.isCallViolation),
  (ForbidNonCriticalRedRule.code, ForbidNonCriticalRedRule.isCallViolation),
];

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
    inSettingsLib: isBistreSettingsLibPath(relPath),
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
    required this.inSettingsLib,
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
  final bool inSettingsLib;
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
      for (final v in ForbidDeepNestingRule.findViolations(node)) {
        _report(v, ForbidDeepNestingRule.code);
      }
    }
    super.visitBlockFunctionBody(node);
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    if (inAppLib) {
      final badPaint = RequireFiniteCustomPainterRule.findViolation(
        node,
        allowLegacyBaseline: true,
      );
      if (badPaint != null) {
        _report(badPaint, RequireFiniteCustomPainterRule.code);
      }
      _reportIf(
        ForbidNonSmoothScrollRule.isClassViolation(node, filePath: relPath),
        node,
        ForbidNonSmoothScrollRule.code,
      );
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    if (inAppLib) {
      _reportIf(
        ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value),
        node,
        ForbidAiSlopChromeRule.code,
      );
      _reportIf(
        ForbidHardcodedPresetsAndTemplatesRule.isForbiddenLiteral(node.value),
        node,
        ForbidHardcodedPresetsAndTemplatesRule.code,
      );
    }
    super.visitSimpleStringLiteral(node);
  }

  @override
  void visitInterpolationString(InterpolationString node) {
    _reportIf(
      inAppLib && ForbidAiSlopChromeRule.containsDecorativeEmoji(node.value),
      node,
      ForbidAiSlopChromeRule.code,
    );
    super.visitInterpolationString(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    _checkForbiddenDecl(node, node.name.lexeme);
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    _checkForbiddenDecl(node, node.name.lexeme);
    super.visitMethodDeclaration(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    _checkForbiddenDecl(node, node.name.lexeme);
    super.visitVariableDeclaration(node);
  }

  void _checkForbiddenDecl(AstNode node, String name) {
    _reportIf(
      inAppLib &&
          ForbidHardcodedPresetsAndTemplatesRule.isForbiddenIdentifier(name),
      node,
      ForbidHardcodedPresetsAndTemplatesRule.code,
    );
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
      ForbidNonSmoothScrollRule.isCallViolation(
        node,
        importPrefixes: prefixes,
        filePath: relPath,
      ),
      node,
      ForbidNonSmoothScrollRule.code,
    );
    for (final (code, check) in _callRules) {
      if (check(node, args, importPrefixes: prefixes)) _report(node, code);
    }
    for (final (code, check) in _pathCallRules) {
      if (check(node, args, importPrefixes: prefixes, filePath: relPath)) {
        _report(node, code);
      }
    }
    _reportIf(
      inSettingsLib &&
          ForbidSettingsMultiColumnRule.isCallViolation(
            node,
            args,
            importPrefixes: prefixes,
          ),
      node,
      ForbidSettingsMultiColumnRule.code,
    );
  }

  void _checkAppLibMember(AstNode node) {
    _reportIf(
      ForbidNonCriticalRedRule.isMemberViolation(
        node,
        importPrefixes: prefixes,
        filePath: relPath,
      ),
      node,
      ForbidNonCriticalRedRule.code,
    );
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
