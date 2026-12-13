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

/// True for non-generated Dart files under `apps/bistre_app/` or `tools/`
/// (excluding guard test fixtures that embed intentional bad snippets).
bool isCatchEnforcedFile(RuleContext context) {
  final path = _normalizedPath(context);
  if (_isGeneratedDart(path)) return false;
  if (path.contains('/tools/bistre_guard/test/')) return false;
  if (path.contains('/tools/bistre_lints/test/')) return false;
  return path.contains('/apps/bistre_app/') || path.contains('/tools/');
}

/// True for `apps/bistre_app/lib/design/bistre_theme.dart` or its perceptual color solver modules.
bool isThemeFile(RuleContext context) {
  final p = _normalizedPath(context);
  return p.endsWith('/lib/design/bistre_theme.dart') ||
      p.endsWith('/lib/design/bistre_perceptual_color.dart') ||
      p.endsWith('/lib/design/bistre_palette_solver.dart');
}

/// True for `apps/bistre_app/lib/platform/desktop_window_bounds.dart`.
bool isWindowBoundsFile(RuleContext context) =>
    _normalizedPath(context)
        .endsWith('/lib/platform/desktop_window_bounds.dart');
