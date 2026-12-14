import 'dart:io';

import 'bistre_guard.dart' show workspaceFiles;
import 'generated_files.dart';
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
/// outside FFI entrypoints), unused Dart production files/classes in `apps/bistre_app/lib/`,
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
    if (isExactGeneratedFile(rel)) continue;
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

/// Scans `apps/bistre_app/lib/` for:
/// 1. Zero-importer production Dart files (excluding self-matches — a file mentioning its
///    own basename in a comment/string never masks it as imported!).
/// 2. Zero-caller public Dart classes (both widgets AND non-widget classes).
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
    if (isExactGeneratedFile(rel)) continue;
    dartFiles[rel] = File('${repoRoot.path}/$rel').readAsStringSync();
  }
  if (dartFiles.isEmpty) return;

  final corpus = dartFiles.values.join('\n');
  final partOfPattern = RegExp(r'^part of\s+', multiLine: true);
  final directivePattern = RegExp(
    r'''^(?:import|export|part)\s+['"]([^'"]+)['"]''',
    multiLine: true,
  );
  final classDecl = RegExp(
    r'^(?:(?:abstract|base|final|interface|sealed|mixin)\s+)*class\s+([A-Z][A-Za-z0-9_]*)\b([^\n{]*)',
    multiLine: true,
  );

  // Map referenced basename -> set of files that import/export/part it (never self).
  final referencedBy = <String, Set<String>>{};
  for (final entry in dartFiles.entries) {
    for (final m in directivePattern.allMatches(entry.value)) {
      final uri = m.group(1)!;
      final base = uri.split('/').last;
      referencedBy.putIfAbsent(base, () => <String>{}).add(entry.key);
    }
  }

  final identCounts = <String, int>{};
  for (final m in RegExp(r'\b[A-Z][A-Za-z0-9_]*\b').allMatches(corpus)) {
    final tok = m.group(0)!;
    identCounts[tok] = (identCounts[tok] ?? 0) + 1;
  }

  for (final entry in dartFiles.entries) {
    final rel = entry.key;
    final content = entry.value;
    if (rel == 'apps/bistre_app/lib/main.dart') {
      continue;
    }
    final basename = rel.split('/').last;
    final importers = referencedBy[basename];
    final hasExternalImporter =
        importers != null && importers.any((other) => other != rel);
    if (!partOfPattern.hasMatch(content) && !hasExternalImporter) {
      dead.add(DeadSymbol('dead-dart-file', rel, 1, basename));
      continue;
    }

    for (final m in classDecl.allMatches(content)) {
      final name = m.group(1)!;
      if (name == 'BistreApp') continue;
      final headerRest = m.group(2) ?? '';
      final isWidget = RegExp(
        r'\bextends\s+(?:StatelessWidget|StatefulWidget)\b',
      ).hasMatch(headerRest);
      final selfHits = RegExp('\\b${RegExp.escape(name)}\\b')
          .allMatches(content)
          .length;
      final externalHits = (identCounts[name] ?? 0) - selfHits;
      if (externalHits > 0) continue;

      if (isWidget) {
        final prefix = content.substring(
          m.start > 80 ? m.start - 80 : 0,
          m.start,
        );
        final isStateful = headerRest.contains('StatefulWidget');
        final minDeclHits = isStateful ? 4 : 2;
        if (prefix.contains('@visibleForTesting') && selfHits > minDeclHits) {
          continue;
        }
        final line = '\n'.allMatches(content.substring(0, m.start)).length + 1;
        dead.add(DeadSymbol('dead-dart-widget', rel, line, name));
      } else {
        // Non-widget class: dead if never referenced outside its own class body in this file.
        final outsideBodyHits = _countReferencesOutsideClassBody(
          content,
          m.start,
          m.end,
          name,
        );
        if (outsideBodyHits == 0) {
          final line =
              '\n'.allMatches(content.substring(0, m.start)).length + 1;
          dead.add(DeadSymbol('dead-dart-class', rel, line, name));
        }
      }
    }
  }
}

int _countReferencesOutsideClassBody(
  String content,
  int declStart,
  int declEnd,
  String className,
) {
  final openBrace = content.indexOf('{', declEnd);
  if (openBrace < 0) return 0;
  var depth = 0;
  var bodyEnd = content.length;
  var inSingleLineComment = false;
  var inString = false;
  var quoteChar = 0;
  for (var i = openBrace; i < content.length; i++) {
    final cu = content.codeUnitAt(i);
    if (inSingleLineComment) {
      if (cu == 0x0A) inSingleLineComment = false;
      continue;
    }
    if (inString) {
      if (cu == 0x5C) {
        i++;
        continue;
      }
      if (cu == quoteChar) inString = false;
      continue;
    }
    if (cu == 0x2F &&
        i + 1 < content.length &&
        content.codeUnitAt(i + 1) == 0x2F) {
      inSingleLineComment = true;
      i++;
      continue;
    }
    if (cu == 0x27 || cu == 0x22) {
      inString = true;
      quoteChar = cu;
      continue;
    }
    if (cu == 0x7B) depth++;
    if (cu == 0x7D) {
      depth--;
      if (depth == 0) {
        bodyEnd = i + 1;
        break;
      }
    }
  }
  final outside =
      '${content.substring(0, declStart)}\n${content.substring(bodyEnd)}';
  return RegExp('\\b${RegExp.escape(className)}\\b').allMatches(outside).length;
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
    if (isExactGeneratedFile(rel)) continue;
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
