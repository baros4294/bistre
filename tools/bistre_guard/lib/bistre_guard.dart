import 'dart:io';

import 'package:bistre_i18n/bistre_i18n.dart';

import 'generated_files.dart';
import 'guard_violation.dart';
import 'ledger.dart' show listWorkspaceFiles;
import 'policy_lock.dart';
import 'rust_ast_gate.dart';
import 'rust_static_perf_gates.dart' show hasNestedCfgAttrBypass;
import 'static_gates.dart';

/// Aggregated report from all Bistre repository rigor checks.
class GuardResult {
  GuardResult(this.errors, {List<GuardViolation>? violations})
    : violations =
          violations ??
          <GuardViolation>[
            for (final err in errors) GuardViolation.fromLegacyError(err),
          ];

  final List<String> errors;
  final List<GuardViolation> violations;
  bool get isValid => errors.isEmpty && violations.isEmpty;
}

/// Canonical 10 Ink Primitives budget locked by `docs/design.md` & `ADR-0011`.
const Set<String> canonicalInkPrimitives = <String>{
  'BistreScaffold',
  'FolioSurface',
  'InkText',
  'EngravedButton',
  'WaxSealBadge',
  'QuillInput',
  'FolioDivider',
  'InkChip',
  'FolioOverlay',
  'EngravedIcon',
};

const Set<String> _forbiddenFlutterDeps = <String>{
  'material_ui',
  'cupertino_ui',
  'flutter_localizations',
  'google_fonts',
  'provider',
  'riverpod',
  'flutter_riverpod',
  'bloc',
  'flutter_bloc',
  'get',
  'mobx',
  'http',
  'dio',
  'sqflite',
  'sqlite3',
  'drift',
};

/// Workspace files (tracked + untracked-not-ignored) currently present on disk, falling back
/// to a filtered walk outside git.
List<String> workspaceFiles(Directory repoRoot) {
  try {
    return listWorkspaceFiles(repoRoot)
        .where((rel) => File('${repoRoot.path}/$rel').existsSync())
        .toList();
  } on Object {
    return <String>[
      for (final e in repoRoot.listSync(recursive: true))
        if (e is File && !_isIgnoredBuildPath(_relativePath(repoRoot, e)))
          _relativePath(repoRoot, e),
    ]..sort();
  }
}

/// Runs the complete mechanical anti-slop, policy-lock, syn AST, i18n, doc-integrity,
/// version-sync, monotonic-ratchet, and CI-security suite.
GuardResult runRepoGuards(
  Directory repoRoot, {
  List<String>? files,
  bool includePolicyLock = true,
  bool includeRustAst = true,
  bool includeI18n = true,
}) {
  final errors = <String>[];
  final violations = <GuardViolation>[];
  final tracked = files ?? workspaceFiles(repoRoot);
  final lock = loadPolicyLock(repoRoot);
  final legacyHygieneAllowlist = readLegacyHygieneAllowlist(lock);
  final maxDocsBytesOverride = lock?['ratchets'] is Map<String, dynamic>
      ? (lock!['ratchets'] as Map<String, dynamic>)['max_docs_total_bytes']
            as int?
      : null;
  if (includePolicyLock) {
    checkPolicyLock(repoRoot, tracked, errors);
  }
  checkMonotonicRatchets(repoRoot, tracked, errors);
  checkGeneratedFileHeaders(repoRoot, tracked, errors);
  runStaticGates(
    repoRoot,
    tracked,
    errors,
    legacyHygieneAllowlist: legacyHygieneAllowlist,
    maxDocsBytesOverride: maxDocsBytesOverride,
  );
  checkMarkdownLinks(repoRoot, errors);
  checkDocPathsAndIndexes(repoRoot, errors);
  checkCodeHygiene(repoRoot, errors, files: tracked);
  checkToolchainAndVersionSync(repoRoot, errors);
  checkWorkflowSecurity(repoRoot, errors);
  if (includeI18n) {
    checkI18nInGuard(repoRoot, errors);
  }
  for (final e in errors) {
    violations.add(GuardViolation.fromLegacyError(e));
  }
  if (includeRustAst) {
    final astViolations = runRustAstGate(repoRoot, tracked);
    for (final v in astViolations) {
      violations.add(v);
      errors.add(v.formatHuman());
    }
  }
  return GuardResult(errors, violations: violations);
}

/// Runs `bistre_i18n` catalog, Rust `DiagnosticKey` parity, and generated-asset sync checks in-process.
void checkI18nInGuard(Directory repoRoot, List<String> errors) {
  final catalogDir = Directory('${repoRoot.path}/l10n/catalog');
  if (!catalogDir.existsSync()) return;
  final res = validateCatalogDirectory(
    catalogDir,
    rustProtocolFile: File(
      '${repoRoot.path}/crates/bistre-protocol/src/lib.rs',
    ),
    dartOutFile: File(
      '${repoRoot.path}/apps/bistre_app/lib/l10n/l10n_keys.g.dart',
    ),
    assetOutDir: Directory('${repoRoot.path}/apps/bistre_app/assets/l10n'),
  );
  for (final err in res.errors) {
    errors.add(err.startsWith('[') ? err : '[i18n] $err');
  }
}

