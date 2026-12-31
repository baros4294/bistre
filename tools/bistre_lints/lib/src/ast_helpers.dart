import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

/// Shared AST helpers resolving import prefixes (`import '...' as w;`) consistently across
/// both live analyzer sessions (resolved AST) and unit tests (`parseString` unresolved AST).

final Expando<Set<String>> _prefixCache = Expando<Set<String>>(
  'bistre_lints_import_prefixes',
);

/// Collects all import alias prefixes declared in the enclosing [CompilationUnit],
/// memoized per unit so expression visitors avoid re-scanning directives on every node.
Set<String> collectImportPrefixes(AstNode node) {
  AstNode? cur = node;
  while (cur != null && cur is! CompilationUnit) {
    cur = cur.parent;
  }
  if (cur is! CompilationUnit) return const <String>{};
  final cached = _prefixCache[cur];
  if (cached != null) return cached;
  final prefixes = <String>{
    for (final d in cur.directives)
      if (d is ImportDirective && d.prefix != null) d.prefix!.name,
  };
  _prefixCache[cur] = prefixes;
  return prefixes;
}

/// Extracts `(typeName, ctorName)` from an [InstanceCreationExpression] or [MethodInvocation],
/// stripping any import prefix (`import '...' as w;`).
({String typeName, String? ctorName})? extractCallTarget(
  AstNode node,
  Set<String> importPrefixes,
) {
  if (node is InstanceCreationExpression) {
    return (
      typeName: node.constructorName.type.name.lexeme,
      ctorName: node.constructorName.name?.name,
    );
  }
  if (node is MethodInvocation) {
    final target = node.target;
    final method = node.methodName.name;
    if (target == null) return (typeName: method, ctorName: null);
    if (target is SimpleIdentifier) {
      if (importPrefixes.contains(target.name)) {
        return (typeName: method, ctorName: null);
      }
      return (typeName: target.name, ctorName: method);
    }
    if (target is PrefixedIdentifier &&
        importPrefixes.contains(target.prefix.name)) {
      return (typeName: target.identifier.name, ctorName: method);
    }
  }
  return null;
}

/// Extracts `(typeName, memberName)` from a [PrefixedIdentifier] or [PropertyAccess],
/// stripping any import prefix (`w.Alignment.centerLeft` -> `('Alignment', 'centerLeft')`).
({String typeName, String memberName})? extractMemberAccess(
  AstNode node,
  Set<String> importPrefixes,
) {
  if (node is PrefixedIdentifier) {
    if (importPrefixes.contains(node.prefix.name)) return null;
    return (typeName: node.prefix.name, memberName: node.identifier.name);
  }
  if (node is PropertyAccess) {
    final target = node.target;
    if (target is SimpleIdentifier && !importPrefixes.contains(target.name)) {
      return (typeName: target.name, memberName: node.propertyName.name);
    }
    if (target is PrefixedIdentifier &&
        importPrefixes.contains(target.prefix.name)) {
      return (
        typeName: target.identifier.name,
        memberName: node.propertyName.name,
      );
    }
  }
  return null;
}

ArgumentList? callArgumentsOf(Expression expr) {
  if (expr is InstanceCreationExpression) return expr.argumentList;
  if (expr is MethodInvocation) return expr.argumentList;
  return null;
}

Expression? findNamedArg(ArgumentList args, String name) {
  for (final arg in args.arguments) {
    if (arg is NamedArgument && arg.name.lexeme == name) {
      return arg.argumentExpression;
    }
  }
  return null;
}

bool hasNonNullNamedArg(ArgumentList args, String name) {
  final expr = findNamedArg(args, name);
  return expr != null && expr is! NullLiteral;
}

double? extractNumericLiteral(Expression expr) {
  if (expr is DoubleLiteral) return expr.value;
  if (expr is IntegerLiteral) return expr.value?.toDouble();
  if (expr is PrefixExpression && expr.operator.lexeme == '-') {
    final inner = extractNumericLiteral(expr.operand);
    return inner == null ? null : -inner;
  }
  return null;
}

bool isRawColorExpression(Expression expr, Set<String> prefixes) {
  if (expr is InstanceCreationExpression || expr is MethodInvocation) {
    final t = extractCallTarget(expr, prefixes);
    if (t != null && t.typeName == 'Color') return true;
    if (expr is MethodInvocation && expr.target != null) {
      return isRawColorExpression(expr.target!, prefixes);
    }
  }
  return false;
}

/// Registers [onCall] for both constructor and method invocations.
void registerCallVisitor(
  RuleVisitorRegistry registry,
  AnalysisRule rule,
  void Function(AstNode node, ArgumentList args) onCall,
) {
  final visitor = _CallVisitor(onCall);
  registry.addInstanceCreationExpression(rule, visitor);
  registry.addMethodInvocation(rule, visitor);
}

/// Registers [onCall] for calls and [onMember] for member accesses.
void registerCallAndMemberVisitor(
  RuleVisitorRegistry registry,
  AnalysisRule rule, {
  required void Function(AstNode node, ArgumentList args) onCall,
  required void Function(AstNode node) onMember,
}) {
  final visitor = _CallAndMemberVisitor(onCall, onMember);
  registry.addInstanceCreationExpression(rule, visitor);
  registry.addMethodInvocation(rule, visitor);
  registry.addPrefixedIdentifier(rule, visitor);
  registry.addPropertyAccess(rule, visitor);
}

class _CallVisitor extends SimpleAstVisitor<void> {
  _CallVisitor(this.onCall);
  final void Function(AstNode node, ArgumentList args) onCall;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      onCall(node, node.argumentList);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      onCall(node, node.argumentList);
}

class _CallAndMemberVisitor extends _CallVisitor {
  _CallAndMemberVisitor(super.onCall, this.onMember);
  final void Function(AstNode node) onMember;

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) => onMember(node);

  @override
  void visitPropertyAccess(PropertyAccess node) => onMember(node);
}
