import 'dart:io';

import 'bistre_guard.dart' show workspaceFiles;
import 'static_gates.dart' show isRustTestModule, rustProdPart;

/// One public symbol, production Dart file, or localization key with zero non-test callers.
class DeadSymbol {
  const DeadSymbol(this.kind, this.path, this.line, this.name);

  final String kind;
  final String path;
  final int line;
  final String name;

  String describe() =>
      '[$kind] $path:$line `$name` has zero production callers';
}

/// Scans the workspace for unused public Rust items (`pub fn`/`pub struct`/`pub enum`
/// outside FFI entrypoints), unused Dart production files/widgets in `apps/bistre_app/lib/`,
/// and unused non-diagnostic `L10nKey` enum entries.
List<DeadSymbol> scanDeadPublicSymbols(
  Directory repoRoot, {
  List<String>? files,
}) {
  final allFiles = files ?? workspaceFiles(repoRoot);
  final dead = <DeadSymbol>[];
  _scanUnusedRustPub(repoRoot, allFiles, dead);
  _scanUnusedDartProd(repoRoot, allFiles, dead);
  _scanUnusedL10nKeys(repoRoot, allFiles, dead);
  return dead;
}

void _scanUnusedRustPub(
  Directory repoRoot,
  List<String> files,
  List<DeadSymbol> dead,
) {
  final rustProdFiles = <String, String>{};
  final extraCallers = StringBuffer();
  for (final rel in files) {
    if (!rel.startsWith('crates/') || !rel.endsWith('.rs')) continue;
    if (rel.contains('frb_generated')) continue;
    if (rel.endsWith('/tests.rs') || isRustTestModule(repoRoot, rel)) continue;
    if (rel.contains('/tests/')) continue;
    final raw = File('${repoRoot.path}/$rel').readAsStringSync();
    if (rel.contains('/examples/')) {
      extraCallers.writeln(rustProdPart(raw));
      continue;
    }
    rustProdFiles[rel] = rustProdPart(raw);
  }
  final allProd = '${rustProdFiles.values.join('\n')}\n$extraCallers';

  final pubDecl = RegExp(
    r'^pub\s+(?:async\s+)?(?:unsafe\s+)?(?:fn|struct|enum)\s+([A-Za-z_][A-Za-z0-9_]*)\b',
    multiLine: true,
  );
  final tokenCounts = <String, int>{};
  for (final m in RegExp(r'\b[A-Za-z_][A-Za-z0-9_]*\b').allMatches(allProd)) {
    final tok = m.group(0)!;
    tokenCounts[tok] = (tokenCounts[tok] ?? 0) + 1;
  }

  const exemptNames = <String>{'main', 'new', 'default'};
  for (final entry in rustProdFiles.entries) {
    final rel = entry.key;
    if (rel.startsWith('crates/bistre-ffi/src/api/')) continue;
    final prod = entry.value;
    for (final m in pubDecl.allMatches(prod)) {
      final name = m.group(1)!;
      if (exemptNames.contains(name)) continue;
      if ((tokenCounts[name] ?? 0) <= 1) {
        final line = '\n'.allMatches(prod.substring(0, m.start)).length + 1;
        dead.add(DeadSymbol('dead-rust-pub', rel, line, name));
      }
    }
  }
}

