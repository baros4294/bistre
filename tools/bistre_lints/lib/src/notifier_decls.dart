import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:bistre_lints/src/ast_helpers.dart';

/// Serializable Pass-1 syntactic declaration summary extracted from one or more
/// `CompilationUnit`s so `bistre_require_mounted_before_notifier_write` achieves
/// full accuracy on non-`*notifier*` `ValueNotifier` fields without semantic resolution.
final class NotifierDeclSummary {
  const NotifierDeclSummary({
    required this.superclassEdges,
    required this.publicCandidates,
  });

  final List<(String, String)> superclassEdges;
  final List<(String, String)> publicCandidates;
}

/// Resolved Pass-1 table passed to Pass-2 worker isolates.
final class NotifierDeclTable {
  const NotifierDeclTable({
    required this.notifierTypes,
    required this.publicNotifierNames,
  });

  static const NotifierDeclTable empty = NotifierDeclTable(
    notifierTypes: <String>{'ValueNotifier'},
    publicNotifierNames: <String>{},
  );

  final Set<String> notifierTypes;
  final Set<String> publicNotifierNames;

  factory NotifierDeclTable.fromSummaries(
    Iterable<NotifierDeclSummary> summaries,
  ) {
    final edges = <(String, String)>[];
    final candidates = <(String, String)>[];
    for (final s in summaries) {
      edges.addAll(s.superclassEdges);
      candidates.addAll(s.publicCandidates);
    }

    final types = <String>{'ValueNotifier'};
    var changed = true;
    while (changed) {
      changed = false;
      for (final (sub, sup) in edges) {
        if (types.contains(sup) && types.add(sub)) changed = true;
      }
    }
    return NotifierDeclTable(
      notifierTypes: types,
      publicNotifierNames: <String>{
        for (final (name, typeName) in candidates)
          if (types.contains(typeName)) name,
      },
    );
  }
}

/// Extracts Pass-1 `extends` edges and public declaration candidates from [unit].
NotifierDeclSummary extractNotifierDeclSummary(CompilationUnit unit) {
  final visitor = _Pass1NotifierCollector(collectImportPrefixes(unit));
  unit.accept(visitor);
  return NotifierDeclSummary(
    superclassEdges: visitor.superclassEdges,
    publicCandidates: visitor.publicCandidates,
  );
}

/// Collects local, parameter, field, top-level, and getter names inside [root]
/// whose declared type or initializer belongs to [notifierTypes].
Set<String> collectUnitNotifierNames(
  AstNode root, {
  Set<String> notifierTypes = const <String>{'ValueNotifier'},
}) {
  final visitor = _UnitNotifierNameCollector(
    collectImportPrefixes(root),
    notifierTypes,
  );
  root.accept(visitor);
  return visitor.names;
}

String? _namedTypeLexeme(TypeAnnotation? type) =>
    type is NamedType ? type.name.lexeme : null;

String? _initializerTypeName(Expression? init, Set<String> prefixes) {
  if (init == null) return null;
  var expr = init;
  while (expr is ParenthesizedExpression) {
    expr = expr.expression;
  }
  if (expr is CascadeExpression) {
    return _initializerTypeName(expr.target, prefixes);
  }
  return extractCallTarget(expr, prefixes)?.typeName;
}

class _Pass1NotifierCollector extends RecursiveAstVisitor<void> {
  _Pass1NotifierCollector(this.prefixes);

  final Set<String> prefixes;
  final List<(String, String)> superclassEdges = <(String, String)>[];
  final List<(String, String)> publicCandidates = <(String, String)>[];

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final sup = node.extendsClause?.superclass.name.lexeme;
    if (sup != null) superclassEdges.add((node.namePart.typeName.lexeme, sup));
    super.visitClassDeclaration(node);
  }

  @override
  void visitFieldDeclaration(FieldDeclaration node) =>
      _recordVarList(node.fields);

  @override
  void visitTopLevelVariableDeclaration(TopLevelVariableDeclaration node) =>
      _recordVarList(node.variables);

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (node.isGetter) _recordPublicGetter(node.name.lexeme, node.returnType);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    if (node.isGetter) _recordPublicGetter(node.name.lexeme, node.returnType);
  }

  void _recordPublicGetter(String name, TypeAnnotation? returnType) {
    if (name.startsWith('_')) return;
    final typeName = _namedTypeLexeme(returnType);
    if (typeName != null) publicCandidates.add((name, typeName));
  }

  void _recordVarList(VariableDeclarationList list) {
    final declaredType = _namedTypeLexeme(list.type);
    for (final v in list.variables) {
      final name = v.name.lexeme;
      if (name.startsWith('_')) continue;
      if (declaredType != null) publicCandidates.add((name, declaredType));
      final initType = _initializerTypeName(v.initializer, prefixes);
      if (initType != null && initType != declaredType) {
        publicCandidates.add((name, initType));
      }
    }
  }
}

class _UnitNotifierNameCollector extends RecursiveAstVisitor<void> {
  _UnitNotifierNameCollector(this.prefixes, this.notifierTypes);

  final Set<String> prefixes;
  final Set<String> notifierTypes;
  final Set<String> names = <String>{};

  void _recordIfNotifier(String? name, TypeAnnotation? type) {
    final typeName = _namedTypeLexeme(type);
    if (name != null && typeName != null && notifierTypes.contains(typeName)) {
      names.add(name);
    }
  }

  @override
  void visitVariableDeclarationList(VariableDeclarationList node) {
    final declaredType = _namedTypeLexeme(node.type);
    final typeIsNotifier =
        declaredType != null && notifierTypes.contains(declaredType);
    for (final v in node.variables) {
      if (typeIsNotifier ||
          notifierTypes.contains(
            _initializerTypeName(v.initializer, prefixes),
          )) {
        names.add(v.name.lexeme);
      }
    }
    super.visitVariableDeclarationList(node);
  }

  @override
  void visitRegularFormalParameter(RegularFormalParameter node) {
    _recordIfNotifier(node.name?.lexeme, node.type);
    super.visitRegularFormalParameter(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (node.isGetter) _recordIfNotifier(node.name.lexeme, node.returnType);
    super.visitMethodDeclaration(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    if (node.isGetter) _recordIfNotifier(node.name.lexeme, node.returnType);
    super.visitFunctionDeclaration(node);
  }
}
