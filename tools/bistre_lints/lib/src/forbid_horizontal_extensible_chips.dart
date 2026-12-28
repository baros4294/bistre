import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Static unlimited-item UI scaling AST rule for `apps/bistre_app/lib/**`:
/// Rejects horizontal extensible chip/wrap rows, unapproved horizontal scroll
/// views, and dynamic/oversized segmented controls:
/// 1. `SingleChildScrollView` or `ListView` (including `.builder`/`.separated`/
///    `.custom`) with `scrollDirection: Axis.horizontal`, unless on the narrow
///    non-extensible allowlist (`focusable_horizontal_scroller.dart`,
///    `global_search_modal.dart`).
/// 2. `Wrap`, `bistreWrap`, `Row`, or `bistreRow` containing `> 3` static
///    `InkChip` children, or dynamic `for (...)` / `.map(...)` / `List.generate`
///    `InkChip` generation (unless on the narrow `media_options_popover.dart`
///    allowlist as the `else` branch of a `BistreDropdown(searchable: true)` or
///    `VerticalFuzzyPicker` switch).
/// 3. `BistreSegmentedControl` with `> 3` static options, or dynamic
///    `for (...)` / `.map(...)` / `List.generate` options (unless on the narrow
///    schema-backed `schema_settings_sheet.dart` allowlist).
class ForbidHorizontalExtensibleChipsRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_horizontal_extensible_chips',
    'Horizontal extensible chip/wrap row, unapproved Axis.horizontal scroller, or dynamic/oversized segmented control violates unlimited-item UI scaling.',
    correctionMessage: 'Use a vertical list or compact vertical searchable dropdown (BistreDropdown(searchable: true) or VerticalFuzzyPicker) backed by FuzzySearchIndex; reserve horizontal chips/segments strictly for fixed 2-3 item enums (see docs/UI_DESIGN.md).',
    severity: DiagnosticSeverity.ERROR,
  );

  static const int _maxFixedHorizontalChoices = 3;

  static const Set<String> _forbiddenMaterialChips = <String>{
    'Chip',
    'ActionChip',
    'ChoiceChip',
  };

  static const Set<String> _horizontalChipContainers = <String>{
    'Wrap',
    'bistreWrap',
    'Row',
    'bistreRow',
  };

  static const Set<String> _scrollableContainers = <String>{
    'SingleChildScrollView',
    'ListView',
  };

  /// Narrow allowlist for non-extensible `Axis.horizontal` scroll containers:
  /// - `focusable_horizontal_scroller.dart`: shared wide-content viewport scroller (code/tables/math/mermaid).
  /// - `global_search_modal.dart`: fixed 2-dropdown filter bar (Role + Date).
  static const Set<String> _allowedHorizontalScrollFiles = <String>{
    'apps/bistre_app/lib/design/controls/focusable_horizontal_scroller.dart',
    'apps/bistre_app/lib/features/shell/chrome/global_search_modal.dart',
  };

  /// Narrow allowlist for bounded `if (choices.length > 3) BistreDropdown(searchable: true) else bistreWrap(...)`.
  static const Set<String> _allowedDropdownFallbackFiles = <String>{
    'apps/bistre_app/lib/features/chat/composer/media_options_popover.dart',
  };

  /// Narrow allowlist for Rust-schema-validated fixed 2-3 choice `segmented` controls.
  static const Set<String> _allowedDynamicSegmentedFiles = <String>{
    'apps/bistre_app/lib/features/settings/shared/schema_settings_sheet.dart',
  };

  ForbidHorizontalExtensibleChipsRule()
    : super(
        name: 'bistre_forbid_horizontal_extensible_chips',
        description: 'Forbids horizontal extensible chip/wrap rows, unapproved Axis.horizontal scrollers, and dynamic/oversized segmented controls in apps/bistre_app/lib/**.',
      );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!isBistreAppLib(context)) return;
    final relPath = repoRelativePath(normalizedRulePath(context));
    final visitor = _HorizontalChipVisitor(this, relPath);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }

  /// Pure helper for unit tests and plugin visitor.
  static bool isViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null) return false;
    final relPath = filePath == null ? null : repoRelativePath(filePath);

    if (_forbiddenMaterialChips.contains(target.typeName)) {
      return true;
    }

    if (_scrollableContainers.contains(target.typeName) &&
        _hasHorizontalScrollDirection(args, prefixes) &&
        !_allowedHorizontalScrollFiles.contains(relPath)) {
      return true;
    }

    if (_horizontalChipContainers.contains(target.typeName)) {
      final childrenExpr = _extractChildrenExpression(target.typeName, args);
      if (childrenExpr != null &&
          _isExtensibleChipChildren(node, childrenExpr, prefixes, relPath)) {
        return true;
      }
    }

    if (target.typeName == 'BistreSegmentedControl' &&
        _hasOversizedOrDynamicSegmentedOptions(args, relPath)) {
      return true;
    }

    return false;
  }

  static bool _hasHorizontalScrollDirection(
    ArgumentList args,
    Set<String> prefixes,
  ) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'scrollDirection') {
        final member = extractMemberAccess(arg.argumentExpression, prefixes);
        if (member != null &&
            member.typeName == 'Axis' &&
            member.memberName == 'horizontal') {
          return true;
        }
      }
    }
    return false;
  }

  static Expression? _extractChildrenExpression(
    String typeName,
    ArgumentList args,
  ) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'children') {
        return arg.argumentExpression;
      }
    }
    if ((typeName == 'bistreWrap' || typeName == 'bistreRow') &&
        args.arguments.isNotEmpty) {
      final first = args.arguments.first;
      if (first is Expression) return first;
    }
    return null;
  }

  static bool _isExtensibleChipChildren(
    AstNode containerNode,
    Expression childrenExpr,
    Set<String> prefixes,
    String? relPath,
  ) {
    if (childrenExpr is ListLiteral) {
      final counts = _ChipListCounts();
      _inspectElements(childrenExpr.elements, prefixes, counts);

      if (counts.staticChips > _maxFixedHorizontalChoices) return true;
      if (counts.hasDynamicChips &&
          !_isAllowedBoundedDropdownFallback(
            containerNode,
            prefixes,
            relPath,
          )) {
        return true;
      }
      return false;
    }
    return _containsWidgetCall(childrenExpr, 'InkChip', prefixes);
  }

  static void _inspectElements(
    NodeList<CollectionElement> elements,
    Set<String> prefixes,
    _ChipListCounts counts,
  ) {
    for (final element in elements) {
      _inspectElement(element, prefixes, counts);
    }
  }

  static void _inspectElement(
    CollectionElement element,
    Set<String> prefixes,
    _ChipListCounts counts,
  ) {
    if (element is ForElement) {
      if (_containsWidgetCall(element.body, 'InkChip', prefixes)) {
        counts.hasDynamicChips = true;
      }
      return;
    }
    if (element is SpreadElement) {
      final expr = element.expression;
      if (expr is ListLiteral) {
        _inspectElements(expr.elements, prefixes, counts);
      } else if (_containsWidgetCall(expr, 'InkChip', prefixes)) {
        counts.hasDynamicChips = true;
      }
      return;
    }
    if (element is IfElement) {
      _inspectElement(element.thenElement, prefixes, counts);
      final elseEl = element.elseElement;
      if (elseEl != null) {
        _inspectElement(elseEl, prefixes, counts);
      }
      return;
    }
    if (_isDirectChipElement(element, prefixes)) {
      counts.staticChips++;
    }
  }

  static bool _isDirectChipElement(CollectionElement el, Set<String> prefixes) {
    if (el is InstanceCreationExpression || el is MethodInvocation) {
      final t = extractCallTarget(el, prefixes);
      return t != null && t.typeName == 'InkChip';
    }
    return false;
  }

  static bool _isAllowedBoundedDropdownFallback(
    AstNode containerNode,
    Set<String> prefixes,
    String? relPath,
  ) {
    if (!_allowedDropdownFallbackFiles.contains(relPath)) return false;
    final parent = containerNode.parent;
    if (parent is IfElement && identical(parent.elseElement, containerNode)) {
      return _containsSearchableDropdown(parent.thenElement, prefixes) ||
          _containsWidgetCall(
            parent.thenElement,
            'VerticalFuzzyPicker',
            prefixes,
          );
    }
    return false;
  }

  static bool _containsSearchableDropdown(AstNode root, Set<String> prefixes) {
    final finder = _SearchableDropdownFinder(prefixes);
    root.accept(finder);
    return finder.found;
  }

  static bool _hasOversizedOrDynamicSegmentedOptions(
    ArgumentList args,
    String? relPath,
  ) {
    final allowDynamic = _allowedDynamicSegmentedFiles.contains(relPath);
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'options') {
        final expr = arg.argumentExpression;
        if (expr is ListLiteral) {
          var directCount = 0;
          for (final el in expr.elements) {
            if (el is ForElement) {
              final parts = el.forLoopParts;
              if (parts is ForEachParts && parts.iterable is ListLiteral) {
                final iter = parts.iterable as ListLiteral;
                if (iter.elements.length > _maxFixedHorizontalChoices) {
                  return true;
                }
              } else if (!allowDynamic) {
                return true;
              }
            } else if (el is SpreadElement) {
              final spread = el.expression;
              if (spread is ListLiteral) {
                directCount += spread.elements.length;
              } else if (!allowDynamic) {
                return true;
              }
            } else {
              directCount++;
            }
          }
          if (directCount > _maxFixedHorizontalChoices) return true;
        } else if (expr is MethodInvocation &&
            expr.methodName.name == 'settingsSegmentedOptions' &&
            expr.argumentList.arguments.length >= 2) {
          final second = expr.argumentList.arguments[1];
          if (second is ListLiteral &&
              second.elements.length > _maxFixedHorizontalChoices) {
            return true;
          }
        } else if (!allowDynamic && _isDynamicCollectionExpression(expr)) {
          return true;
        }
      }
    }
    return false;
  }

  static bool _isDynamicCollectionExpression(Expression expr) {
    final finder = _DynamicCollectionFinder();
    expr.accept(finder);
    return finder.found;
  }

  static bool _containsWidgetCall(
    AstNode root,
    String typeName,
    Set<String> prefixes,
  ) {
    final finder = _WidgetCallFinder(typeName, prefixes);
    root.accept(finder);
    return finder.found;
  }
}

