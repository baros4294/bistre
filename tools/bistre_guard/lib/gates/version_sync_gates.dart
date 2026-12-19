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
}
