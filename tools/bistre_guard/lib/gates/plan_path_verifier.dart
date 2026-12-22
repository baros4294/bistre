import 'dart:io';

/// MCP JSON-RPC method tokens that resemble `tools/...` paths but are protocol methods.
const Set<String> _mcpProtocolMethodTokens = <String>{
  'tools/list',
  'tools/call',
  'resources/list',
  'resources/read',
  'prompts/list',
  'prompts/get',
};

/// Verifies backticked repo paths and `just <recipe>` commands inside Markdown plans/ADRs (`A-062`).
List<String> verifyPlanDocuments(
  Directory repoRoot,
  List<File> planFiles, {
  bool checkRecipes = true,
}) {
  final errors = <String>[];
  final validRecipes = checkRecipes
      ? _parseJustRecipes(repoRoot)
      : const <String>{};
  final pathRe = RegExp(
    r'`((?:docs|crates|apps|tools|l10n|scripts|packaging|\.github|\.agents|\.guard)/[A-Za-z0-9_./\-]+)`',
  );
  final recipeRe = RegExp(r'`just\s+([a-z][a-z0-9_-]*)(?:\s[^`]*)?`');

  for (final file in planFiles) {
    if (!file.existsSync()) {
      errors.add('[plan-path] ${file.path}:1 plan file does not exist.');
      continue;
    }
    final rel = _displayPath(repoRoot, file);
    final rawText = file.readAsStringSync();
    if (_isSupersededAdr(rel, rawText)) continue;
    final lines = _stripFencedLines(rawText);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line == null) continue;
      for (final m in pathRe.allMatches(line)) {
        final rawPath = m.group(1)!;
        if (_mcpProtocolMethodTokens.contains(rawPath) ||
            _isPlaceholderOrBuildPath(rawPath)) {
          continue;
        }
        final cleaned = rawPath.endsWith('/')
            ? rawPath.substring(0, rawPath.length - 1)
            : rawPath;
        final candidate = '${repoRoot.path}/$cleaned';
        if (!File(candidate).existsSync() &&
            !Directory(candidate).existsSync()) {
          errors.add(
            '[plan-path] $rel:${i + 1} references nonexistent repo path `$rawPath`.',
          );
        }
      }
      if (checkRecipes && validRecipes.isNotEmpty) {
        for (final m in recipeRe.allMatches(line)) {
          final recipe = m.group(1)!;
          if (!validRecipes.contains(recipe)) {
            errors.add(
              '[plan-path] $rel:${i + 1} references nonexistent just recipe `just $recipe`.',
            );
          }
        }
      }
    }
  }
  return errors;
}

/// Collects default repository plan/architecture docs (`docs/adr/*.md`, `docs/specs/*.md`) when
/// `just verify-plan` is invoked without explicit file arguments.
List<File> defaultRepoPlanFiles(Directory repoRoot) {
  final out = <File>[];
  for (final sub in const <String>['docs/adr', 'docs/specs']) {
    final dir = Directory('${repoRoot.path}/$sub');
    if (!dir.existsSync()) continue;
    final items =
        dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.md'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    out.addAll(items);
  }
  return out;
}

Set<String> _parseJustRecipes(Directory repoRoot) {
  final justfile = File('${repoRoot.path}/justfile');
  if (!justfile.existsSync()) return const <String>{};
  final out = <String>{};
  final headerRe = RegExp(r'^([a-z_][a-z0-9_-]*)(?:\s+[^:]*)?:(?!=)');
  for (final line in justfile.readAsStringSync().split('\n')) {
    final m = headerRe.firstMatch(line);
    if (m != null) {
      out.add(m.group(1)!);
    }
  }
  return out;
}

bool _isSupersededAdr(String rel, String text) =>
    rel.startsWith('docs/adr/') &&
    RegExp(r'^- Status:\s*Superseded\b', multiLine: true).hasMatch(text);

List<String?> _stripFencedLines(String text) {
  final out = <String?>[];
  var inFence = false;
  for (final line in text.split('\n')) {
    if (line.trimLeft().startsWith('```')) {
      inFence = !inFence;
      out.add(null);
      continue;
    }
    out.add(inFence ? null : line);
  }
  return out;
}

bool _isPlaceholderOrBuildPath(String path) =>
    path.contains('*') ||
    path.contains('..') ||
    path.contains('<') ||
    path.contains('>') ||
    path.contains('{') ||
    path.contains('}') ||
    path.contains('/build/') ||
    path.startsWith('target/');

String _displayPath(Directory root, File file) {
  final rootPath = root.absolute.path.replaceAll('\\', '/');
  final filePath = file.absolute.path.replaceAll('\\', '/');
  if (filePath.startsWith('$rootPath/')) {
    return filePath.substring(rootPath.length + 1);
  }
  return filePath;
}

/// Verifies every `just <recipe>` command referenced in `AGENTS.md`, `.github/workflows/ci.yml`,
/// and `.github/scripts/ci_summary.py` exists in `justfile`.
List<String> verifyJustRecipeParity(Directory repoRoot) {
  final validRecipes = _parseJustRecipes(repoRoot);
  if (validRecipes.isEmpty) return const <String>[];
  final errors = <String>[];
  final cmdRe = RegExp(r'''(?:^|[\s`'"(\t])just\s+([a-z][a-z0-9_-]*)\b''');
  const targets = <String>[
    'AGENTS.md',
    '.github/workflows/ci.yml',
    '.github/scripts/ci_summary.py',
  ];
  for (final rel in targets) {
    final file = File('${repoRoot.path}/$rel');
    if (!file.existsSync()) continue;
    final lines = file.readAsStringSync().split('\n');
    for (var i = 0; i < lines.length; i++) {
      final trimmed = lines[i].trimLeft();
      if (trimmed.startsWith('#') && rel != 'AGENTS.md') continue;
      for (final m in cmdRe.allMatches(lines[i])) {
        final recipe = m.group(1)!;
        if (!validRecipes.contains(recipe)) {
          errors.add(
            '[just-parity] $rel:${i + 1} references nonexistent justfile recipe `just $recipe`.',
          );
        }
      }
    }
  }
  return errors;
}

/// CLI entrypoint for `bistre_guard verify-plan [plan.md ...]`.
int runVerifyPlanCli(Directory repoRoot, List<String> args) {
  final paths = args.skip(1).where((a) => !a.startsWith('--')).toList();
  final targets = paths.isEmpty
      ? defaultRepoPlanFiles(repoRoot)
      : <File>[
          for (final p in paths)
            File(p).isAbsolute ? File(p) : File('${repoRoot.path}/$p'),
        ];
  final errors = verifyPlanDocuments(repoRoot, targets);
  if (errors.isNotEmpty) {
    for (final err in errors) {
      stderr.writeln('PLAN ERROR: $err');
    }
    return 1;
  }
  stdout.writeln(
    'OK: verified ${targets.length} plan/architecture document(s) against repo paths and justfile recipes.',
  );
  return 0;
}
