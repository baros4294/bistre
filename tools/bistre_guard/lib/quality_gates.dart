import 'dart:io';

import 'generated_files.dart';
import 'static_gates.dart' show isRustTestModule, rustProdPart;

/// Structural engineering gates enforcing Ponytail minimalism, anti-God-Object
/// boundaries, non-vacuous tests, `shortcut:` format, and UI craft invariants.

/// Current Dart `part of` allowlist under `apps/bistre_app/lib/` (strictly shrinking;
/// no new `part of` files may be added to dodge modular boundaries, and stale/non-`part of`
/// entries hard-fail).
const Set<String> legacyPartOfAllowlist = <String>{
  'apps/bistre_app/lib/bridge/bistre_engine_gateway.dart',
  'apps/bistre_app/lib/bridge/bistre_engine_mapping.dart',
  'apps/bistre_app/lib/bridge/engine_harness_models.dart',
  'apps/bistre_app/lib/bridge/engine_usage_models.dart',
  'apps/bistre_app/lib/design/controls/bistre_settings_section.dart',
  'apps/bistre_app/lib/design/primitives/ink_primitive_painters.dart',
  'apps/bistre_app/lib/features/chat/composer/folio_composer_parts.dart',
  'apps/bistre_app/lib/features/chat/feed/folio_message_cards.dart',
  'apps/bistre_app/lib/features/chat/feed/folio_passage_item.dart',
  'apps/bistre_app/lib/features/chat/markdown/markdown_cards.dart',
  'apps/bistre_app/lib/features/chat/markdown/markdown_code_card.dart',
  'apps/bistre_app/lib/features/chat/markdown/markdown_inline_helpers.dart',
  'apps/bistre_app/lib/features/chat/timeline/activity_timeline_rows.dart',
  'apps/bistre_app/lib/features/settings/appearance/appearance_settings_rows.dart',
  'apps/bistre_app/lib/features/settings/providers/providers_settings_rows.dart',
  'apps/bistre_app/lib/features/settings/shell/settings_mobile.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_boot.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_catalog.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_chat.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_extras.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_library.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_media.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_navigation.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_runs.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_session.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_studio.dart',
  'apps/bistre_app/lib/features/shell/controller/folio_controller_threads.dart',
  'apps/bistre_app/lib/features/shell/controller/ui_display_prefs.dart',
  'apps/bistre_app/lib/features/shell/screen/folio_shell_parts.dart',
  'apps/bistre_app/lib/features/sidebar/folio_sidebar_projects.dart',
  'apps/bistre_app/lib/features/sidebar/folio_sidebar_rows.dart',
  'apps/bistre_app/lib/platform/desktop_host_helpers.dart',
};

/// Strict non-growth ratchet for `FolioController` total lines across all its parts.
const int maxFolioControllerLines = 8100;

/// Strict non-growth ratchet for `EngineClient` RPC trait methods.
const int maxEngineClientMethods = 148;

void runQualityGates(
  Directory repoRoot,
  List<String> files,
  List<String> errors,
) {
  checkArchitectureSprawl(repoRoot, files, errors);
  checkTestStrength(repoRoot, files, errors);
  checkShortcutComments(repoRoot, files, errors);
  checkExtendedErrorSilencing(repoRoot, files, errors);
  checkSkillSupplyChain(repoRoot, files, errors);
}

/// 1. Prevent God-Object sprawl: ban new Dart `part of` escape hatches, fail on stale or
/// non-`part of` entries in [legacyPartOfAllowlist], and ratchet `FolioController` LOC and
/// `EngineClient` method count.
void checkArchitectureSprawl(
  Directory root,
  List<String> files,
  List<String> errors, {
  Set<String>? partOfAllowlistOverride,
  bool verifyAllowlistIntegrity = true,
}) {
  final allowlist = partOfAllowlistOverride ?? legacyPartOfAllowlist;
  var folioControllerLines = 0;
  final partOfDecl = RegExp(r'^part of\s+', multiLine: true);
  final actualPartOfFiles = <String>{};
  final fileSet = files.toSet();
  for (final rel in files) {
    if (!rel.startsWith('apps/bistre_app/lib/') || !rel.endsWith('.dart')) {
      continue;
    }
    if (isExactGeneratedFile(rel)) continue;
    final content = File('${root.path}/$rel').readAsStringSync();
    if (partOfDecl.hasMatch(content)) {
      actualPartOfFiles.add(rel);
      if (!allowlist.contains(rel)) {
        errors.add(
          '[sprawl] $rel:1 adds a new `part of` file; extract a standalone class or notifier instead.',
        );
      }
    }
    if (rel.startsWith(
      'apps/bistre_app/lib/features/shell/controller/folio_controller',
    )) {
      folioControllerLines += '\n'.allMatches(content).length;
    }
  }
  // Verify allowlist entries exist and are actually `part of` when scanning a real app tree
  // (or whenever an explicit override is passed in unit tests).
  final isFullAppTree =
      partOfAllowlistOverride != null ||
      fileSet.contains('apps/bistre_app/lib/main.dart');
  if (verifyAllowlistIntegrity && isFullAppTree) {
    for (final allowed in allowlist) {
      final f = File('${root.path}/$allowed');
      if (!f.existsSync()) {
        errors.add(
          '[sprawl] $allowed:1 legacyPartOfAllowlist entry does not exist on disk; remove stale entry.',
        );
      } else if (!actualPartOfFiles.contains(allowed)) {
        errors.add(
          '[sprawl] $allowed:1 legacyPartOfAllowlist entry is not a `part of` file; remove stale entry.',
        );
      }
    }
  }
  if (folioControllerLines > maxFolioControllerLines) {
    errors.add(
      '[sprawl] FolioController totals $folioControllerLines lines (> $maxFolioControllerLines ratchet); extract domain state into a separate controller.',
    );
  }

  final clientFile = File(
    '${root.path}/crates/bistre-core/src/engine/engine_client.rs',
  );
  if (clientFile.existsSync()) {
    final text = clientFile.readAsStringSync();
    final methods = RegExp(
      r'^\s*fn\s+[a-z_]',
      multiLine: true,
    ).allMatches(text).length;
    if (methods > maxEngineClientMethods) {
      errors.add(
        '[sprawl] EngineClient defines $methods trait methods (> $maxEngineClientMethods ratchet); group related commands into a typed request struct.',
      );
    }
  }
}

