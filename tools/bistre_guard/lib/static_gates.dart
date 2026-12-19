import 'dart:io';

import 'generated_files.dart';
import 'quality_gates.dart';
import 'rust_static_perf_gates.dart';
import 'test_hygiene_gates.dart';
import 'writing_gates.dart';

/// Files allowed to construct `Command::new(...)` directly. Every other Rust file must spawn
/// children through `process_util::no_window_command` so Windows never flashes a console.
const Set<String> processSpawnAllowlist = <String>{
  'crates/bistre-core/src/platform/process_util.rs',
  'crates/bistre-daemon/src/power_linux.rs',
};

const int maxTrackedFileBytes = 1024 * 1024;
const String approvedFontDir = 'apps/bistre_app/assets/fonts/';
const int maxTotalFontBytes = 2 * 1024 * 1024;
// A-013 planned headroom above 372 current packages for Pre-3B/Post-3B slices.
const int maxCargoLockPackages = 395;

/// Compiled artifacts and secret-bearing files that must never be committed.
const Set<String> bannedArtifactExtensions = <String>{
  '.exe', '.dll', '.so', '.dylib', '.apk', '.aab', '.pdb', '.rlib', //
  '.rmeta', '.jar', '.aot', '.msi', '.o', '.a', '.lib', '.obj',
};
const Set<String> bannedSecretExtensions = <String>{
  '.jks', '.keystore', '.p12', '.pfx', '.pem', '.key', //
};
const Set<String> crlfExtensions = <String>{'.bat', '.cmd', '.iss', '.rc'};

/// OEM / device brand names banned from runtime code, Android sources, and `README.md`.
/// Built from fragments so this file does not trip its own scan.
final List<String> bannedBrands = <String>[
  const <String>['One', 'Plus'].join(),
  const <String>['Xiao', 'mi'].join(),
  const <String>['MI', 'UI'].join(),
  const <String>['Hyper', 'OS'].join(),
  const <String>['Sam', 'sung'].join(),
  const <String>['Hua', 'wei'].join(),
  const <String>['OP', 'PO'].join(),
  const <String>['Vi', 'vo'].join(),
  const <String>['Real', 'me'].join(),
];

/// Rotting hardcoded model identifiers (runtime code must read models from the registry).
final RegExp hardcodedModelPattern = RegExp(
  '["\'`](?:gpt-[0-9]|o[134]-(?:mini|pro)|claude-(?:[0-9]|opus|sonnet|haiku)|'
  'gemini-[0-9]|llama-?[0-9]|mistral-(?:large|small|medium)|'
  'deepseek-(?:chat|r1|v[0-9])|grok-[0-9]|qwen[0-9])',
);

/// Credential prefixes with enough trailing entropy to be real keys.
final List<RegExp> credentialPatterns = <RegExp>[
  RegExp(['sk-', 'proj-', r'[A-Za-z0-9_\-]{20,}'].join()),
  RegExp(['sk-', 'ant-', r'[A-Za-z0-9_\-]{20,}'].join()),
  RegExp(['AI', 'za', r'Sy[0-9A-Za-z_\-]{33}'].join()),
  RegExp(['gh', 'p_', '[A-Za-z0-9]{36}'].join()),
  RegExp(['github', '_pat_', '[A-Za-z0-9_]{22,}'].join()),
  RegExp(
    [
      '-----BEGIN ',
      r'(?:RSA |EC |OPENSSH |ENCRYPTED )?',
      'PRIVATE KEY-----',
    ].join(),
  ),
];

/// Runs every static anti-pattern and structural quality gate.
void runStaticGates(
  Directory repoRoot,
  List<String> workspaceFiles,
  List<String> errors, {
  Map<String, int>? legacyHygieneAllowlist,
  int? maxDocsBytesOverride,
}) {
  checkProcessSpawnAndMmap(repoRoot, workspaceFiles, errors);
  checkEncodingHygiene(repoRoot, workspaceFiles, errors);
  checkSecretsAndArtifacts(repoRoot, workspaceFiles, errors);
  checkHardcodedModelsAndBrands(repoRoot, workspaceFiles, errors);
  checkErrorSilencing(repoRoot, workspaceFiles, errors);
  checkNoTestRetries(repoRoot, workspaceFiles, errors);
  checkNoSilentRustSkips(repoRoot, workspaceFiles, errors);
  checkDocBudgets(
    repoRoot,
    workspaceFiles,
    errors,
    maxDocsBytesOverride: maxDocsBytesOverride,
  );
  checkProse(repoRoot, workspaceFiles, errors);
  checkFileNames(repoRoot, workspaceFiles, errors);
  checkMarkdownAnchors(repoRoot, workspaceFiles, errors);
  checkSingleVersionSource(repoRoot, errors);
  checkDependencyBudget(repoRoot, errors);
  checkDesktopRendererDefault(repoRoot, errors);
  checkExternalInspirationMentions(repoRoot, workspaceFiles, errors);
  checkRustFfiCatchUnwind(repoRoot, workspaceFiles, errors);
  checkCargoDuplicateRatchet(repoRoot, errors);
  checkSecurityInvariants(repoRoot, workspaceFiles, errors);
  checkCrossLanguageSingleSourceSync(repoRoot, workspaceFiles, errors);
  checkTestHygiene(
    repoRoot,
    workspaceFiles,
    errors,
    legacyAllowlist: legacyHygieneAllowlist,
  );
  checkRustStaticPerfSlop(
    repoRoot,
    workspaceFiles,
    errors,
    legacyAllowlist: legacyHygieneAllowlist,
  );
  checkRustSqliteErrorCodeCast(repoRoot, workspaceFiles, errors);
  runQualityGates(repoRoot, workspaceFiles, errors);
}