/// Fast staged-blob hygiene check used by `.githooks/pre-commit` on materialized staged files.
void checkStagedBlobsHygiene(
  Directory stageRoot,
  List<String> stagedFiles,
  List<String> errors,
) {
  checkEncodingHygiene(stageRoot, stagedFiles, errors);
  checkSecretsAndArtifacts(stageRoot, stagedFiles, errors);
  checkProcessSpawnAndMmap(stageRoot, stagedFiles, errors);
  checkErrorSilencing(stageRoot, stagedFiles, errors);
  checkNoTestRetries(stageRoot, stagedFiles, errors);
  checkNoSilentRustSkips(stageRoot, stagedFiles, errors);
  checkCodeHygiene(
    stageRoot,
    errors,
    files: stagedFiles,
    checkWorkspaceManifests: false,
  );
}

/// 1. Verify every relative Markdown link in repository documentation resolves on disk.
void checkMarkdownLinks(Directory repoRoot, List<String> errors) {
  final mdFiles = _collectMarkdownFiles(repoRoot);
  final linkPattern = RegExp(r'!?\[[^\]]*\]\(([^)]+)\)');
  for (final file in mdFiles) {
    final relFile = _relativePath(repoRoot, file);
    final lines = _readLinesStripFencedCode(file);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line == null) continue;
      for (final match in linkPattern.allMatches(line)) {
        final rawTarget = match.group(1)!.trim();
        if (rawTarget.isEmpty ||
            rawTarget.startsWith('#') ||
            rawTarget.startsWith('http://') ||
            rawTarget.startsWith('https://') ||
            rawTarget.startsWith('mailto:')) {
          continue;
        }
        final targetPath = rawTarget.split('#').first.split('?').first.trim();
        if (targetPath.isEmpty) continue;
        final resolved = _resolveLinkTarget(file.parent, targetPath);
        if (!File(resolved).existsSync() && !Directory(resolved).existsSync()) {
          errors.add(
            '[doc-link] $relFile:${i + 1} broken relative link "$rawTarget"',
          );
        }
      }
    }
  }
}