/// 2. Anti-test-gaming: reject tautological assertions (`expect(true, isTrue)`,
/// `assert!(true)`, literal self-comparisons).
void checkTestStrength(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final dartTautology = RegExp(
    r'\bexpect\s*\(\s*(?:true\s*,\s*(?:isTrue|true)|false\s*,\s*(?:isFalse|false))\s*[,)]',
  );
  final rustTautology = RegExp(
    r'\bassert!\s*\(\s*true\s*[,)]|\bassert_eq!\s*\(\s*(?:true\s*,\s*true|false\s*,\s*false)\s*[,)]',
  );
  for (final rel in files) {
    if (rel.startsWith('tools/bistre_guard/test/')) continue;
    if (rel.endsWith('_test.dart')) {
      final text = File('${root.path}/$rel').readAsStringSync();
      for (final m in dartTautology.allMatches(text)) {
        final line = '\n'.allMatches(text.substring(0, m.start)).length + 1;
        errors.add(
          '[weak-test] $rel:$line contains a tautological assertion `${m.group(0)}`; assert observable behavior.',
        );
      }
    } else if (rel.startsWith('crates/') && rel.endsWith('.rs')) {
      final text = File('${root.path}/$rel').readAsStringSync();
      for (final m in rustTautology.allMatches(text)) {
        final line = '\n'.allMatches(text.substring(0, m.start)).length + 1;
        errors.add(
          '[weak-test] $rel:$line contains a tautological assertion `${m.group(0)}`; assert observable behavior.',
        );
      }
    }
  }
}

/// 3. Ponytail `shortcut:` comment contract: every `shortcut:` marker must state
/// both a limit and an upgrade trigger (`shortcut: <limit>, <when to upgrade>`).
void checkShortcutComments(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final shortcutComment = RegExp(r'(?://|#)\s*shortcut:(.*)$');
  for (final rel in files) {
    if (!rel.endsWith('.rs') && !rel.endsWith('.dart')) continue;
    if (rel.startsWith('tools/bistre_guard/test/')) continue;
    final lines = File('${root.path}/$rel').readAsStringSync().split('\n');
    for (var i = 0; i < lines.length; i++) {
      final m = shortcutComment.firstMatch(lines[i]);
      if (m == null) continue;
      final body = m.group(1)!.trim();
      final comma = body.indexOf(',');
      if (comma <= 0 ||
          body.substring(0, comma).trim().isEmpty ||
          body.substring(comma + 1).trim().isEmpty) {
        errors.add(
          '[shortcut] $rel:${i + 1} must use `shortcut: <limit>, <when to upgrade>`.',
        );
      }
    }
  }
}

/// 4. Extended Rust error-silencing gate: block `.unwrap_or(` / `.unwrap_or_else(`
/// on critical storage, vault, and fail-closed policy calls in production Rust.
void checkExtendedErrorSilencing(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final silencedUnwrapOr = RegExp(
    r'(?:storage|vault)\s*\.\s*\w+\([^();{}?]*\)\s*\.unwrap_or(?:_else)?\s*\('
    r'|(?:load_tool_permissions|load_provider_overrides|context_exclusion::load)\([^();{}?]*\)\s*\.unwrap_or(?:_else)?\s*\(',
    dotAll: true,
  );
  for (final rel in files) {
    if (!rel.startsWith('crates/') || !rel.endsWith('.rs')) continue;
    if (isExactGeneratedFile(rel)) continue;
    if (rel.endsWith('/tests.rs') || isRustTestModule(root, rel)) continue;
    final prod = rustProdPart(File('${root.path}/$rel').readAsStringSync());
    for (final m in silencedUnwrapOr.allMatches(prod)) {
      final line = '\n'.allMatches(prod.substring(0, m.start)).length + 1;
      errors.add(
        '[error-silencing] $rel:$line masks a storage/vault/policy error with unwrap_or; propagate or log a DiagnosticKey.',
      );
    }
  }
}

/// 5. Skill supply-chain hygiene: reject remote pipe-to-shell or remote SKILL.md
/// auto-fetch instructions inside repository skills.
void checkSkillSupplyChain(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final remoteExec = RegExp(
    r'(?:curl|wget)\s+[^|\n]*\|\s*(?:sh|bash|zsh|pwsh|powershell)'
    r'|https?://[^\s)]+/SKILL\.md',
    caseSensitive: false,
  );
  for (final rel in files) {
    if (!rel.endsWith('/SKILL.md')) continue;
    if (!rel.startsWith('.agents/skills/')) {
      continue;
    }
    final lines = File('${root.path}/$rel').readAsStringSync().split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (remoteExec.hasMatch(lines[i])) {
        errors.add(
          '[skill-security] $rel:${i + 1} references remote shell execution or remote SKILL.md fetch; keep skills repo-local and reviewed.',
        );
      }
    }
  }
}
