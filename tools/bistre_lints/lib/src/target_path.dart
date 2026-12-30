import 'package:analyzer/analysis_rule/rule_context.dart';

/// Exact repo-relative allowlist of generated Dart files (never substring-matched).
const Set<String> exactGeneratedDartPaths = <String>{
  'apps/bistre_app/lib/l10n/l10n_catalogs.g.dart',
  'apps/bistre_app/lib/l10n/l10n_keys.g.dart',
};

String normalizedRulePath(RuleContext context) =>
    (context.currentUnit ?? context.definingUnit).file.path.replaceAll(
      '\\',
      '/',
    );

/// Extracts the repo-relative path suffix starting at `apps/` or `tools/` when present.
String repoRelativePath(String normalizedPath) {
  final appsIdx = normalizedPath.indexOf('/apps/bistre_app/');
  if (appsIdx >= 0) return normalizedPath.substring(appsIdx + 1);
  final toolsIdx = normalizedPath.indexOf('/tools/');
  if (toolsIdx >= 0) return normalizedPath.substring(toolsIdx + 1);
  return normalizedPath;
}

bool isGeneratedDartPath(String normalizedPath) =>
    exactGeneratedDartPaths.contains(repoRelativePath(normalizedPath));

/// True for hand-written Dart files under `apps/bistre_app/lib/`.
bool isBistreAppLib(RuleContext context) {
  if (!context.isInLibDir) return false;
  final path = normalizedRulePath(context);
  return path.contains('/apps/bistre_app/lib/') && !isGeneratedDartPath(path);
}

/// True for any non-generated Dart file under `apps/bistre_app/`.
bool isBistreAppFile(RuleContext context) {
  final path = normalizedRulePath(context);
  return path.contains('/apps/bistre_app/') && !isGeneratedDartPath(path);
}

/// True for hand-written Dart files under `apps/bistre_app/lib/design/`.
bool isBistreDesignLib(RuleContext context) {
  if (!isBistreAppLib(context)) return false;
  return normalizedRulePath(context).contains('/apps/bistre_app/lib/design/');
}

/// True for hand-written Dart files under `apps/bistre_app/lib/features/`.
bool isBistreFeaturesLib(RuleContext context) {
  if (!isBistreAppLib(context)) return false;
  return normalizedRulePath(context).contains('/apps/bistre_app/lib/features/');
}

/// True for hand-written Dart files under `apps/bistre_app/lib/features/settings/`.
bool isBistreSettingsLib(RuleContext context) {
  if (!isBistreAppLib(context)) return false;
  return normalizedRulePath(context)
      .contains('/apps/bistre_app/lib/features/settings/');
}

/// True for non-generated Dart files under `apps/bistre_app/` or `tools/`
/// (excluding guard test fixtures that embed intentional bad snippets).
bool isCatchEnforcedFile(RuleContext context) {
  final path = normalizedRulePath(context);
  if (isGeneratedDartPath(path)) return false;
  if (path.contains('/tools/bistre_lints/test/')) return false;
  return path.contains('/apps/bistre_app/') || path.contains('/tools/');
}

/// True for non-generated Dart test files under `apps/bistre_app/test/` or `tools/`
/// (excluding guard/lint self-tests that embed intentional bad snippets).
bool isBistreTestFile(RuleContext context) {
  final path = normalizedRulePath(context);
  if (isGeneratedDartPath(path)) return false;
  if (path.contains('/tools/bistre_lints/test/')) return false;
  return path.contains('/apps/bistre_app/test/') ||
      (path.contains('/tools/') && path.endsWith('_test.dart'));
}

/// True for `apps/bistre_app/lib/design/theme/bistre_theme.dart`.
bool isThemeFile(RuleContext context) =>
    normalizedRulePath(context).endsWith('/lib/design/theme/bistre_theme.dart');

/// True for `apps/bistre_app/lib/design/theme/bistre_theme_metrics.dart`.
bool isThemeMetricsPath(String normalizedPath) =>
    normalizedPath.endsWith('/lib/design/theme/bistre_theme_metrics.dart');

/// True for `apps/bistre_app/lib/design/theme/bistre_theme_metrics.dart`.
bool isThemeMetricsFile(RuleContext context) =>
    isThemeMetricsPath(normalizedRulePath(context));

/// True for `apps/bistre_app/lib/platform/desktop_window_bounds.dart`.
bool isWindowBoundsFile(RuleContext context) =>
    normalizedRulePath(context)
        .endsWith('/lib/platform/desktop_window_bounds.dart');
