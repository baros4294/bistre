import 'dart:io';

import 'package:bistre_i18n/bistre_i18n.dart';

import 'gates/cargo_lint_gates.dart';
import 'gates/doc_gates.dart';
import 'gates/version_sync_gates.dart';
import 'gates/workflow_security_gates.dart';
import 'generated_files.dart';
import 'guard_violation.dart';
import 'ledger.dart' show listWorkspaceFiles;
import 'policy_lock.dart';
import 'rust_ast_gate.dart';
import 'rust_static_perf_gates.dart' show hasNestedCfgAttrBypass;
import 'static_gates.dart';

export 'gates/cargo_lint_gates.dart';
export 'gates/doc_gates.dart';
export 'gates/version_sync_gates.dart';
export 'gates/workflow_security_gates.dart';

/// Aggregated report from all Bistre repository rigor checks.
class GuardResult {
  GuardResult(
    this.errors, {
    List<GuardViolation>? violations,
    this.infos = const <String>[],
  }) : violations =
           violations ??
           <GuardViolation>[
             for (final err in errors) GuardViolation.fromLegacyError(err),
           ];

  final List<String> errors;
  final List<GuardViolation> violations;
  final List<String> infos;
  bool get isValid => errors.isEmpty && violations.isEmpty;
}

/// Canonical 10 Ink Primitives budget locked by `docs/DESIGN.md` & `ADR-0011`.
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

/// Audited Rust files permitted to use `#[expect(unsafe_code, reason = ...)]` with `// SAFETY:` shims.
const Set<String> auditedUnsafeFiles = <String>{
  'crates/bistre-crypto/src/lib.rs',
  'crates/bistre-crypto/src/containment.rs',
  // Audited Win32/POSIX handle verification and no-follow confinement shims.
  'crates/bistre-crypto/src/fs_confinement.rs',
  'crates/bistre-crypto/src/pipe_identity.rs',
  // Isolated integration-test counting #[global_allocator] for office text heap-cap tests.
  'crates/bistre-core/tests/office_text_alloc.rs',
  'crates/bistre-daemon/src/main.rs',
  'crates/bistre-daemon/src/power_win32.rs',
  'crates/bistre-ffi/src/lib.rs',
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
  final infos = <String>[];
  final violations = <GuardViolation>[];
  final tracked = files ?? workspaceFiles(repoRoot);
  final lock = loadPolicyLock(repoRoot);
  final legacyHygieneAllowlist = readLegacyHygieneAllowlist(lock);
  final maxDocsBytesOverride = lock?['ratchets'] is Map<String, dynamic>
      ? (lock!['ratchets'] as Map<String, dynamic>)['max_docs_total_bytes']
            as int?
      : null;
  final bytesCache = <String, List<int>?>{};
  List<int>? cachedReadBytes(String rel) => bytesCache.putIfAbsent(rel, () {
    final f = File('${repoRoot.path}/$rel');
    return f.existsSync() ? f.readAsBytesSync() : null;
  });
  if (includePolicyLock) {
    checkPolicyLock(repoRoot, tracked, errors, readBytes: cachedReadBytes);
  }
  checkMonotonicRatchets(
    repoRoot,
    tracked,
    errors,
    readBytes: cachedReadBytes,
    infos: infos,
  );
  checkGeneratedFileHeaders(repoRoot, tracked, errors);
  final nativeScanErrors = runNativeWorkspaceScan(repoRoot, tracked);
  if (nativeScanErrors != null) {
    errors.addAll(nativeScanErrors);
  }
  runStaticGates(
    repoRoot,
    tracked,
    errors,
    legacyHygieneAllowlist: legacyHygieneAllowlist,
    maxDocsBytesOverride: maxDocsBytesOverride,
    skipNativeCoveredTextGates: nativeScanErrors != null,
    readBytes: cachedReadBytes,
  );
  checkMarkdownLinks(repoRoot, errors);
  checkDocPathsAndIndexes(repoRoot, errors);
  if (nativeScanErrors != null) {
    _checkWorkspaceManifestHygiene(repoRoot, errors);
  } else {
    checkCodeHygiene(repoRoot, errors, files: tracked);
  }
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
  return GuardResult(errors, violations: violations, infos: infos);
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

/// Verifies anti-slop code hygiene, lint-bypass prevention, 10 Ink Primitives budget,
/// and manifest hygiene.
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

  _checkWorkspaceManifestHygiene(repoRoot, errors);
}

void _checkWorkspaceManifestHygiene(Directory repoRoot, List<String> errors) {
  checkWorkspaceCargoLints(repoRoot, errors);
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
        '[ui-budget] ink_primitives.dart public widgets $found diverge from the 10 Ink Primitives budget $canonicalInkPrimitives (docs/DESIGN.md / ADR-0011).',
      );
    }
  } else {
    errors.add(
      '[ui-budget] Missing apps/bistre_app/lib/design/primitives/ink_primitives.dart',
    );
  }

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