bool _isGenerated(String rel) => isExactGeneratedFile(rel);

String _read(Directory root, String rel) =>
    File('${root.path}/$rel').readAsStringSync();

/// Production Rust source with every inline `#[cfg(test)]` block stripped via balanced-brace
/// parsing while preserving exact line numbers for all production items (including items
/// placed AFTER a `#[cfg(test)] mod ... {}` block).
String rustProdPart(String content) => stripRustCfgTestBlocks(content);

/// Split-out unit tests (`src/tests/*.rs`, `src/**/tests.rs`, or sibling `#[path = "*_tests.rs"]`).
bool isRustTestModule(Directory root, String rel) {
  final decl = RegExp(r'#\[cfg\(test\)\]\s*mod tests;');
  final testsIdx = rel.indexOf('/src/tests/');
  if (testsIdx >= 0) {
    final lib = File('${root.path}/${rel.substring(0, testsIdx)}/src/lib.rs');
    if (lib.existsSync() && decl.hasMatch(lib.readAsStringSync())) return true;
  }
  if (rel.endsWith('_tests.rs')) {
    final slash = rel.lastIndexOf('/');
    final base = rel.substring(slash + 1);
    final dir = Directory('${root.path}/${rel.substring(0, slash)}');
    return dir.existsSync() &&
        dir.listSync().whereType<File>().any(
          (f) =>
              f.path.endsWith('.rs') &&
              f.uri.pathSegments.last != base &&
              f.readAsStringSync().contains('#[path = "$base"]'),
        );
  }
  if (!rel.endsWith('/tests.rs')) return false;
  final dir = rel.substring(0, rel.length - 'tests.rs'.length);
  return <String>['lib.rs', 'main.rs', 'mod.rs'].any((p) {
    final f = File('${root.path}/$dir$p');
    return f.existsSync() && decl.hasMatch(f.readAsStringSync());
  });
}

/// 1–2. Ban raw `Command::new(` outside the centralized helper, direct Dart Process/HttpClient,
/// and memory-mapped I/O.
void checkProcessSpawnAndMmap(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final mmapPattern = RegExp(
    r'\bmemmap2?\b|\bMmap(?:Mut|Options|Choice)?::|\.memory_map\(',
  );
  // The app starts no child processes or direct HTTP clients itself: core runs them contained.
  final dartSpawn = RegExp(r'\bProcess\.(run|runSync|start)\(');
  final dartHttp = RegExp(r'\bHttpClient\s*\(');
  for (final rel in files) {
    if (rel.startsWith('apps/bistre_app/lib/') && rel.endsWith('.dart')) {
      final lines = _read(root, rel).split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].trimLeft().startsWith('//')) continue;
        if (dartSpawn.hasMatch(lines[i])) {
          errors.add(
            '[process-spawn] $rel:${i + 1} starts a process from Dart; add a typed core helper that uses run_bounded.',
          );
        }
        if (dartHttp.hasMatch(lines[i])) {
          errors.add(
            '[layer-boundary] $rel:${i + 1} constructs dart:io HttpClient in Flutter UI; delegate HTTP to bistre-core.',
          );
        }
      }
      continue;
    }
    if (!rel.startsWith('crates/')) continue;
    if (rel.endsWith('Cargo.toml')) {
      if (RegExp(
        r'^\s*memmap2?\s*=',
        multiLine: true,
      ).hasMatch(_read(root, rel))) {
        errors.add(
          '[mmap-ban] $rel declares a memmap dependency (stream with std::io::Read instead).',
        );
      }
      continue;
    }
    if (!rel.endsWith('.rs') || _isGenerated(rel)) continue;
    final rawCommandPattern = RegExp(
      r'\b(?:(?:std|tokio)::process::)?Command\s*::\s*new\s*\('
      r'|\buse\s+(?:std|tokio)::process::Command\s+as\s+[A-Za-z0-9_]+',
    );
    final lines = _read(root, rel).split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.trimLeft().startsWith('//')) continue;
      if (!processSpawnAllowlist.contains(rel) &&
          rawCommandPattern.hasMatch(line)) {
        errors.add(
          '[process-spawn] $rel:${i + 1} uses raw Command::new (or qualified/aliased process::Command); spawn via `bistre_core::process_util::no_window_command` and `spawn_contained` (or `run_bounded`).',
        );
      }
      if (mmapPattern.hasMatch(line)) {
        errors.add(
          '[mmap-ban] $rel:${i + 1} uses memory-mapped I/O (SIGBUS on concurrently modified files).',
        );
      }
    }
  }
  final rootCargo = File('${root.path}/Cargo.toml');
  if (rootCargo.existsSync() &&
      RegExp(
        r'^\s*memmap2?\s*=',
        multiLine: true,
      ).hasMatch(rootCargo.readAsStringSync())) {
    errors.add('[mmap-ban] Cargo.toml declares a memmap workspace dependency.');
  }
}