/// 2. Verify Spec/ADR indexes in `AGENTS.md`, ADR template structure, concrete doc paths, and zero boilerplate.
void checkDocPathsAndIndexes(Directory repoRoot, List<String> errors) {
  final agentsFile = File('${repoRoot.path}/AGENTS.md');
  if (!agentsFile.existsSync()) {
    errors.add('[doc-index] Missing root AGENTS.md');
    return;
  }
  final agentsText = agentsFile.readAsStringSync();

  // Verify every docs/specs/*.md file on disk is indexed in AGENTS.md.
  final specsDir = Directory('${repoRoot.path}/docs/specs');
  if (specsDir.existsSync()) {
    final specs =
        specsDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.md'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final spec in specs) {
      final stem = spec.uri.pathSegments.last.replaceAll('.md', '');
      if (!agentsText.contains(stem)) {
        errors.add(
          '[doc-index] docs/specs/$stem.md is not indexed in AGENTS.md',
        );
      }
    }
  }

  // Verify every docs/adr/adr-*.md file is indexed in AGENTS.md and follows the ADR structure.
  final adrDir = Directory('${repoRoot.path}/docs/adr');
  if (adrDir.existsSync()) {
    final adrs =
        adrDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.md'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final adr in adrs) {
      final name = adr.uri.pathSegments.last;
      final idMatch = RegExp(r'^adr-(\d{4})-[a-z0-9-]+\.md$').firstMatch(name);
      if (idMatch == null) {
        errors.add('[doc-adr] docs/adr/$name must follow adr-nnnn-slug.md');
        continue;
      }
      final adrId = 'ADR-${idMatch.group(1)}';
      if (!agentsText.contains(adrId)) {
        errors.add('[doc-index] $adrId ($name) is not indexed in AGENTS.md');
      }
      final text = adr.readAsStringSync();
      for (final requiredSection in const <String>[
        '- Status:',
        '## Context',
        '## Decision',
        '## Rejected Alternatives',
        '## Consequences & Verification',
      ]) {
        if (!text.contains(requiredSection)) {
          errors.add(
            '[doc-adr] docs/adr/$name missing required section "$requiredSection"',
          );
        }
      }
    }
  }

  // Spec 00 must keep the implementation-status table (specs describe the target; this table
  // records what the code does today).
  final spec00 = File('${repoRoot.path}/docs/specs/00-architecture.md');
  if (spec00.existsSync() &&
      !spec00.readAsStringSync().contains('## 6. Implementation Status')) {
    errors.add(
      '[doc-status] docs/specs/00-architecture.md must keep "## 6. Implementation Status".',
    );
  }

  // Verify AGENTS.md explicitly requires documentation sync for latest changes.
  if (!agentsText.toLowerCase().contains('documentation') ||
      !agentsText.toLowerCase().contains('same change')) {
    errors.add(
      '[doc-policy] AGENTS.md must explicitly mandate updating docs in the same change.',
    );
  }

  // Verify concrete backticked repo paths inside high-authority docs and skills exist on disk.
  final checkedDocs = <String>[
    'AGENTS.md',
    'README.md',
    'CONTRIBUTING.md',
    'docs/STACK.md',
    'docs/design.md',
  ];
  final skillsRoot = Directory('${repoRoot.path}/.agents/skills');
  if (skillsRoot.existsSync()) {
    for (final entry in skillsRoot.listSync().whereType<Directory>()) {
      final sf = File('${entry.path}/SKILL.md');
      if (sf.existsSync()) {
        checkedDocs.add(_relativePath(repoRoot, sf));
      }
    }
  }
  final pathSpanPattern = RegExp(
    r'`((?:docs|crates|apps|tools|l10n|scripts|\.github|\.agents)/[A-Za-z0-9_./\-]+)`',
  );
  for (final rel in checkedDocs) {
    final f = File('${repoRoot.path}/$rel');
    if (!f.existsSync()) continue;
    final lines = _readLinesStripFencedCode(f);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line == null) continue;
      for (final m in pathSpanPattern.allMatches(line)) {
        final rawPath = m.group(1)!;
        if (_isSymbolicOrBuildPath(rawPath)) continue;
        final cleaned = rawPath.endsWith('/')
            ? rawPath.substring(0, rawPath.length - 1)
            : rawPath;
        final candidate = '${repoRoot.path}/$cleaned';
        if (!File(candidate).existsSync() &&
            !Directory(candidate).existsSync()) {
          errors.add(
            '[doc-path] $rel:${i + 1} references nonexistent repo path `$rawPath`',
          );
        }
      }
    }
  }

  // Reject leftover Flutter/template boilerplate in README files.
  for (final rel in const <String>['README.md']) {
    final f = File('${repoRoot.path}/$rel');
    if (!f.existsSync()) continue;
    final text = f.readAsStringSync();
    for (final slop in const <String>[
      'A new Flutter project.',
      'This project is a starting point',
    ]) {
      if (text.contains(slop)) {
        errors.add(
          '[doc-slop] $rel contains leftover generator boilerplate: "$slop"',
        );
      }
    }
  }

  // Validate workspace agent skills under .agents/skills/*/SKILL.md carry valid YAML frontmatter.
  final skillsDir = Directory('${repoRoot.path}/.agents/skills');
  if (skillsDir.existsSync()) {
    for (final entry in skillsDir.listSync().whereType<Directory>()) {
      final skillFile = File('${entry.path}/SKILL.md');
      if (!skillFile.existsSync()) continue;
      final text = skillFile.readAsStringSync();
      final fmMatch = RegExp(r'^---\n([\s\S]*?)\n---').firstMatch(text);
      if (fmMatch == null ||
          !fmMatch.group(1)!.contains('name:') ||
          !fmMatch.group(1)!.contains('description:')) {
        errors.add(
          '[skill-hygiene] ${_relativePath(repoRoot, skillFile)} must start with YAML frontmatter containing `name:` and `description:`.',
        );
      }
    }
  }

  // Verify every registered bistre_lints rule is BOTH enabled in analysis_options.yaml
  // AND imported in tools/bistre_lints/test/bistre_lints_test.dart.
  final lintsDir = Directory('${repoRoot.path}/tools/bistre_lints/lib/src');
  final analysisOpts = File('${repoRoot.path}/analysis_options.yaml');
  final lintsTestFile = File(
    '${repoRoot.path}/tools/bistre_lints/test/bistre_lints_test.dart',
  );
  if (lintsDir.existsSync() && analysisOpts.existsSync()) {
    final optsText = analysisOpts.readAsStringSync();
    final testText = lintsTestFile.existsSync()
        ? lintsTestFile.readAsStringSync()
        : '';
    final ruleNamePattern = RegExp(r"'(bistre_[a-z0-9_]+)'");
    for (final entity in lintsDir.listSync().whereType<File>()) {
      if (!entity.path.endsWith('.dart')) continue;
      final m = ruleNamePattern.firstMatch(entity.readAsStringSync());
      if (m == null) continue;
      final ruleName = m.group(1)!;
      if (!RegExp(
        '^\\s+$ruleName:\\s*true\\b',
        multiLine: true,
      ).hasMatch(optsText)) {
        errors.add(
          '[lint-config] analysis_options.yaml does not enable registered rule `$ruleName`.',
        );
      }
      final fileName = entity.uri.pathSegments.last;
      if (lintsTestFile.existsSync() &&
          !testText.contains('package:bistre_lints/src/$fileName')) {
        errors.add(
          '[lint-config] tools/bistre_lints/test/bistre_lints_test.dart does not import and test `$fileName` (`$ruleName`).',
        );
      }
    }
  }
}

/// Audited Rust files permitted to use `#[expect(unsafe_code, reason = ...)]` with `// SAFETY:` shims.
const Set<String> auditedUnsafeFiles = <String>{
  'crates/bistre-crypto/src/lib.rs',
  'crates/bistre-crypto/src/containment.rs',
  'crates/bistre-crypto/src/pipe_identity.rs',
  'crates/bistre-daemon/src/main.rs',
  'crates/bistre-daemon/src/power_win32.rs',
  'crates/bistre-ffi/src/lib.rs',
};

