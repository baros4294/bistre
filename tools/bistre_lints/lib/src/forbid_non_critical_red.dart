import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';
import 'package:bistre_lints/src/ast_helpers.dart';
import 'package:bistre_lints/src/target_path.dart';

/// Enforces Bistre's dark brown soot-and-sepia pigment palette and critical-only
/// red rule in `apps/bistre_app/lib/**`:
/// - Forbids `Colors.red` and `Colors.redAccent` outside critical/destructive
///   semantic contexts.
/// - Forbids raw `Color(0x...)`, `Color.fromARGB(...)`, and `Color.fromRGBO(...)`
///   literals with aggressive/vivid red hues outside critical/destructive
///   semantic contexts (such as `statusErr`, `danger`, `destructive`, `error`,
///   `critical`) and outside `BistreHsv.hueSpectrumColors` in `bistre_theme.dart`.
class ForbidNonCriticalRedRule extends AnalysisRule {
  static const LintCode code = LintCode(
    'bistre_forbid_non_critical_red',
    'Aggressive or decorative red color literal detected outside a critical/destructive semantic token.',
    correctionMessage: 'Preserve Bistre dark brown soot-and-sepia pigment tokens and reserve red strictly for critical/destructive states such as theme.statusErr (see docs/UI_DESIGN.md).',
    severity: DiagnosticSeverity.ERROR,
  );

  static const Set<String> _forbiddenRedMembers = <String>{'red', 'redAccent'};

  ForbidNonCriticalRedRule()
    : super(
        name: 'bistre_forbid_non_critical_red',
        description: 'Forbids raw aggressive red Color literals and Colors.red outside critical/destructive semantic tokens in apps/bistre_app/lib/**.',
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
    final visitor = _NonCriticalRedVisitor(this, relPath);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addMethodInvocation(this, visitor);
    registry.addPrefixedIdentifier(this, visitor);
    registry.addPropertyAccess(this, visitor);
  }

  /// Returns true when an enclosing identifier marks a critical, error, or
  /// destructive semantic token (or the HSV color-picker spectrum helper).
  static bool isCriticalOrSpectrumContext(AstNode node, {String? filePath}) {
    final relPath = filePath == null ? null : repoRelativePath(filePath);
    final isTheme =
        relPath == 'apps/bistre_app/lib/design/theme/bistre_theme.dart';
    AstNode? cur = node.parent;
    var depth = 0;
    while (cur != null && depth < 10) {
      String? ident;
      if (cur is NamedArgument) {
        ident = cur.name.lexeme;
      } else if (cur is VariableDeclaration) {
        ident = cur.name.lexeme;
      } else if (cur is MethodDeclaration) {
        ident = cur.name.lexeme;
      } else if (cur is FunctionDeclaration) {
        ident = cur.name.lexeme;
      } else if (cur is AssignmentExpression) {
        final left = cur.leftHandSide;
        if (left is SimpleIdentifier) {
          ident = left.name;
        } else if (left is PrefixedIdentifier) {
          ident = left.identifier.name;
        } else if (left is PropertyAccess) {
          ident = left.propertyName.name;
        }
      }
      if (ident != null) {
        final lower = ident.toLowerCase();
        if (_isCriticalIdentifier(lower)) return true;
        if (isTheme && lower == 'huespectrumcolors') return true;
      }
      cur = cur.parent;
      depth++;
    }
    return false;
  }

  static bool _isCriticalIdentifier(String lower) =>
      lower.contains('err') ||
      lower.contains('danger') ||
      lower.contains('destructive') ||
      lower.contains('critical') ||
      lower.contains('fatal') ||
      lower.contains('alert');

  /// Calibrated RGB/HSL predicate matching aggressive/vivid red hues while
  /// allowing Bistre's archival sealing-wax (`#8E291A`, `#7D2D1B`, `#E87F6D`)
  /// and warm amber (`#E5965A`) tokens with zero false positives.
  static bool isAggressiveRedArgb(int a, int r, int g, int b) {
    if (a < 0x40) return false;
    final rf = r / 255.0;
    final gf = g / 255.0;
    final bf = b / 255.0;
    final maxC = rf > gf ? (rf > bf ? rf : bf) : (gf > bf ? gf : bf);
    final minC = rf < gf ? (rf < bf ? rf : bf) : (gf < bf ? gf : bf);
    final delta = maxC - minC;
    if (delta <= 1e-9) return false;
    final lightness = 0.5 * (maxC + minC);
    final denom = 1.0 - (2.0 * lightness - 1.0).abs();
    if (denom <= 1e-9) return false;
    final saturation = delta / denom;
    double hue;
    if ((maxC - rf).abs() <= 1e-9) {
      hue = 60.0 * (((gf - bf) / delta) % 6.0);
    } else if ((maxC - gf).abs() <= 1e-9) {
      hue = 60.0 * (((bf - rf) / delta) + 2.0);
    } else {
      hue = 60.0 * (((rf - gf) / delta) + 4.0);
    }
    if (hue < 0.0) hue += 360.0;
    final inRedHue = hue <= 14.0 || hue >= 342.0;
    final redLead = r - (g > b ? g : b);
    return inRedHue &&
        r >= 170 &&
        redLead >= 120 &&
        saturation >= 0.62 &&
        lightness >= 0.30 &&
        lightness <= 0.68;
  }