/// 3. UTF-8 BOM ban, ASCII-only `.ps1`, CRLF for Windows script/resource files,
/// and LF line endings for all other tracked text files per `.gitattributes`.
void checkEncodingHygiene(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  const lfTextExts = <String>{
    '.rs', '.dart', '.md', '.yml', '.yaml', '.toml', '.json', '.kts', '.kt', //
    '.xml', '.properties', '.cpp', '.cc', '.h', '.sh', '.cmake', '.gradle',
    '.ps1', '.py',
  };
  const lfExactNames = <String>{
    'justfile',
    '.gitignore',
    '.gitattributes',
    'LICENSE',
  };

  for (final rel in files) {
    final ext = _ext(rel);
    if (bannedArtifactExtensions.contains(ext) || _isBinaryAsset(ext)) continue;
    final file = File('${root.path}/$rel');
    if (!file.existsSync()) continue;
    final bytes = file.readAsBytesSync();
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      errors.add(
        '[encoding] $rel starts with a UTF-8 BOM; save as UTF-8 without BOM.',
      );
    }
    if (ext == '.ps1' && bytes.any((b) => b > 0x7F)) {
      errors.add(
        '[encoding] $rel must be ASCII-only (Windows PowerShell 5.1 misreads UTF-8 without BOM).',
      );
    }
    if (crlfExtensions.contains(ext)) {
      for (var i = 0; i < bytes.length; i++) {
        if (bytes[i] == 10 && (i == 0 || bytes[i - 1] != 13)) {
          errors.add(
            '[eol-hygiene] $rel must use CRLF line endings (see .gitattributes).',
          );
          break;
        }
      }
    } else if (rel != 'Cargo.lock' &&
        rel != 'pubspec.lock' &&
        (lfTextExts.contains(ext) ||
            lfExactNames.contains(rel.split('/').last))) {
      for (var i = 0; i + 1 < bytes.length; i++) {
        if (bytes[i] == 13 && bytes[i + 1] == 10) {
          errors.add(
            '[eol-hygiene] $rel uses CRLF line endings; convert to LF per .gitattributes.',
          );
          break;
        }
      }
    }
  }
}

/// 4 & 6. Secret files, credential prefixes, compiled artifacts, and the 1 MiB tracked-file cap.
void checkSecretsAndArtifacts(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  var totalFontBytes = 0;
  for (final rel in files) {
    final name = rel.split('/').last;
    final ext = _ext(rel);
    if (bannedSecretExtensions.contains(ext) ||
        name == 'local.properties' ||
        name == 'key.properties' ||
        name == '.env' ||
        name.startsWith('.env.')) {
      errors.add(
        '[secrets] $rel is a secret-bearing file and must never be committed.',
      );
      continue;
    }
    if (bannedArtifactExtensions.contains(ext)) {
      errors.add(
        '[artifacts] $rel is a compiled artifact; build outputs must never be committed.',
      );
      continue;
    }
    final file = File('${root.path}/$rel');
    if (!file.existsSync()) continue;
    final size = file.lengthSync();
    if (rel.startsWith(approvedFontDir)) {
      totalFontBytes += size;
    } else if (size > maxTrackedFileBytes) {
      errors.add(
        '[artifacts] $rel is ${(size / 1048576).toStringAsFixed(2)} MiB (> 1 MiB tracked-file cap).',
      );
    }
    if (_isBinaryAsset(ext) || size > maxTrackedFileBytes) continue;
    final text = String.fromCharCodes(file.readAsBytesSync());
    for (final pattern in credentialPatterns) {
      if (pattern.hasMatch(text)) {
        errors.add(
          '[secrets] $rel contains a credential matching ${pattern.pattern.split('[').first}...',
        );
        break;
      }
    }
  }
  if (totalFontBytes > maxTotalFontBytes) {
    errors.add(
      '[font-budget] $approvedFontDir totals ${(totalFontBytes / 1048576).toStringAsFixed(2)} MiB (> 2.00 MiB Spec 11 cap).',
    );
  }
}

/// 5. No hardcoded model IDs in runtime code / README and no OEM brand strings.
void checkHardcodedModelsAndBrands(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final brandPattern = RegExp('\\b(${bannedBrands.join('|')})\\b');
  for (final rel in files) {
    final isRuntimeRust =
        rel.startsWith('crates/') &&
        rel.contains('/src/') &&
        rel.endsWith('.rs');
    final isRuntimeDart =
        rel.startsWith('apps/bistre_app/lib/') && rel.endsWith('.dart');
    final isAndroid = rel.startsWith('apps/bistre_app/android/app/src/');
    final isReadme = rel == 'README.md';
    if (!(isRuntimeRust || isRuntimeDart || isAndroid || isReadme) ||
        _isGenerated(rel)) {
      continue;
    }
    if (_isBinaryAsset(_ext(rel))) continue;
    var content = _read(root, rel);
    if (isRuntimeRust) {
      content = isRustTestModule(root, rel) ? '' : rustProdPart(content);
    }
    final hasModel = !isAndroid && hardcodedModelPattern.hasMatch(content);
    final hasBrand = brandPattern.hasMatch(content);
    if (!hasModel && !hasBrand) continue;
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (hasModel && hardcodedModelPattern.hasMatch(line)) {
        errors.add(
          '[hardcoded-model] $rel:${i + 1} hardcodes a model ID; read models from the provider registry.',
        );
      }
      if (hasBrand) {
        for (final m in brandPattern.allMatches(line)) {
          errors.add(
            '[device-brand] $rel:${i + 1} names OEM brand "${m.group(1)}"; use generic platform behavior.',
          );
        }
      }
    }
  }
}

