import 'dart:io';

/// Verifies toolchain & SDK versions remain single-source across configs, CI, and docs.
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

  final cargoFile = File('${repoRoot.path}/Cargo.toml');
  final issFile = File('${repoRoot.path}/packaging/windows/bistre.iss');
  if (cargoFile.existsSync() && issFile.existsSync()) {
    final workspacePkg = RegExp(r'\[workspace\.package\]([\s\S]*?)(?:\n\[|$)')
        .firstMatch(cargoFile.readAsStringSync())
        ?.group(1);
    final cargoVer = RegExp(
      r'^version\s*=\s*"([^"]+)"',
      multiLine: true,
    ).firstMatch(workspacePkg ?? '')?.group(1);
    final issVer = RegExp(r'#define\s+MyAppVersion\s+"([^"]+)"')
        .firstMatch(issFile.readAsStringSync())
        ?.group(1);
    if (cargoVer != null && issVer != null && cargoVer != issVer) {
      errors.add(
        '[version-sync] packaging/windows/bistre.iss MyAppVersion "$issVer" != Cargo.toml "$cargoVer".',
      );
    }
  }
}

/// One app version: Cargo and pubspec equal (written by `just bump`), the Win32 resource
/// and MCP `clientInfo` reading it rather than copying it, and README links matching SemVer
/// (including prerelease tags, `A-065`).
void checkSingleVersionSource(Directory root, List<String> errors) {
  final cargo = File('${root.path}/Cargo.toml');
  final pubspec = File('${root.path}/apps/bistre_app/pubspec.yaml');
  final rc = File('${root.path}/apps/bistre_app/windows/runner/runner.rc');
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
  const mcpHandshakeFiles = <String>[
    'crates/bistre-core/src/mcp/client.rs',
    'crates/bistre-core/src/mcp/http_session.rs',
    'crates/bistre-core/src/mcp/mcp_era.rs',
    'crates/bistre-core/src/mcp/mcp_stdio.rs',
  ];
  var sawMcpFile = false;
  var mcpUsesCoreVersion = false;
  for (final rel in mcpHandshakeFiles) {
    final file = File('${root.path}/$rel');
    if (!file.existsSync()) continue;
    sawMcpFile = true;
    final prodText = file.readAsStringSync().split('#[cfg(test)]').first;
    final hasCoreVersion = prodText.contains('"version": crate::CORE_VERSION');
    if (hasCoreVersion) {
      mcpUsesCoreVersion = true;
    }
    if (prodText.contains('clientInfo') && !hasCoreVersion) {
      errors.add(
        '[version-sync] $rel MCP clientInfo.version must use crate::CORE_VERSION.',
      );
    }
    if (RegExp(r'"version"\s*:\s*"[0-9]').hasMatch(prodText)) {
      errors.add('[version-sync] $rel hardcodes a version literal.');
    }
  }
  if (sawMcpFile && !mcpUsesCoreVersion) {
    errors.add(
      '[version-sync] MCP clientInfo.version must use crate::CORE_VERSION.',
    );
  }
  final readme = File('${root.path}/README.md');
  if (readme.existsSync()) {
    final text = readme.readAsStringSync();
    const semverRe = r'(\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)';
    const semverBeforePlatform =
        r'(\d+\.\d+\.\d+(?:-(?!windows-|linux-|android-)[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)';
    const semverBeforeColor =
        r'(\d+\.\d+\.\d+(?:-(?![0-9A-Fa-f]{6}\b)[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)';
    final patterns = <(String, RegExp)>[
      ('release URL', RegExp('/releases/download/v$semverRe/')),
      (
        'artifact filename',
        RegExp('bistre-v$semverBeforePlatform-(?:windows|linux|android)'),
      ),
      ('version badge', RegExp('version-v$semverBeforeColor-[0-9A-Fa-f]{6}')),
      ('version badge alt text', RegExp('alt="Version v$semverRe"')),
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

/// Dependency-count budget on `Cargo.lock` (A-013 planned headroom above 372 current packages).
const int maxCargoLockPackages = 395;

/// Ratchet duplicate Cargo crate names in Cargo.lock (A-013 planned headroom above 19 baseline).
const int maxDuplicateCargoCrates = 21;

/// Dependency-count budget on `Cargo.lock` so transitive crate bloat fails CI early.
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

/// Desktop runners default to Impeller with a `BISTRE_IMPELLER=off` Skia fallback.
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

/// Ratchets duplicate Cargo crate names in `Cargo.lock`.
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

/// Critical vault/env security invariants.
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

/// Verifies Android manifest TTS `<queries>` and Windows Inno Setup `/PURGEDATA` handoffs.
void checkPlatformManifestHandoffs(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  const manifestRel =
      'apps/bistre_app/android/app/src/main/AndroidManifest.xml';
  final manifestFile = File('${root.path}/$manifestRel');
  if (files.contains(manifestRel) && manifestFile.existsSync()) {
    final text = manifestFile.readAsStringSync();
    final hasQueriesTts = RegExp(
      r'<queries\b[^>]*>[\s\S]*?<action\s+android:name="android\.intent\.action\.TTS_SERVICE"\s*/>[\s\S]*?</queries>',
    ).hasMatch(text);
    if (!hasQueriesTts) {
      errors.add(
        '[manifest-handoff] $manifestRel:1 must declare `<action android:name="android.intent.action.TTS_SERVICE" />` inside `<queries>`.',
      );
    }
  }

  const issRel = 'packaging/windows/bistre.iss';
  final issFile = File('${root.path}/$issRel');
  if (files.contains(issRel) && issFile.existsSync()) {
    final text = issFile.readAsStringSync();
    final hasPurgeSwitch = text.contains('/PURGEDATA');
    final hasUninstallPurge =
        text.contains('CurUninstallStepChanged') && text.contains('DelTree');
    if (!hasPurgeSwitch || !hasUninstallPurge) {
      errors.add(
        '[manifest-handoff] $issRel:1 must expose the `/PURGEDATA` user-data purge prompt in `CurUninstallStepChanged`.',
      );
    }
  }
}