  /// Checks `Color(...)`, `Color.fromARGB(...)`, and `Color.fromRGBO(...)` calls.
  static bool isCallViolation(
    AstNode node,
    ArgumentList args, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final target = extractCallTarget(node, prefixes);
    if (target == null || target.typeName != 'Color') return false;
    if (isCriticalOrSpectrumContext(node, filePath: filePath)) return false;

    final argb = _extractArgb(target.ctorName, args);
    if (argb == null) return false;
    return isAggressiveRedArgb(argb.$1, argb.$2, argb.$3, argb.$4);
  }

  /// Checks `Colors.red` / `Colors.redAccent` member accesses.
  static bool isMemberViolation(
    AstNode node, {
    Set<String>? importPrefixes,
    String? filePath,
  }) {
    final prefixes = importPrefixes ?? collectImportPrefixes(node);
    final member = extractMemberAccess(node, prefixes);
    if (member == null) return false;
    if (member.typeName != 'Colors' ||
        !_forbiddenRedMembers.contains(member.memberName)) {
      return false;
    }
    return !isCriticalOrSpectrumContext(node, filePath: filePath);
  }

  static (int, int, int, int)? _extractArgb(
    String? ctorName,
    ArgumentList args,
  ) {
    final positional = <Expression>[
      for (final arg in args.arguments)
        if (arg is Expression) arg,
    ];
    if (ctorName == null && positional.length == 1) {
      final v = _intLiteral(positional[0]);
      if (v == null) return null;
      return ((v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF);
    }
    if (ctorName == 'fromARGB' && positional.length == 4) {
      final a = _intLiteral(positional[0]);
      final r = _intLiteral(positional[1]);
      final g = _intLiteral(positional[2]);
      final b = _intLiteral(positional[3]);
      if (a == null || r == null || g == null || b == null) return null;
      return (a & 0xFF, r & 0xFF, g & 0xFF, b & 0xFF);
    }
    if (ctorName == 'fromRGBO' && positional.length == 4) {
      final r = _intLiteral(positional[0]);
      final g = _intLiteral(positional[1]);
      final b = _intLiteral(positional[2]);
      final o = _numLiteral(positional[3]);
      if (r == null || g == null || b == null || o == null) return null;
      final a = (o.clamp(0.0, 1.0) * 255.0).round();
      return (a, r & 0xFF, g & 0xFF, b & 0xFF);
    }
    if (ctorName == 'from') {
      final a = _namedChannelByte(args, 'alpha');
      final r = _namedChannelByte(args, 'red');
      final g = _namedChannelByte(args, 'green');
      final b = _namedChannelByte(args, 'blue');
      if (a == null || r == null || g == null || b == null) return null;
      return (a, r, g, b);
    }
    return null;
  }

  static int? _namedChannelByte(ArgumentList args, String name) {
    for (final arg in args.arguments) {
      if (arg is NamedArgument && arg.name.lexeme == name) {
        final v = _numLiteral(arg.argumentExpression);
        if (v == null) return null;
        return (v.clamp(0.0, 1.0) * 255.0).round();
      }
    }
    return null;
  }

  static int? _intLiteral(Expression expr) {
    if (expr is IntegerLiteral) return expr.value;
    return null;
  }

  static double? _numLiteral(Expression expr) {
    if (expr is DoubleLiteral) return expr.value;
    if (expr is IntegerLiteral) return expr.value?.toDouble();
    return null;
  }
}

class _NonCriticalRedVisitor extends SimpleAstVisitor<void> {
  _NonCriticalRedVisitor(this.rule, this.filePath);

  final AnalysisRule rule;
  final String filePath;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (ForbidNonCriticalRedRule.isCallViolation(
      node,
      node.argumentList,
      filePath: filePath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (ForbidNonCriticalRedRule.isCallViolation(
      node,
      node.argumentList,
      filePath: filePath,
    )) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (ForbidNonCriticalRedRule.isMemberViolation(node, filePath: filePath)) {
      rule.reportAtNode(node);
    }
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (ForbidNonCriticalRedRule.isMemberViolation(node, filePath: filePath)) {
      rule.reportAtNode(node);
    }
  }
}