/// 7. Ban silently discarded errors in Rust (`let _ =`, `_ = expr;`, dropped storage/vault/safety
/// results). Dart empty catches are enforced via the AST `bistre_forbid_empty_catch` rule.
void checkErrorSilencing(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final rustDiscard = RegExp(r'\blet _\s*=');
  final rustAssignDiscard = RegExp(r'^_\s*=[^>]');
  // Storage, vault, and fail-closed policy loader results whose error is dropped in
  // non-test Rust: the failure mode behind empty histories, bypassed policies, and lost runs.
  final silencedStore = RegExp(
    r'((storage|vault)\s*\.\s*\w+\([^;]*?\)\s*\.ok\(\))'
    r'|(if let Ok\([^)]*\)\s*=\s*(self\.)?(storage|vault)\s*\.)'
    r'|((?:load_tool_permissions|load_provider_overrides|context_exclusion::load)\([^;]*?\)\s*\.ok\(\))'
    r'|(if let Ok\([^)]*\)\s*=\s*(?:[a-z_]+::)?(?:load_tool_permissions|load_provider_overrides|context_exclusion::load)\s*\()',
    dotAll: true,
  );
  for (final rel in files) {
    if (_isGenerated(rel)) continue;
    if (!rel.startsWith('crates/') || !rel.endsWith('.rs')) continue;
    final content = _read(root, rel);
    final prod = rel.endsWith('/tests.rs') || isRustTestModule(root, rel)
        ? ''
        : rustProdPart(content);
    for (final m in silencedStore.allMatches(prod)) {
      final line = '\n'.allMatches(prod.substring(0, m.start)).length + 1;
      errors.add(
        '[error-silencing] $rel:$line drops a storage/vault/policy error (`.ok()` or `if let Ok`); propagate it or log it with its key.',
      );
    }
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trimLeft();
      if (line.startsWith('//')) continue;
      if (rustDiscard.hasMatch(line) ||
          (rustAssignDiscard.hasMatch(line) && !line.contains('=>'))) {
        errors.add(
          '[error-silencing] $rel:${i + 1} discards a value with `let _ =` or `_ =`; handle, propagate, or log it.',
        );
      }
    }
  }
}

/// GitHub-style heading slug.
String headingSlug(String heading) {
  final text = heading
      .replaceAll(RegExp(r'`'), '')
      .replaceAll(RegExp(r'\[([^\]]*)\]\([^)]*\)'), r'$1')
      .trim()
      .toLowerCase();
  final buf = StringBuffer();
  for (final rune in text.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == ' ') {
      buf.write('-');
    } else if (ch == '-' ||
        ch == '_' ||
        RegExp(r'[a-z0-9]').hasMatch(ch) ||
        rune > 0x7F && !_isUnicodePunctuation(rune)) {
      buf.write(ch);
    }
  }
  return buf.toString();
}

bool _isUnicodePunctuation(int rune) =>
    (rune >= 0x2000 &&
        rune <= 0x206F) || // general punctuation (dashes, ellipsis)
    (rune >= 0x2190 && rune <= 0x21FF) || // arrows
    (rune >= 0x2200 && rune <= 0x22FF) || // math operators (≤, ≥)
    (rune >= 0x2500 && rune <= 0x27BF) || // box drawing, symbols, dingbats
    (rune >= 0x1F000); // emoji