class _ChipListCounts {
  int staticChips = 0;
  bool hasDynamicChips = false;
}

class _WidgetCallFinder extends RecursiveAstVisitor<void> {
  _WidgetCallFinder(this.typeName, this.prefixes);

  final String typeName;
  final Set<String> prefixes;
  bool found = false;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final t = extractCallTarget(node, prefixes);
    if (t != null && t.typeName == typeName) found = true;
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final t = extractCallTarget(node, prefixes);
    if (t != null && t.typeName == typeName) found = true;
    super.visitMethodInvocation(node);
  }
}

class _SearchableDropdownFinder extends RecursiveAstVisitor<void> {
  _SearchableDropdownFinder(this.prefixes);

  final Set<String> prefixes;
  bool found = false;

  void _check(AstNode node, ArgumentList args) {
    final t = extractCallTarget(node, prefixes);
    if (t == null || t.typeName != 'BistreDropdown') return;
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == 'searchable') {
        final expr = arg.argumentExpression;
        if (expr is BooleanLiteral && expr.value) {
          found = true;
        }
      }
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _check(node, node.argumentList);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _check(node, node.argumentList);
    super.visitMethodInvocation(node);
  }
}

class _DynamicCollectionFinder extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    if (name == 'map' || name == 'generate' || name == 'expand') {
      found = true;
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final name = node.constructorName.name?.name;
    if (name == 'generate') {
      found = true;
    }
    super.visitInstanceCreationExpression(node);
  }
}

class _HorizontalChipVisitor extends SimpleAstVisitor<void> {
  _HorizontalChipVisitor(this.rule, this.filePath);

  final AnalysisRule rule;
  final String filePath;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidHorizontalExtensibleChipsRule.isViolation(
      node,
      node.argumentList,
      filePath: filePath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidHorizontalExtensibleChipsRule.isViolation(
      node,
      node.argumentList,
      filePath: filePath,
    )) {
      rule.reportAtNode(node);
    }
  }
}