/// 3. Verify anti-slop code hygiene, lint-bypass prevention, 10 Ink Primitives budget, and manifest hygiene.
void checkCodeHygiene(
  Directory repoRoot,
  List<String> errors, {
  List<String>? files,
  bool checkWorkspaceManifests = true,
}) {
  // Construct marker regex dynamically so this file does not match its own scan.
  final slopCommentPattern = RegExp(
    r'(?://|#|/\*)\s*\b('
    'TO'
    'DO|FIX'
    'ME|HA'
    'CK|XX'
    r'X)\b',
  );
  final forbiddenEnvBypass = const <String>[
    'AGENT_',
    'ALLOW_',
    'GATE_',
    'EDIT',
  ].join();
  final dartBypassPattern = RegExp(
    r'//\s*ignore(?:_for_file)?:(?:[^\n]*,\s*|\s*)(?:\btype\s*=\s*lint\b|\ball\b'
    r'|\bbistre_|\bdead_code\b|\bunused_element\b'
    r'|\bunused_field\b|\bunused_import\b|\bunused_local_variable\b'
    r'|\bunawaited_futures\b|\bdiscarded_futures\b|\bcancel_subscriptions\b'
    r'|\bclose_sinks\b|\bavoid_dynamic_calls\b|\bavoid_print\b'
    r'|\bdocument_ignores\b|\bunnecessary_ignore\b|\bunreachable_from_main\b'
    r'|\bliteral_only_boolean_expressions\b|\bno_duplicate_case_values\b'
    r'|\buse_build_context_synchronously\b)',
  );
  final rustBypassPattern = RegExp(
    r'#!?\[\s*(?:allow|expect)\s*\([^)]*(?:clippy::all\b|clippy::pedantic\b'
    r'|clippy::complexity\b'
    r'|\bwarnings\b|clippy::not_unsafe_ptr_arg_deref\b'
    r'|clippy::unwrap_used|clippy::expect_used'
    r'|clippy::panic|clippy::todo|clippy::unimplemented|clippy::exit'
    r'|clippy::mem_forget|\bdead_code\b|\bunused_imports\b|\bunused_variables\b'
    r'|\bunused_mut\b|\bunused_must_use\b|\bunused_assignments\b'
    r'|\bunreachable_code\b|\bunreachable_patterns\b|\bunreachable_pub\b)'
    r'|#!?\[\s*allow\s*\([^)]*(?:clippy::disallowed_methods\b'
    r'|clippy::too_many_lines\b|clippy::cognitive_complexity\b'
    r'|clippy::too_many_arguments\b)'
    r'|#!?\[\s*cfg_attr\s*\([^)]*,\s*(?:allow|expect)\s*\(',
  );
  final rustUnsafeAllowPattern = RegExp(
    r'#!?\[\s*allow\s*\([^)]*\bunsafe_code\b',
  );
  final rustUnsafeExpectPattern = RegExp(
    r'#!?\[\s*expect\s*\([^)]*\bunsafe_code\b',
  );
  // Narrow allowance ONLY for the single attribute directly above `pub mod frb_generated;`
  // in bistre-ffi/src/lib.rs (never spanning across earlier items).
  final frbModAttrPattern = RegExp(
    r'#\[allow\([^\]]*\)\]\s*pub\s+mod\s+frb_generated;',
  );

  const slopExts = <String>{
    '.rs', '.dart', '.kt', '.kts', '.cpp', '.cc', '.h', //
    '.sh', '.ps1', '.py', '.yml', '.yaml', '.iss', '.cmake',
  };

  for (final rel in files ?? workspaceFiles(repoRoot)) {
    if (_isIgnoredBuildPath(rel) || isExactGeneratedFile(rel)) {
      continue;
    }
    final dot = rel.lastIndexOf('.');
    final ext = dot < 0 ? '' : rel.substring(dot).toLowerCase();
    if (!slopExts.contains(ext) && rel != 'justfile') continue;

    final entity = File('${repoRoot.path}/$rel');
    if (!entity.existsSync()) continue;
    final content = entity.readAsStringSync();

    if (rel != 'tools/bistre_guard/lib/bistre_guard.dart' &&
        !rel.startsWith('tools/bistre_guard/test/') &&
        content.contains(forbiddenEnvBypass)) {
      errors.add(
        '[policy-lock] $rel:1 reintroduces permanently banned env-var gate bypass `$forbiddenEnvBypass`.',
      );
    }

    if (rel != 'tools/bistre_guard/lib/bistre_guard.dart' &&
        !rel.startsWith('tools/bistre_guard/test/') &&
        slopCommentPattern.hasMatch(content)) {
      final lines = content.split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (slopCommentPattern.hasMatch(lines[i])) {
          errors.add(
            '[code-slop] $rel:${i + 1} contains unresolved marker comment (resolve it before merging).',
          );
        }
      }
    }

    if (ext == '.dart' &&
        (rel.startsWith('apps/bistre_app/') || rel.startsWith('tools/')) &&
        !rel.startsWith('tools/bistre_guard/test/') &&
        !rel.startsWith('tools/bistre_lints/test/') &&
        dartBypassPattern.hasMatch(content)) {
      errors.add(
        '[lint-bypass] $rel suppresses a mandatory bistre_* or safety/dead-code Dart analyzer rule (or broad type=lint/all).',
      );
    }

    if (ext == '.rs' && !rel.startsWith('tools/bistre-lint-ast/src/tests.rs')) {
      final scannedRust = rel == 'crates/bistre-ffi/src/lib.rs'
          ? content.replaceFirst(frbModAttrPattern, 'pub mod frb_generated;')
          : content;
      if (rustBypassPattern.hasMatch(scannedRust) ||
          hasNestedCfgAttrBypass(scannedRust)) {
        errors.add(
          '[lint-bypass] $rel suppresses a forbidden Rust safety or dead-code lint (broad/complexity/cfg_attr/safety).',
        );
      }
      if (rustUnsafeAllowPattern.hasMatch(scannedRust)) {
        errors.add(
          '[lint-bypass] $rel uses #[allow(unsafe_code)]; only audited shims may use #[expect(unsafe_code, reason = ...)].',
        );
      }
      if (rustUnsafeExpectPattern.hasMatch(scannedRust) &&
          !auditedUnsafeFiles.contains(rel)) {
        errors.add(
          '[lint-bypass] $rel uses #[expect(unsafe_code)] outside the audited unsafe shim allowlist.',
        );
      }
    }

    // Enforce zero hardcoded external icon catalog / CDN references in runtime code (docs/ only).
    if ((ext == '.rs' || ext == '.dart') &&
        (rel.startsWith('crates/') || rel.startsWith('apps/'))) {
      final lower = content.toLowerCase();
      final forbiddenExternalIconRefs = <String>[
        const <String>['lobe', 'hub'].join(),
        const <String>['lobe-', 'icons'].join(),
        const <String>['unpkg.', 'com'].join(),
        const <String>['jsdel', 'ivr.net'].join(),
        const <String>['svgl.', 'app'].join(),
      ];
      for (final token in forbiddenExternalIconRefs) {
        if (lower.contains(token)) {
          errors.add(
            '[external-ref] $rel contains hardcoded external icon reference "$token" (keep strictly in docs/).',
          );
        }
      }
    }
  }

  if (!checkWorkspaceManifests) return;

  // Verify every Rust crate inherits workspace lints.
  final cratesDir = Directory('${repoRoot.path}/crates');
  if (cratesDir.existsSync()) {
    for (final entry in cratesDir.listSync().whereType<Directory>()) {
      final cargoToml = File('${entry.path}/Cargo.toml');
      if (!cargoToml.existsSync()) continue;
      final text = cargoToml.readAsStringSync();
      if (!RegExp(r'\[lints\]\s*\n\s*workspace\s*=\s*true').hasMatch(text)) {
        errors.add(
          '[rust-lints] ${_relativePath(repoRoot, cargoToml)} must inherit `[lints] workspace = true`.',
        );
      }
    }
  }

  // Enforce exact 10 Ink Primitives budget in ink_primitives.dart.
  final primitivesFile = File(
    '${repoRoot.path}/apps/bistre_app/lib/design/primitives/ink_primitives.dart',
  );
  if (primitivesFile.existsSync()) {
    final text = primitivesFile.readAsStringSync();
    final widgetMatches = RegExp(
      r'^class\s+([A-Z][A-Za-z0-9_]*)\s+extends\s+(?:StatelessWidget|StatefulWidget)\b',
      multiLine: true,
    ).allMatches(text);
    final found = <String>{for (final m in widgetMatches) m.group(1)!};
    if (found.length != canonicalInkPrimitives.length ||
        !found.containsAll(canonicalInkPrimitives)) {
      errors.add(
        '[ui-budget] ink_primitives.dart public widgets $found diverge from the 10 Ink Primitives budget $canonicalInkPrimitives (docs/design.md / ADR-0011).',
      );
    }
  } else {
    errors.add(
      '[ui-budget] Missing apps/bistre_app/lib/design/primitives/ink_primitives.dart',
    );
  }

  // Enforce apps/bistre_app/pubspec.yaml material-off & zero forbidden dependencies.
  final appPubspec = File('${repoRoot.path}/apps/bistre_app/pubspec.yaml');
  if (appPubspec.existsSync()) {
    final text = appPubspec.readAsStringSync();
    if (!text.contains('uses-material-design: false')) {
      errors.add(
        '[flutter-hygiene] apps/bistre_app/pubspec.yaml must declare `uses-material-design: false`.',
      );
    }
    for (final dep in _forbiddenFlutterDeps) {
      if (RegExp('^\\s+$dep:', multiLine: true).hasMatch(text)) {
        errors.add(
          '[flutter-hygiene] apps/bistre_app/pubspec.yaml contains forbidden dependency "$dep".',
        );
      }
    }
  }

  // Enforce Android manifest security & direct-GitHub-only distribution hygiene (ADR-0008, ADR-0010).
  final mainManifest = File(
    '${repoRoot.path}/apps/bistre_app/android/app/src/main/AndroidManifest.xml',
  );
  if (mainManifest.existsSync()) {
    final text = mainManifest.readAsStringSync();
    if (!text.contains('android:allowBackup="false"')) {
      errors.add(
        '[android-hygiene] main AndroidManifest.xml must set android:allowBackup="false".',
      );
    }
    if (!text.contains('android:enableOnBackInvokedCallback="true"')) {
      errors.add(
        '[android-hygiene] main AndroidManifest.xml must set android:enableOnBackInvokedCallback="true".',
      );
    }
  }
  for (final removedFlavor in const <String>['play', 'fdroid']) {
    final flavorDir = Directory(
      '${repoRoot.path}/apps/bistre_app/android/app/src/$removedFlavor',
    );
    if (flavorDir.existsSync()) {
      errors.add(
        '[android-hygiene] Removed store flavor directory android/app/src/$removedFlavor must not exist (direct GitHub distribution only).',
      );
    }
  }
}