/// All anchors (with GitHub duplicate suffixes) for a Markdown file.
Set<String> markdownAnchors(String content) {
  final anchors = <String>{};
  final counts = <String, int>{};
  var inFence = false;
  for (final line in content.split('\n')) {
    if (line.trimLeft().startsWith('```')) {
      inFence = !inFence;
      continue;
    }
    if (inFence) continue;
    final m = RegExp(r'^#{1,6}\s+(.+?)\s*#*\s*$').firstMatch(line);
    if (m == null) continue;
    final slug = headingSlug(m.group(1)!);
    final n = counts[slug] ?? 0;
    anchors.add(n == 0 ? slug : '$slug-$n');
    counts[slug] = n + 1;
  }
  return anchors;
}

/// 8b. Every `file.md#anchor` and `#anchor` link resolves to a real heading.
void checkMarkdownAnchors(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final linkPattern = RegExp(r'\[[^\]]*\]\(([^)\s]+)\)');
  final cache = <String, Set<String>>{};
  for (final rel in files.where((f) => f.endsWith('.md'))) {
    final content = _read(root, rel);
    var inFence = false;
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.trimLeft().startsWith('```')) {
        inFence = !inFence;
        continue;
      }
      if (inFence) continue;
      for (final m in linkPattern.allMatches(line)) {
        final target = m.group(1)!;
        if (target.startsWith('http://') ||
            target.startsWith('https://') ||
            !target.contains('#')) {
          continue;
        }
        final hashIdx = target.indexOf('#');
        final pathPart = target.substring(0, hashIdx);
        final anchor = target.substring(hashIdx + 1);
        if (pathPart.isNotEmpty && !pathPart.endsWith('.md')) continue;
        final targetRel = pathPart.isEmpty
            ? rel
            : Uri.parse(rel).resolve(pathPart).path;
        final targetFile = File('${root.path}/$targetRel');
        if (!targetFile.existsSync())
          continue; // broken paths are reported by checkMarkdownLinks
        final anchors = cache.putIfAbsent(
          targetRel,
          () => markdownAnchors(targetFile.readAsStringSync()),
        );
        if (!anchors.contains(Uri.decodeComponent(anchor).toLowerCase())) {
          errors.add(
            '[doc-anchor] $rel:${i + 1} links to missing heading "#$anchor" in $targetRel.',
          );
        }
      }
    }
  }
}

/// 8c. One app version: Cargo and pubspec equal (written by `just bump`), the Win32 resource
/// and MCP `clientInfo` reading it rather than copying it.
void checkSingleVersionSource(Directory root, List<String> errors) {
  final cargo = File('${root.path}/Cargo.toml');
  final pubspec = File('${root.path}/apps/bistre_app/pubspec.yaml');
  final rc = File('${root.path}/apps/bistre_app/windows/runner/runner.rc');
  final mcp = File('${root.path}/crates/bistre-core/src/mcp/client.rs');
  if (!cargo.existsSync() || !pubspec.existsSync()) return;
  final workspacePkg = RegExp(r'\[workspace\.package\]([\s\S]*?)(?:\n\[|$)')
      .firstMatch(cargo.readAsStringSync())
      ?.group(1);
  final cargoVersion = RegExp(
    r'^version\s*=\s*"([^"]+)"',
    multiLine: true,
  ).firstMatch(workspacePkg ?? '')?.group(1);
  final pubMatch = RegExp(
    r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)(?:\+([0-9]+))?',
    multiLine: true,
  ).firstMatch(pubspec.readAsStringSync());
  if (cargoVersion == null || pubMatch == null) {
    errors.add(
      '[version-sync] Could not parse the app version from Cargo.toml and apps/bistre_app/pubspec.yaml.',
    );
    return;
  }
  final pubVersion = pubMatch.group(1)!;
  if (cargoVersion != pubVersion) {
    errors.add(
      '[version-sync] Cargo.toml version $cargoVersion != apps/bistre_app/pubspec.yaml version $pubVersion.',
    );
  }
  if (rc.existsSync()) {
    final text = rc.readAsStringSync();
    // The Windows resource takes pubspec's version from the Flutter build; a literal copy
    // drifts at the next bump.
    if (!text.contains('#define VERSION_AS_STRING FLUTTER_VERSION') ||
        RegExp(r'#define VERSION_AS_(STRING\s+"|NUMBER\s+\d)').hasMatch(text)) {
      errors.add(
        '[version-sync] runner.rc must take its version from FLUTTER_VERSION, with no literal copy.',
      );
    }
    for (final boilerplate in const <String>['"bistre_app" "', 'dev.bistre']) {
      if (text.contains(boilerplate)) {
        errors.add(
          '[version-sync] runner.rc still contains generator boilerplate $boilerplate; use real Bistre product metadata.',
        );
      }
    }
  }
  if (mcp.existsSync()) {
    final text = mcp.readAsStringSync();
    if (!text.contains('"version": crate::CORE_VERSION')) {
      errors.add(
        '[version-sync] MCP clientInfo.version must use crate::CORE_VERSION.',
      );
    }
    if (RegExp(r'"version"\s*:\s*"[0-9]').hasMatch(text)) {
      errors.add(
        '[version-sync] crates/bistre-core/src/mcp/client.rs hardcodes a version literal.',
      );
    }
  }
  final readme = File('${root.path}/README.md');
  if (readme.existsSync()) {
    final text = readme.readAsStringSync();
    final patterns = <(String, RegExp)>[
      ('release URL', RegExp(r'/releases/download/v(\d+\.\d+\.\d+)/')),
      ('artifact filename', RegExp(r'bistre-v(\d+\.\d+\.\d+)-')),
      ('version badge', RegExp(r'version-v(\d+\.\d+\.\d+)-')),
      ('version badge alt text', RegExp(r'alt="Version v(\d+\.\d+\.\d+)"')),
    ];
    final seen = <String>{};
    for (final (kind, pattern) in patterns) {
      for (final match in pattern.allMatches(text)) {
        final found = match.group(1)!;
        if (found != cargoVersion && seen.add('$kind:$found')) {
          errors.add(
            '[version-sync] README.md $kind references v$found != Cargo.toml $cargoVersion.',
          );
        }
      }
    }
  }
}

