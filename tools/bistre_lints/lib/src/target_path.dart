/// Exact repo-relative allowlist of generated Dart files (never substring-matched).
const Set<String> exactGeneratedDartPaths = <String>{
  'apps/bistre_app/lib/l10n/l10n_catalogs.g.dart',
  'apps/bistre_app/lib/l10n/l10n_keys.g.dart',
};

String normalizePath(String path) => path.replaceAll('\\', '/');

/// Extracts the repo-relative path suffix starting at `apps/` or `tools/` when present.
String repoRelativePath(String path) {
  final norm = normalizePath(path);
  final appsIdx = norm.indexOf('/apps/bistre_app/');
  if (appsIdx >= 0) return norm.substring(appsIdx + 1);
  if (norm.startsWith('apps/bistre_app/')) return norm;
  final toolsIdx = norm.indexOf('/tools/');
  if (toolsIdx >= 0) return norm.substring(toolsIdx + 1);
  if (norm.startsWith('tools/')) return norm;
  return norm;
}

bool isGeneratedDartPath(String path) =>
    exactGeneratedDartPaths.contains(repoRelativePath(path));

/// True for hand-written Dart files under `apps/bistre_app/lib/`.
bool isBistreAppLibPath(String path) {
  final rel = repoRelativePath(path);
  return rel.startsWith('apps/bistre_app/lib/') && !isGeneratedDartPath(rel);
}

/// True for any non-generated Dart file under `apps/bistre_app/`.
bool isBistreAppFilePath(String path) {
  final rel = repoRelativePath(path);
  return rel.startsWith('apps/bistre_app/') && !isGeneratedDartPath(rel);
}

/// True for hand-written Dart files under `apps/bistre_app/lib/design/`.
bool isBistreDesignLibPath(String path) =>
    isBistreAppLibPath(path) &&
    repoRelativePath(path).startsWith('apps/bistre_app/lib/design/');

/// True for hand-written Dart files under `apps/bistre_app/lib/features/settings/`.
bool isBistreSettingsLibPath(String path) =>
    isBistreAppLibPath(path) &&
    repoRelativePath(path).startsWith('apps/bistre_app/lib/features/settings/');

/// True for non-generated Dart files under `apps/bistre_app/` or `tools/`
/// (excluding guard test fixtures that embed intentional bad snippets).
bool isCatchEnforcedPath(String path) {
  final rel = repoRelativePath(path);
  if (isGeneratedDartPath(rel)) return false;
  if (rel.startsWith('tools/bistre_lints/test/')) return false;
  return rel.startsWith('apps/bistre_app/') || rel.startsWith('tools/');
}
