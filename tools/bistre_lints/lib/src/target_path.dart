import 'package:analyzer/analysis_rule/rule_context.dart';

String _normalizedPath(RuleContext context) =>
    context.definingUnit.file.path.replaceAll('\\', '/');

bool _isGeneratedDart(String path) =>
    path.endsWith('.g.dart') ||
    path.contains('frb_generated') ||
    path.endsWith('/lib/bridge/api.dart') ||
    path.contains('/lib/bridge/api/');

/// True for hand-written Dart files under `apps/bistre_app/lib/`.
bool isBistreAppLib(RuleContext context) {
  if (!context.isInLibDir) return false;
  final path = _normalizedPath(context);
  return path.contains('/apps/bistre_app/lib/') && !_isGeneratedDart(path);
}

/// True for any non-generated Dart file under `apps/bistre_app/`.
bool isBistreAppFile(RuleContext context) {
  final path = _normalizedPath(context);
  return path.contains('/apps/bistre_app/') && !_isGeneratedDart(path);
}

/// True for hand-written Dart files under `apps/bistre_app/lib/design/`.
bool isBistreDesignLib(RuleContext context) {
  if (!isBistreAppLib(context)) return false;
  return _normalizedPath(context).contains('/apps/bistre_app/lib/design/');
}

/// True for non-generated Dart files under `apps/bistre_app/lib/` or `tools/`
/// (excluding guard test fixtures that embed intentional bad snippets).
bool isCatchEnforcedFile(RuleContext context) {
  final path = _normalizedPath(context);
  if (_isGeneratedDart(path)) return false;
  if (path.contains('/tools/bistre_guard/test/')) return false;
  if (path.contains('/tools/bistre_lints/test/')) return false;
  return path.contains('/apps/bistre_app/lib/') || path.contains('/tools/');
}

/// True for `apps/bistre_app/lib/design/bistre_theme.dart`.
bool isThemeFile(RuleContext context) =>
    _normalizedPath(context).endsWith('/lib/design/bistre_theme.dart');
