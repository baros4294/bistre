import 'package:analyzer/dart/ast/ast.dart';

/// Shared AST helpers resolving import prefixes (`import '...' as w;`) consistently across
/// both live analyzer sessions (resolved AST) and unit tests (`parseString` unresolved AST).

/// Collects all import alias prefixes declared in the enclosing [CompilationUnit].
Set<String> collectImportPrefixes(AstNode node) {
  AstNode? cur = node;
  while (cur != null && cur is! CompilationUnit) {
    cur = cur.parent;
  }
  if (cur is! CompilationUnit) return const <String>{};
  return <String>{
    for (final d in cur.directives)
      if (d is ImportDirective && d.prefix != null) d.prefix!.name,
  };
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
    if (target == null) {
      return (typeName: method, ctorName: null);
    }
    if (target is SimpleIdentifier) {
      if (importPrefixes.contains(target.name)) {
        // Unresolved `w.Text(...)` / `w.Color(...)` / `w.Opacity(...)`.
        return (typeName: method, ctorName: null);
      }
      // `BorderRadius.circular(...)`, `Color.fromARGB(...)`, `EdgeInsets.only(...)`.
      return (typeName: target.name, ctorName: method);
    }
    if (target is PrefixedIdentifier &&
        importPrefixes.contains(target.prefix.name)) {
      // Unresolved `w.BorderRadius.circular(...)`, `ui.ImmutableBuffer.fromUint8List(...)`.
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
    if (importPrefixes.contains(node.prefix.name)) {
      return null;
    }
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