/// 5. Verify toolchain & SDK versions remain single-source across configs, CI, and docs.
void checkToolchainAndVersionSync(Directory repoRoot, List<String> errors) {
  final rootToolchain = File('${repoRoot.path}/rust-toolchain.toml');
  // `native_toolchain_rust` requires `rust-toolchain.toml` directly inside `cratePath`.
  final ffiToolchain = File(
    '${repoRoot.path}/crates/bistre-ffi/rust-toolchain.toml',
  );
  if (!rootToolchain.existsSync() || !ffiToolchain.existsSync()) {
    errors.add('[version-sync] Missing rust-toolchain.toml file(s).');
    return;
  }

  final rootText = rootToolchain.readAsStringSync();
  final ffiText = ffiToolchain.readAsStringSync();
  if (rootText != ffiText) {
    errors.add(
      '[version-sync] crates/bistre-ffi/rust-toolchain.toml differs from root rust-toolchain.toml.',
    );
  }

  final rustVersion = RegExp(r'channel\s*=\s*"([^"]+)"')
      .firstMatch(rootText)
      ?.group(1);
  if (rustVersion == null) {
    errors.add(
      '[version-sync] Could not parse Rust channel in rust-toolchain.toml.',
    );
    return;
  }

  final clippyToml = File('${repoRoot.path}/clippy.toml');
  if (!clippyToml.existsSync() ||
      !clippyToml.readAsStringSync().contains('msrv = "$rustVersion"')) {
    errors.add(
      '[version-sync] clippy.toml msrv does not match rust-toolchain.toml ($rustVersion).',
    );
  }

  final ciFile = File('${repoRoot.path}/.github/workflows/ci.yml');
  final releaseFile = File('${repoRoot.path}/.github/workflows/release.yml');
  final readmeFile = File('${repoRoot.path}/README.md');
  final gradleFile = File(
    '${repoRoot.path}/apps/bistre_app/android/app/build.gradle.kts',
  );

  for (final pair in <(String, File)>[
    ('.github/workflows/ci.yml', ciFile),
    ('.github/workflows/release.yml', releaseFile),
    ('README.md', readmeFile),
  ]) {
    if (!pair.$2.existsSync()) continue;
    if (!pair.$2.readAsStringSync().contains(rustVersion)) {
      errors.add(
        '[version-sync] ${pair.$1} does not match Rust toolchain version $rustVersion.',
      );
    }
  }

  if (ciFile.existsSync()) {
    final ciText = ciFile.readAsStringSync();
    final flutterVersion = RegExp(
      r'FLUTTER_VERSION:\s*"?([0-9]+\.[0-9]+\.[0-9]+)"?',
    ).firstMatch(ciText)?.group(1);
    if (flutterVersion != null) {
      for (final name in const <String>['release.yml']) {
        final workflow = File('${repoRoot.path}/.github/workflows/$name');
        if (workflow.existsSync() &&
            !workflow.readAsStringSync().contains(flutterVersion)) {
          errors.add(
            '[version-sync] .github/workflows/$name does not match Flutter version $flutterVersion in ci.yml.',
          );
        }
      }
      if (readmeFile.existsSync() &&
          !readmeFile.readAsStringSync().contains(flutterVersion)) {
        errors.add(
          '[version-sync] README.md does not match Flutter version $flutterVersion in ci.yml.',
        );
      }
    }
  }

  if (gradleFile.existsSync()) {
    final ndkVersion = RegExp(r'ndkVersion\s*=\s*"([^"]+)"')
        .firstMatch(gradleFile.readAsStringSync())
        ?.group(1);
    if (ndkVersion != null) {
      for (final pair in <(String, File)>[
        ('.github/workflows/ci.yml', ciFile),
        ('.github/workflows/release.yml', releaseFile),
        ('README.md', readmeFile),
      ]) {
        if (pair.$2.existsSync() &&
            !pair.$2.readAsStringSync().contains(ndkVersion)) {
          errors.add(
            '[version-sync] ${pair.$1} does not match Android ndkVersion $ndkVersion from build.gradle.kts.',
          );
        }
      }
    }
  }
}

