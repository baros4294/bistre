import 'dart:io';

import 'package:bistre_guard/app_version.dart';
import 'package:test/test.dart';

AppVersion _v(String semver, int build) =>
    AppVersion.parse(semver, build: build)!;

void main() {
  test(
    'a pull request ships the patch after main, or its own larger version',
    () {
      final main = _v('0.2.0', 4);
      expect(versionAbove(_v('0.2.0', 4), main).toString(), '0.2.1+5');
      expect(
        versionAbove(_v('0.1.9', 9), main).toString(),
        '0.2.1+10',
        reason: 'an older branch still ends above main',
      );
      expect(
        versionAbove(_v('1.0.0', 5), main).toString(),
        '1.0.0+5',
        reason: 'a jump set by hand is kept',
      );
      expect(
        versionAbove(_v('1.0.0', 4), main).toString(),
        '1.0.0+5',
        reason: 'the build number still grows',
      );
    },
  );

  test('bump steps one part and resets the smaller ones', () {
    final v = _v('1.4.7', 12);
    expect(v.bumped('patch').toString(), '1.4.8+13');
    expect(v.bumped('minor').toString(), '1.5.0+13');
    expect(v.bumped('major').toString(), '2.0.0+13');
    expect(() => v.bumped('huge'), throwsArgumentError);
  });

  test('Cargo and pubspec must agree', () {
    expect(
      () => parseAppVersion(
        '[workspace.package]\nversion = "0.2.0"\n',
        'version: 0.3.0+1\n',
      ),
      throwsFormatException,
    );
  });

  test(
    'a written version lands in Cargo.toml, its own lock entries, and pubspec',
    () {
      final root = Directory.systemTemp.createTempSync('bistre-version-');
      addTearDown(() => root.deleteSync(recursive: true));
      File('${root.path}/Cargo.toml').writeAsStringSync(
        '[workspace]\nmembers = []\n\n[workspace.package]\nversion = "0.2.0"\nedition = "2024"\n\n[workspace.dependencies]\nserde = { version = "1" }\n',
      );
      File('${root.path}/Cargo.lock').writeAsStringSync(
        '[[package]]\nname = "bistre-core"\nversion = "0.2.0"\n\n[[package]]\nname = "zip"\nversion = "0.2.0"\n',
      );
      Directory('${root.path}/apps/bistre_app').createSync(recursive: true);
      File('${root.path}/apps/bistre_app/pubspec.yaml')
          .writeAsStringSync('name: bistre_app\nversion: 0.2.0+4\n');
      writeAppVersion(root, _v('0.3.0', 5));
      expect(readAppVersion(root).toString(), '0.3.0+5');
      final lock = File('${root.path}/Cargo.lock').readAsStringSync();
      expect(lock, contains('name = "bistre-core"\nversion = "0.3.0"'));
      expect(
        lock,
        contains('name = "zip"\nversion = "0.2.0"'),
        reason: 'other crates keep their versions',
      );
      expect(
        File('${root.path}/Cargo.toml').readAsStringSync(),
        contains('serde = { version = "1" }'),
      );
    },
  );

  test('writeAppVersion self-heals drifted README download URLs, badge, and policy strings', () {
    final root = Directory.systemTemp.createTempSync('bistre-version-readme-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/Cargo.toml')
        .writeAsStringSync('[workspace.package]\nversion = "2.0.1"\n');
    Directory('${root.path}/apps/bistre_app').createSync(recursive: true);
    File('${root.path}/apps/bistre_app/pubspec.yaml')
        .writeAsStringSync('name: bistre_app\nversion: 2.0.1+22\n');
    File('${root.path}/README.md').writeAsStringSync(
      'https://example.invalid/releases/download/v1.7.0/bistre-v1.7.0-windows-x64-setup.exe\n'
      'https://example.invalid/releases/download/v1.7.0/sha256sums-windows-x64.txt\n'
      'https://example.invalid/releases/download/v1.7.0/checksums.txt\n'
      'https://img.shields.io/badge/version-v1.7.0-9C5D18 alt="Version v1.7.0"\n'
      '**Platform ABI policy (v1.7.0):** Windows and Linux. **macOS and iOS are unsupported in v1.7.0.**\n'
      '**Platform & ABI policy (v1.6.0):** legacy heading stays untouched.\n'
      'Rust 1.100.0 | Flutter 3.50.1 | Expand-Contract migrations (v21)\n',
    );
    writeAppVersion(root, _v('2.1.0', 23));
    final readme = File('${root.path}/README.md').readAsStringSync();
    expect(readme, isNot(contains('1.7.0')));
    expect(
      readme,
      contains('/releases/download/v2.1.0/bistre-v2.1.0-windows-x64-setup.exe'),
    );
    expect(
      readme,
      contains('/releases/download/v2.1.0/sha256sums-windows-x64.txt'),
    );
    expect(readme, contains('/releases/download/v2.1.0/checksums.txt'));
    expect(readme, contains('version-v2.1.0-9C5D18'));
    expect(readme, contains('alt="Version v2.1.0"'));
    expect(readme, contains('**Platform ABI policy (v2.1.0):**'));
    expect(readme, contains('**macOS and iOS are unsupported in v2.1.0.**'));
    expect(
      readme,
      contains(
        '**Platform & ABI policy (v1.6.0):** legacy heading stays untouched.',
      ),
    );
    expect(
      readme,
      contains(
        'Rust 1.100.0 | Flutter 3.50.1 | Expand-Contract migrations (v21)',
      ),
    );
  });

  test('writeAppVersion round-trips prerelease versions across all README references', () {
    final root = Directory.systemTemp.createTempSync('bistre-version-pre-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/Cargo.toml')
        .writeAsStringSync('[workspace.package]\nversion = "2.7.0"\n');
    Directory('${root.path}/apps/bistre_app').createSync(recursive: true);
    File('${root.path}/apps/bistre_app/pubspec.yaml')
        .writeAsStringSync('name: bistre_app\nversion: 2.7.0+31\n');
    File('${root.path}/README.md').writeAsStringSync(
      'https://example.invalid/releases/download/v2.7.0/bistre-v2.7.0-linux-x64.AppImage\n'
      'https://example.invalid/releases/download/v2.7.0/sha256sums-linux-x64.txt\n'
      'https://img.shields.io/badge/version-v2.7.0-9C5D18 alt="Version v2.7.0"\n'
      '**Platform ABI policy (v2.7.0):** Linux. **macOS and iOS are unsupported in v2.7.0.**\n',
    );

    writeAppVersion(root, _v('2.8.0-rc.1', 32));
    final preReadme = File('${root.path}/README.md').readAsStringSync();
    expect(
      preReadme,
      contains(
        '/releases/download/v2.8.0-rc.1/bistre-v2.8.0-rc.1-linux-x64.AppImage',
      ),
    );
    expect(preReadme, contains('version-v2.8.0-rc.1-9C5D18'));
    expect(preReadme, contains('alt="Version v2.8.0-rc.1"'));
    expect(preReadme, contains('**Platform ABI policy (v2.8.0-rc.1):**'));
    expect(
      preReadme,
      contains('**macOS and iOS are unsupported in v2.8.0-rc.1.**'),
    );

    writeAppVersion(root, _v('2.8.0', 33));
    final stableReadme = File('${root.path}/README.md').readAsStringSync();
    expect(stableReadme, isNot(contains('2.8.0-rc.1')));
    expect(
      stableReadme,
      contains('/releases/download/v2.8.0/bistre-v2.8.0-linux-x64.AppImage'),
    );
    expect(stableReadme, contains('version-v2.8.0-9C5D18'));
    expect(stableReadme, contains('**Platform ABI policy (v2.8.0):**'));
    expect(
      stableReadme,
      contains('**macOS and iOS are unsupported in v2.8.0.**'),
    );
  });

  test('parses SemVer 2.0.0 prereleases, orders them, rejects leading zeros, and translates Debian ~', () {
    final rc2 = AppVersion.parse('2.6.0-rc.2', build: 30);
    final rc10 = AppVersion.parse('2.6.0-rc.10', build: 31);
    final stable = AppVersion.parse('2.6.0', build: 32);
    expect(rc2, isNotNull);
    expect(rc10, isNotNull);
    expect(stable, isNotNull);
    expect(rc2!.isPreRelease, isTrue);
    expect(stable!.isPreRelease, isFalse);
    expect(rc2.compareTo(rc10!), lessThan(0));
    expect(rc10.compareTo(stable), lessThan(0));
    expect(rc2.debianVersion, '2.6.0~rc.2');
    expect(stable.debianVersion, '2.6.0');
    expect(AppVersion.parse('2.6.0-rc.01'), isNull);
    expect(
      parseAppVersion(
        '[workspace.package]\nversion = "2.6.0-rc.1"\n',
        'version: 2.6.0-rc.1+40\n',
      ).toString(),
      '2.6.0-rc.1+40',
    );
  });

  test('writeAppVersion updates bistre.iss default version and bistre-ipc-client Cargo.lock', () {
    final root = Directory.systemTemp.createTempSync('bistre-version-iss-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/Cargo.toml')
        .writeAsStringSync('[workspace.package]\nversion = "2.5.0"\n');
    File('${root.path}/Cargo.lock').writeAsStringSync(
      '[[package]]\nname = "bistre-ipc-client"\nversion = "2.5.0"\n',
    );
    Directory('${root.path}/apps/bistre_app').createSync(recursive: true);
    File('${root.path}/apps/bistre_app/pubspec.yaml')
        .writeAsStringSync('name: bistre_app\nversion: 2.5.0+26\n');
    Directory('${root.path}/packaging/windows').createSync(recursive: true);
    File('${root.path}/packaging/windows/bistre.iss').writeAsStringSync(
      '#ifndef MyAppVersion\r\n  #define MyAppVersion "2.5.0"\r\n#endif\r\n',
    );
    writeAppVersion(root, _v('2.6.0-rc.1', 27));
    expect(
      File('${root.path}/Cargo.lock').readAsStringSync(),
      contains('name = "bistre-ipc-client"\nversion = "2.6.0-rc.1"'),
    );
    expect(
      File('${root.path}/packaging/windows/bistre.iss').readAsStringSync(),
      contains('#define MyAppVersion "2.6.0-rc.1"'),
    );
  });

  test('writeAppVersion prepends Linux metainfo release, preserves history, and updates same-version date in place', () {
    final root = Directory.systemTemp.createTempSync('bistre-version-meta-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/Cargo.toml')
        .writeAsStringSync('[workspace.package]\nversion = "2.6.0"\n');
    Directory('${root.path}/apps/bistre_app').createSync(recursive: true);
    File('${root.path}/apps/bistre_app/pubspec.yaml')
        .writeAsStringSync('name: bistre_app\nversion: 2.6.0+26\n');
    Directory('${root.path}/packaging/linux').createSync(recursive: true);
    final metainfo = File(
      '${root.path}/packaging/linux/dev.bistre.bistre_app.metainfo.xml',
    );
    metainfo.writeAsStringSync(
      '<?xml version="1.0" encoding="UTF-8"?>\n'
      '<component type="desktop-application">\n'
      '  <releases>\n'
      '    <release version="2.6.0" date="2026-12-20" />\n'
      '    <release version="2.5.0" date="2026-12-10" />\n'
      '  </releases>\n'
      '</component>\n',
    );

    writeAppVersion(
      root,
      _v('2.7.0-rc.1', 27),
      releaseDate: DateTime.utc(2026, 12, 21, 15, 30),
    );
    final afterPrepend = metainfo.readAsStringSync();
    expect(
      afterPrepend,
      contains(
        '  <releases>\n'
        '    <release version="2.7.0-rc.1" date="2026-12-21" />\n'
        '    <release version="2.6.0" date="2026-12-20" />\n'
        '    <release version="2.5.0" date="2026-12-10" />\n'
        '  </releases>',
      ),
    );

    // Re-writing the same version updates the top date in place with no duplicate entry.
    writeAppVersion(
      root,
      _v('2.7.0-rc.1', 28),
      releaseDate: DateTime.utc(2026, 12, 22, 8),
    );
    final afterSameVersion = metainfo.readAsStringSync();
    expect(
      RegExp('version="2\\.7\\.0-rc\\.1"').allMatches(afterSameVersion).length,
      1,
    );
    expect(
      afterSameVersion,
      contains('    <release version="2.7.0-rc.1" date="2026-12-22" />'),
    );

    // Reversed attribute order (date before version) also updates in place.
    metainfo.writeAsStringSync(
      '<?xml version="1.0" encoding="UTF-8"?>\n'
      '<component type="desktop-application">\n'
      '  <releases>\n'
      '    <release date="2026-12-22" version="2.7.0-rc.1" />\n'
      '  </releases>\n'
      '</component>\n',
    );
    writeAppVersion(
      root,
      _v('2.7.0-rc.1', 29),
      releaseDate: DateTime.utc(2026, 12, 23, 0, 5),
    );
    expect(
      metainfo.readAsStringSync(),
      contains('    <release date="2026-12-23" version="2.7.0-rc.1" />'),
    );
  });
}