/// 8d. Dependency-count budget on `Cargo.lock` so transitive crate bloat fails CI early.
void checkDependencyBudget(Directory root, List<String> errors) {
  final lockFile = File('${root.path}/Cargo.lock');
  if (!lockFile.existsSync()) return;
  final count = RegExp(
    r'^\[\[package\]\]',
    multiLine: true,
  ).allMatches(lockFile.readAsStringSync()).length;
  if (count > maxCargoLockPackages) {
    errors.add(
      '[deps-budget] Cargo.lock lists $count packages (> $maxCargoLockPackages budget). Audit new crates before raising.',
    );
  }
}

/// 8e. Desktop runners default to Impeller with a `BISTRE_IMPELLER=off` Skia fallback.
void checkDesktopRendererDefault(Directory root, List<String> errors) {
  final winMain = File('${root.path}/apps/bistre_app/windows/runner/main.cpp');
  if (winMain.existsSync()) {
    final text = winMain.readAsStringSync();
    if (!text.contains('ImpellerSwitch::Enabled') ||
        !text.contains('BISTRE_IMPELLER')) {
      errors.add(
        '[renderer] apps/bistre_app/windows/runner/main.cpp must default to ImpellerSwitch::Enabled with BISTRE_IMPELLER=off fallback.',
      );
    }
  }
  final linuxMain = File(
    '${root.path}/apps/bistre_app/linux/runner/my_application.cc',
  );
  if (linuxMain.existsSync()) {
    final text = linuxMain.readAsStringSync();
    if (!text.contains(
          'fl_dart_project_set_enable_impeller(project, !impeller_off)',
        ) ||
        !text.contains('BISTRE_IMPELLER')) {
      errors.add(
        '[renderer] apps/bistre_app/linux/runner/my_application.cc must default to Impeller with BISTRE_IMPELLER=off fallback.',
      );
    }
  }
}

String _ext(String rel) {
  final name = rel.split('/').last;
  final dot = name.lastIndexOf('.');
  return dot <= 0 ? '' : name.substring(dot).toLowerCase();
}

bool _isBinaryAsset(String ext) => const <String>{
  '.png', '.jpg', '.jpeg', '.webp', '.gif', '.ico', '.icns', '.ttf', '.otf', //
  '.woff2', '.vec', '.zip', '.gz', '.wav', '.mp3', '.mp4',
}.contains(ext);