/// 6. Verify GitHub Actions workflows satisfy strict security & reliability invariants (mirrors zizmor auditor).
void checkWorkflowSecurity(Directory repoRoot, List<String> errors) {
  final workflowDir = Directory('${repoRoot.path}/.github/workflows');
  if (!workflowDir.existsSync()) {
    errors.add('[ci-security] Missing .github/workflows directory.');
    return;
  }

  final workflows = workflowDir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.yml') || f.path.endsWith('.yaml'))
      .toList();
  if (workflows.isEmpty) {
    errors.add('[ci-security] No workflow YAML files found.');
    return;
  }

  for (final wf in workflows) {
    final rel = _relativePath(repoRoot, wf);
    final text = wf.readAsStringSync();
    final lines = text.split('\n');

    if (!RegExp(r'^permissions:', multiLine: true).hasMatch(text)) {
      errors.add('[ci-security] $rel missing top-level `permissions:` block.');
    }
    if (!RegExp(r'^concurrency:', multiLine: true).hasMatch(text)) {
      errors.add('[ci-security] $rel missing top-level `concurrency:` block.');
    }

    // Check top-level permissions block has no write grants (multi-line or single-line).
    final topPermsMatch = RegExp(
      r'^permissions:\s*\n((?:[ \t]+[^\n]+\n)*)',
      multiLine: true,
    ).firstMatch(text);
    final singleLineWrite = RegExp(
      r'^permissions:\s*(?:write-all\b|\{[^}\n]*:\s*write\b)',
      multiLine: true,
    ).hasMatch(text);
    if (singleLineWrite ||
        (topPermsMatch != null &&
            RegExp(r':\s*write\b').hasMatch(topPermsMatch.group(1)!))) {
      errors.add(
        '[ci-security] $rel grants write permissions at workflow root (move write scopes to individual jobs).',
      );
    }

    // Check every `uses:` is pinned to a 40-char lowercase hex commit SHA.
    final usesPattern = RegExp(r'^\s*(?:-\s*)?uses:\s*([^\s#]+)');
    for (var i = 0; i < lines.length; i++) {
      final m = usesPattern.firstMatch(lines[i]);
      if (m == null) continue;
      final target = m.group(1)!;
      if (target.startsWith('./')) continue;
      if (!RegExp(r'@[0-9a-f]{40}$').hasMatch(target)) {
        errors.add(
          '[ci-security] $rel:${i + 1} unpinned action "$target" (must pin to 40-char commit SHA).',
        );
      }
      if (target.startsWith('actions/checkout@')) {
        final windowEnd = (i + 7 < lines.length) ? i + 7 : lines.length;
        final block = lines.sublist(i, windowEnd).join('\n');
        if (!block.contains('persist-credentials: false')) {
          errors.add(
            '[ci-security] $rel:${i + 1} actions/checkout must set `persist-credentials: false`.',
          );
        }
      }
    }

    // Check every job under `jobs:` defines `timeout-minutes:`.
    final jobsIdx = lines.indexWhere((l) => l.trim() == 'jobs:');
    if (jobsIdx != -1) {
      String? currentJob;
      var currentJobLine = 0;
      var hasTimeout = false;
      void finishJob() {
        if (currentJob != null && !hasTimeout) {
          errors.add(
            '[ci-security] $rel:$currentJobLine job "$currentJob" missing `timeout-minutes:`.',
          );
        }
      }

      for (var i = jobsIdx + 1; i < lines.length; i++) {
        final line = lines[i];
        final jobHeader = RegExp(r'^  ([A-Za-z0-9_-]+):\s*$').firstMatch(line);
        if (jobHeader != null) {
          finishJob();
          currentJob = jobHeader.group(1);
          currentJobLine = i + 1;
          hasTimeout = false;
        } else if (currentJob != null &&
            (RegExp(r'^    timeout-minutes:\s*\d+').hasMatch(line) ||
                // A reusable-workflow call cannot set a timeout; its own jobs do.
                RegExp(r'^    uses:\s*\./\.github/workflows/')
                    .hasMatch(line))) {
          hasTimeout = true;
        }
      }
      finishJob();
    }

    // Check every container image reference is pinned to a 64-char sha256 digest.
    final containerImgRe = RegExp(
      r'^\s*(?:container|image):\s*["\x27]?([^\s#"\x27]+)["\x27]?',
    );
    for (var i = 0; i < lines.length; i++) {
      final m = containerImgRe.firstMatch(lines[i]);
      if (m == null) continue;
      final value = m.group(1)!;
      if (value.isEmpty || value.startsWith(r'${{')) continue;
      if (!RegExp(r'@sha256:[0-9a-f]{64}$').hasMatch(value)) {
        errors.add(
          '[ci-security] $rel:${i + 1} container image "$value" must be pinned to a `@sha256:<64-hex>` digest.',
        );
      }
    }

    // Check `pull_request_target` workflows never checkout or execute untrusted PR head refs.
    if (RegExp(r'\bpull_request_target\b').hasMatch(text)) {
      final untrustedCheckoutRe = RegExp(
        r'ref:\s*.*(?:github\.event\.pull_request\.head|github\.head_ref|refs/pull/)',
      );
      for (var i = 0; i < lines.length; i++) {
        if (untrustedCheckoutRe.hasMatch(lines[i])) {
          errors.add(
            '[ci-security] $rel:${i + 1} `pull_request_target` workflow must never checkout untrusted PR head code.',
          );
        }
      }
    }

    // Check zero `${{ ... }}` template interpolation inside `run:` shell commands.
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final runMatch = RegExp(r'^(\s*)(?:-\s*)?run:\s*(.*)$').firstMatch(line);
      if (runMatch == null) continue;
      final baseIndent = runMatch.group(1)!.length;
      final inlineBody = runMatch.group(2)!.trim();
      if (inlineBody.contains(r'${{')) {
        errors.add(
          '[ci-security] $rel:${i + 1} interpolates GitHub expression inside `run:` (pass via `env:` instead).',
        );
      }
      if (inlineBody == '|' ||
          inlineBody == '|-' ||
          inlineBody == '>' ||
          inlineBody == '>-') {
        for (var j = i + 1; j < lines.length; j++) {
          final next = lines[j];
          if (next.trim().isEmpty) continue;
          final indent = next.length - next.trimLeft().length;
          if (indent <= baseIndent) break;
          if (next.contains(r'${{')) {
            errors.add(
              '[ci-security] $rel:${j + 1} interpolates GitHub expression inside `run:` block (pass via `env:` instead).',
            );
          }
        }
      }
    }
  }

  // Verify Dependabot with supply-chain cooldown exists.
  final dependabot = File('${repoRoot.path}/.github/dependabot.yml');
  if (!dependabot.existsSync()) {
    errors.add(
      '[ci-security] Missing .github/dependabot.yml with cooldown policy.',
    );
  } else {
    final depText = dependabot.readAsStringSync();
    for (final eco in const <String>['github-actions', 'cargo', 'pub']) {
      if (!depText.contains('"$eco"') &&
          !depText.contains("'$eco'") &&
          !depText.contains(' $eco')) {
        errors.add(
          '[ci-security] .github/dependabot.yml missing ecosystem "$eco".',
        );
      }
    }
    if (!depText.contains('cooldown:')) {
      errors.add(
        '[ci-security] .github/dependabot.yml must configure supply-chain `cooldown:`.',
      );
    }
  }
}