/// Scans `apps/bistre_app/lib/` for zero-importer production Dart files and zero-caller
/// public widget classes (`extends StatelessWidget|StatefulWidget`).
void _scanUnusedDartProd(
  Directory repoRoot,
  List<String> files,
  List<DeadSymbol> dead,
) {
  final dartFiles = <String, String>{};
  for (final rel in files) {
    if (!rel.startsWith('apps/bistre_app/lib/') || !rel.endsWith('.dart')) {
      continue;
    }
    if (rel.endsWith('.g.dart') ||
        rel.contains('frb_generated') ||
        rel == 'apps/bistre_app/lib/bridge/api.dart' ||
        rel.startsWith('apps/bistre_app/lib/bridge/api/')) {
      continue;
    }
    dartFiles[rel] = File('${repoRoot.path}/$rel').readAsStringSync();
  }
  if (dartFiles.isEmpty) return;

  final corpus = dartFiles.values.join('\n');
  final partOfPattern = RegExp(r'^part of\s+', multiLine: true);
  final widgetDecl = RegExp(
    r'^class\s+([A-Z][A-Za-z0-9_]*)\s+extends\s+(?:StatelessWidget|StatefulWidget)\b',
    multiLine: true,
  );
  final identCounts = <String, int>{};
  for (final m in RegExp(r'\b[A-Z][A-Za-z0-9_]*\b').allMatches(corpus)) {
    final tok = m.group(0)!;
    identCounts[tok] = (identCounts[tok] ?? 0) + 1;
  }

  for (final entry in dartFiles.entries) {
    final rel = entry.key;
    final content = entry.value;
    if (rel == 'apps/bistre_app/lib/main.dart' ||
        rel == 'apps/bistre_app/lib/app/bistre_app.dart') {
      continue;
    }
    final basename = rel.split('/').last;
    if (!partOfPattern.hasMatch(content) && !corpus.contains(basename)) {
      dead.add(DeadSymbol('dead-dart-file', rel, 1, basename));
      continue;
    }
    for (final m in widgetDecl.allMatches(content)) {
      final name = m.group(1)!;
      if (name == 'BistreApp') continue;
      final selfHits = RegExp('\\b${RegExp.escape(name)}\\b')
          .allMatches(content)
          .length;
      final externalHits = (identCounts[name] ?? 0) - selfHits;
      if (externalHits > 0) continue;
      final prefix = content.substring(
        m.start > 80 ? m.start - 80 : 0,
        m.start,
      );
      final isStateful = m.group(0)!.contains('StatefulWidget');
      final minDeclHits = isStateful ? 4 : 2;
      if (prefix.contains('@visibleForTesting') && selfHits > minDeclHits) {
        continue;
      }
      final line = '\n'.allMatches(content.substring(0, m.start)).length + 1;
      dead.add(DeadSymbol('dead-dart-widget', rel, line, name));
    }
  }
}

void _scanUnusedL10nKeys(
  Directory repoRoot,
  List<String> files,
  List<DeadSymbol> dead,
) {
  const keysRel = 'apps/bistre_app/lib/l10n/l10n_keys.g.dart';
  final keysFile = File('${repoRoot.path}/$keysRel');
  if (!keysFile.existsSync()) return;

  final dartProd = StringBuffer();
  for (final rel in files) {
    if (!rel.startsWith('apps/bistre_app/lib/') || !rel.endsWith('.dart')) {
      continue;
    }
    if (rel.endsWith('.g.dart')) continue;
    dartProd.writeln(File('${repoRoot.path}/$rel').readAsStringSync());
  }
  final corpus = dartProd.toString();

  final usedEnums = <String>{
    for (final m in RegExp(
      r'\bL10nKey\s*\.\s*([a-z][A-Za-z0-9]*)\b',
    ).allMatches(corpus))
      m.group(1)!,
  };
  final usedLiterals = <String>{
    for (final m in RegExp(r'''['"]([a-z0-9_.-]+)['"]''').allMatches(corpus))
      m.group(1)!,
  };

  final keysText = keysFile.readAsStringSync();
  final entryPattern = RegExp(r"  ([a-z][A-Za-z0-9]*)\(\s*'([^']+)'");
  for (final m in entryPattern.allMatches(keysText)) {
    final enumName = m.group(1)!;
    final dotKey = m.group(2)!;
    if (dotKey.startsWith('diag.')) continue;
    final used = usedEnums.contains(enumName) || usedLiterals.contains(dotKey);
    if (!used) {
      final line = '\n'.allMatches(keysText.substring(0, m.start)).length + 1;
      dead.add(DeadSymbol('dead-l10n-key', keysRel, line, dotKey));
    }
  }
}
