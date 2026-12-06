import 'dart:io';

import 'bistre_guard.dart' show workspaceFiles;
import 'static_gates.dart' show isRustTestModule, rustProdPart;

/// One public symbol or localization key with zero non-test callers across the workspace.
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
/// outside FFI entrypoints) and unused non-diagnostic `L10nKey` enum entries.
List<DeadSymbol> scanDeadPublicSymbols(Directory repoRoot) {
  final files = workspaceFiles(repoRoot);
  final dead = <DeadSymbol>[];
  _scanUnusedRustPub(repoRoot, files, dead);
  _scanUnusedL10nKeys(repoRoot, files, dead);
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

  // Top-level public items in workspace crates (FFI API functions are invoked by FRB Dart).
  final pubDecl = RegExp(
    r'^pub\s+(?:async\s+)?(?:unsafe\s+)?(?:fn|struct|enum)\s+([A-Za-z_][A-Za-z0-9_]*)\b',
    multiLine: true,
  );
  // Count every whole-word mention across production Rust code once.
  final tokenCounts = <String, int>{};
  for (final m in RegExp(r'\b[A-Za-z_][A-Za-z0-9_]*\b').allMatches(allProd)) {
    final tok = m.group(0)!;
    tokenCounts[tok] = (tokenCounts[tok] ?? 0) + 1;
  }

  const exemptNames = <String>{'main', 'new', 'default'};
  for (final entry in rustProdFiles.entries) {
    final rel = entry.key;
    // FFI boundary functions/structs are called from Dart via frb_generated.
    if (rel.startsWith('crates/bistre-ffi/src/api/')) continue;
    final prod = entry.value;
    for (final m in pubDecl.allMatches(prod)) {
      final name = m.group(1)!;
      if (exemptNames.contains(name)) continue;
      // One mention is the declaration itself; <= 1 means zero callers anywhere in prod Rust.
      if ((tokenCounts[name] ?? 0) <= 1) {
        final line = '\n'.allMatches(prod.substring(0, m.start)).length + 1;
        dead.add(DeadSymbol('dead-rust-pub', rel, line, name));
      }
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

  // Single O(N) pass collecting all referenced L10nKey.<ident> names and quoted string
  // literals across production Dart code instead of running ~1,300 full-corpus regexes.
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