List<File> _collectMarkdownFiles(Directory repoRoot) {
  final files = <File>[];
  for (final name in const <String>[
    'AGENTS.md',
    'README.md',
    'CONTRIBUTING.md',
    'SECURITY.md',
  ]) {
    final f = File('${repoRoot.path}/$name');
    if (f.existsSync()) files.add(f);
  }
  final docsDir = Directory('${repoRoot.path}/docs');
  if (docsDir.existsSync()) {
    for (final e in docsDir.listSync(recursive: true)) {
      if (e is File && e.path.endsWith('.md')) {
        files.add(e);
      }
    }
  }
  files.sort((a, b) => a.path.compareTo(b.path));
  return files;
}

List<String?> _readLinesStripFencedCode(File file) {
  final raw = file.readAsStringSync().split('\n');
  final out = <String?>[];
  var inFence = false;
  for (final line in raw) {
    if (line.trimLeft().startsWith('```')) {
      inFence = !inFence;
      out.add(null);
      continue;
    }
    out.add(inFence ? null : line);
  }
  return out;
}

String _resolveLinkTarget(Directory baseDir, String relativeTarget) {
  final baseUri = Directory(baseDir.path).uri;
  return File.fromUri(baseUri.resolve(relativeTarget)).path;
}

bool _isSymbolicOrBuildPath(String path) {
  return path.contains('*') ||
      path.contains('..') ||
      path.contains('<') ||
      path.contains('>') ||
      path.contains('{') ||
      path.contains('}') ||
      path.contains('/build/') ||
      path.startsWith('target/');
}

bool _isIgnoredBuildPath(String rel) {
  return rel.startsWith('.git/') ||
      rel.startsWith('.bistre-dev/') ||
      rel.startsWith('.idea/') ||
      rel.contains('/.idea/') ||
      rel.startsWith('.vscode/') ||
      rel.contains('/.vscode/') ||
      rel.startsWith('target/') ||
      rel.startsWith('.dart_tool/') ||
      rel.contains('/.dart_tool/') ||
      rel.contains('/target/') ||
      rel.contains('/build/') ||
      rel.contains('/ephemeral/') ||
      rel.contains('/.gradle/');
}

String _relativePath(Directory root, File file) {
  final rootPath = root.absolute.path.replaceAll('\\', '/');
  final filePath = file.absolute.path.replaceAll('\\', '/');
  if (filePath.startsWith('$rootPath/')) {
    return filePath.substring(rootPath.length + 1);
  }
  return filePath;
}