/// 7c. Never weaken test verification: reject Dart `retry:` / unconditional `skip: true|'...'`,
/// nextest `retries`, Rust `#[ignore]`, and vacuous self-equality assertions (`x == x`).
void checkNoTestRetries(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final dartRetry = RegExp(r'\bretry:\s*\d');
  final dartUnconditionalSkip = RegExp(r'''\bskip\s*:\s*(?:true|['"])''');
  final dartSelfExpect = RegExp(
    r'\bexpect\s*\(\s*([A-Za-z_][A-Za-z0-9_]*|\d+)\s*,\s*\1\s*[,)]',
  );
  final nextestRetry = RegExp(r'^\s*retries\s*=', multiLine: true);
  final rustIgnore = RegExp(r'#\[\s*ignore\b');
  final rustSelfAssert = RegExp(
    r'\bassert_eq!\s*\(\s*([A-Za-z_][A-Za-z0-9_]*|\d+)\s*,\s*\1\s*[,)]',
  );
  for (final rel in files) {
    final isDartTest =
        rel.endsWith('_test.dart') &&
        // The guard's own tests embed offending snippets as fixtures.
        !rel.startsWith('tools/bistre_guard/test/');
    if (isDartTest) {
      final text = _read(root, rel);
      if (dartRetry.hasMatch(text)) {
        errors.add(
          '[test-retry] $rel retries a test; find and fix the root cause instead.',
        );
      }
      if (dartUnconditionalSkip.hasMatch(text)) {
        errors.add(
          '[test-skip] $rel unconditionally skips a test; fix or remove it instead.',
        );
      }
      for (final m in dartSelfExpect.allMatches(text)) {
        final line = '\n'.allMatches(text.substring(0, m.start)).length + 1;
        errors.add(
          '[vacuous-test] $rel:$line compares `${m.group(1)}` to itself.',
        );
      }
    }
    if (rel.endsWith('.rs') && rel.startsWith('crates/')) {
      final text = _read(root, rel);
      if (rustIgnore.hasMatch(text)) {
        errors.add(
          '[test-skip] $rel uses #[ignore]; tests must run unconditionally.',
        );
      }
      for (final m in rustSelfAssert.allMatches(text)) {
        final line = '\n'.allMatches(text.substring(0, m.start)).length + 1;
        errors.add(
          '[vacuous-test] $rel:$line compares `${m.group(1)}` to itself.',
        );
      }
    }
    if (rel.endsWith('nextest.toml') &&
        nextestRetry.hasMatch(_read(root, rel))) {
      errors.add(
        '[test-retry] $rel configures nextest retries; find and fix the root cause instead.',
      );
    }
  }
}

/// 7d. `let x = e.ok(); let Some(x) = x else { return };` turns an error into a silent early
/// return; in a test it passes the test without running its checks. Use `?` (tests return
/// `TestResult`) or handle the error.
void checkNoSilentRustSkips(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final silentSkip = RegExp(
    r'let (\w+) = [^;]*?\.ok\(\);\s*let Some\((?:mut )?\w+\) = \1 else \{\s*return\b'
    r'|let Ok\((?:mut )?(\w+)\) = \w+ else \{\s*return\b',
  );
  for (final rel in files) {
    if (!rel.endsWith('.rs')) continue;
    for (final m in silentSkip.allMatches(_read(root, rel))) {
      errors.add(
        '[silent-skip] $rel: `${m.group(1) ?? m.group(2)}` drops its error and returns early; use `?` or handle the error.',
      );
    }
  }
}

/// 8. Every non-generated Rust FFI entrypoint (`extern "C"` / `extern "system"`)
///    must guard its body with `catch_unwind`; ban `clippy::not_unsafe_ptr_arg_deref`.
void checkRustFfiCatchUnwind(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final ffiFn = RegExp(r'extern\s+"(?:C|system)"\s+fn\s+([A-Za-z0-9_]+)');
  final rawPtrSuppress = RegExp(
    r'#!?\[\s*(?:expect|allow)\s*\([^)]*\bclippy::not_unsafe_ptr_arg_deref\b',
  );
  for (final rel in files) {
    if (!rel.startsWith('crates/') ||
        !rel.endsWith('.rs') ||
        isExactGeneratedFile(rel)) {
      continue;
    }
    final content = rustProdPart(_read(root, rel));
    for (final m in ffiFn.allMatches(content)) {
      final name = m.group(1)!;
      final openBrace = content.indexOf('{', m.end);
      if (openBrace < 0) continue;
      var depth = 0;
      var bodyEnd = content.length;
      var inLineComment = false;
      var inString = false;
      for (var k = openBrace; k < content.length; k++) {
        final cu = content.codeUnitAt(k);
        if (inLineComment) {
          if (cu == 0x0A) inLineComment = false;
          continue;
        }
        if (inString) {
          if (cu == 0x5C) {
            k++;
            continue;
          }
          if (cu == 0x22) inString = false;
          continue;
        }
        if (cu == 0x2F &&
            k + 1 < content.length &&
            content.codeUnitAt(k + 1) == 0x2F) {
          inLineComment = true;
          k++;
          continue;
        }
        if (cu == 0x22) {
          inString = true;
          continue;
        }
        if (cu == 0x7B) depth++;
        if (cu == 0x7D) {
          depth--;
          if (depth == 0) {
            bodyEnd = k + 1;
            break;
          }
        }
      }
      final fnBody = content
          .substring(openBrace, bodyEnd)
          .replaceAll(RegExp(r'//[^\n]*'), '');
      if (!RegExp(r'\bcatch_unwind\s*\(').hasMatch(fnBody)) {
        errors.add(
          '[ffi-safety] $rel: FFI function `$name` must guard its body with `std::panic::catch_unwind(...)`.',
        );
      }
    }
    if (rawPtrSuppress.hasMatch(content)) {
      errors.add(
        '[ffi-safety] $rel: suppressions of `clippy::not_unsafe_ptr_arg_deref` are forbidden.',
      );
    }
  }
}

/// 9. Ratchet duplicate Cargo crate names in Cargo.lock (A-013 planned headroom above 19 baseline).
const int maxDuplicateCargoCrates = 21;

void checkCargoDuplicateRatchet(Directory root, List<String> errors) {
  final lockFile = File('${root.path}/Cargo.lock');
  if (!lockFile.existsSync()) return;
  final lock = lockFile.readAsStringSync();
  final pkgRe = RegExp(
    r'^\[\[package\]\]\r?\nname = "([^"]+)"\r?\nversion = "([^"]+)"',
    multiLine: true,
  );
  final versions = <String, Set<String>>{};
  for (final m in pkgRe.allMatches(lock)) {
    versions.putIfAbsent(m.group(1)!, () => <String>{}).add(m.group(2)!);
  }
  final dups = versions.entries.where((e) => e.value.length > 1).toList();
  if (dups.length > maxDuplicateCargoCrates) {
    errors.add(
      '[deps] Cargo.lock has ${dups.length} duplicate crate names (cap: $maxDuplicateCargoCrates).',
    );
  }
}

/// 10. Critical vault/env security invariants.
void checkSecurityInvariants(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final procUtilFile = File(
    '${root.path}/crates/bistre-core/src/platform/process_util.rs',
  );
  if (procUtilFile.existsSync() &&
      !procUtilFile.readAsStringSync().contains('"BISTRE_VAULT_PASSPHRASE"')) {
    errors.add(
      '[security] crates/bistre-core/src/platform/process_util.rs: SCRUBBED_ENV_VARS must include BISTRE_VAULT_PASSPHRASE.',
    );
  }
  final storageFile = File(
    '${root.path}/crates/bistre-core/src/platform/storage_files.rs',
  );
  if (storageFile.existsSync() &&
      !storageFile.readAsStringSync().contains('bistre_vault')) {
    errors.add(
      '[security] crates/bistre-core/src/platform/storage_files.rs: is_protected_file must protect `bistre_vault*` files.',
    );
  }
}

/// 11. Cross-language single-source-of-truth & CI script integrity invariants.
void checkCrossLanguageSingleSourceSync(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  for (final rel in files) {
    if (rel == 'crates/bistre-protocol/src/settings.rs' ||
        rel == 'tools/bistre_guard/lib/static_gates.dart' ||
        rel.contains('_test') ||
        rel.startsWith('docs/') ||
        rel.endsWith('.md')) {
      continue;
    }
    if (!rel.endsWith('.rs') && !rel.endsWith('.dart')) continue;
    final src = rel.endsWith('.rs')
        ? rustProdPart(_read(root, rel))
        : _read(root, rel);
    if (src.contains(
      'baros4294/bistre/releases/latest/download/manifest.json',
    )) {
      errors.add(
        '[single-source] $rel hardcodes OTA manifest URL; import DEFAULT_OTA_MANIFEST_URL from bistre-protocol.',
      );
    }
  }

  final winCpp = File(
    '${root.path}/apps/bistre_app/windows/runner/flutter_window.cpp',
  );
  final dartTheme = File(
    '${root.path}/apps/bistre_app/lib/design/theme/bistre_theme.dart',
  );
  if (winCpp.existsSync() && dartTheme.existsSync()) {
    final cppText = winCpp.readAsStringSync();
    final themeText = dartTheme.readAsStringSync().toUpperCase();
    for (final hex in const <String>['F6EFE2', '24160E', 'D8C8B2']) {
      if (cppText.toUpperCase().contains('0X$hex') &&
          !themeText.contains(hex)) {
        errors.add(
          '[single-source] flutter_window.cpp fallback color 0x$hex drifted from bistre_theme.dart parchmentDay.',
        );
      }
    }
  }

  final plannerFile = File(
    '${root.path}/tools/bistre_guard/scripts/ci_planner.py',
  );
  if (plannerFile.existsSync()) {
    final plannerText = plannerFile.readAsStringSync();
    if (!plannerText.contains('has_ffi_boundary') ||
        !plannerText.contains('touches_android_cfg')) {
      errors.add(
        '[ci-security] tools/bistre_guard/scripts/ci_planner.py must escalate FFI/ABI and Android platform-cfg edits to `android-arm64-16kb`.',
      );
    }
  }

  for (final rel in files) {
    if (!rel.startsWith('.github/scripts/') || !rel.endsWith('.sh')) continue;
    final text = _read(root, rel);
    if (text.contains('curl ') && !text.contains('sha256sum')) {
      errors.add(
        '[ci-security] $rel downloads via curl without `sha256sum` integrity verification.',
      );
    }
  }
}
