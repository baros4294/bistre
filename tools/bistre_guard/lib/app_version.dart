import 'dart:io';

/// The app version: `X.Y.Z[-prerelease]` plus the Android build number (`versionCode`),
/// which only grows.
///
/// It lives in two files a tool reads: `Cargo.toml` `[workspace.package] version` (Rust,
/// `CORE_VERSION`) and `apps/bistre_app/pubspec.yaml` `version: X.Y.Z[-pre]+build` (Flutter,
/// the Windows resource, Android). Only [writeAppVersion] writes them; `just guard` keeps them equal.
class AppVersion implements Comparable<AppVersion> {
  const AppVersion(
    this.major,
    this.minor,
    this.patch,
    this.build, {
    this.preRelease,
  });

  final int major;
  final int minor;
  final int patch;
  final int build;
  final String? preRelease;

  static final RegExp semverPattern = RegExp(
    r'^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*))?$',
  );

  /// Parses `X.Y.Z` or SemVer 2.0.0 prerelease `X.Y.Z-rc.1`; null for invalid versions.
  static AppVersion? parse(String text, {int build = 0}) {
    final m = semverPattern.firstMatch(text.trim());
    if (m == null) return null;
    final pre = m.group(4);
    if (pre != null) {
      // SemVer 2.0.0 §9: numeric prerelease identifiers must not include leading zeros.
      for (final ident in pre.split('.')) {
        if (ident.length > 1 &&
            ident.startsWith('0') &&
            RegExp(r'^\d+$').hasMatch(ident)) {
          return null;
        }
      }
    }
    return AppVersion(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      build,
      preRelease: pre,
    );
  }

  String get semver => preRelease == null
      ? '$major.$minor.$patch'
      : '$major.$minor.$patch-$preRelease';

  bool get isPreRelease => preRelease != null;

  /// Debian package version string translating SemVer `-rc.1` to `~rc.1` so `2.6.0~rc.1 < 2.6.0`.
  String get debianVersion => preRelease == null
      ? semver
      : '$major.$minor.$patch~${preRelease!.replaceAll('-', '.')}';

  /// The next `patch`, `minor`, or `major` release version, with the next build number.
  AppVersion bumped(String part) => switch (part) {
    'major' => AppVersion(major + 1, 0, 0, build + 1),
    'minor' => AppVersion(major, minor + 1, 0, build + 1),
    'patch' => AppVersion(major, minor, patch + 1, build + 1),
    _ => throw ArgumentError.value(part, 'part', 'patch, minor, or major'),
  };

  /// Compares `X.Y.Z[-prerelease]` per SemVer 2.0.0 §11; build metadata never decides order.
  @override
  int compareTo(AppVersion other) {
    for (final (a, b) in [
      (major, other.major),
      (minor, other.minor),
      (patch, other.patch),
    ]) {
      if (a != b) return a.compareTo(b);
    }
    final aPre = preRelease;
    final bPre = other.preRelease;
    if (aPre == bPre) return 0;
    if (aPre == null) return 1;
    if (bPre == null) return -1;
    final aParts = aPre.split('.');
    final bParts = bPre.split('.');
    final minLen = aParts.length < bParts.length
        ? aParts.length
        : bParts.length;
    for (var i = 0; i < minLen; i++) {
      final ai = aParts[i];
      final bi = bParts[i];
      if (ai == bi) continue;
      final aNum = int.tryParse(ai);
      final bNum = int.tryParse(bi);
      if (aNum != null && bNum != null) return aNum.compareTo(bNum);
      if (aNum != null) return -1;
      if (bNum != null) return 1;
      return ai.compareTo(bi);
    }
    return aParts.length.compareTo(bParts.length);
  }

  @override
  String toString() => '$semver+$build';
}

final RegExp _workspaceSection = RegExp(
  r'\[workspace\.package\]([\s\S]*?)(?=\n\[|$)',
);
final RegExp _cargoVersionLine = RegExp(
  r'^version\s*=\s*"([^"]*)"',
  multiLine: true,
);
final RegExp _pubspecVersionLine = RegExp(
  r'^version:\s*(\S+?)(?:\+(\d+))?\s*$',
  multiLine: true,
);

/// Reads the version from `Cargo.toml` and `pubspec.yaml` texts; throws when either is
/// missing or they disagree on `X.Y.Z[-prerelease]`.
AppVersion parseAppVersion(String cargoToml, String pubspec) {
  final section = _workspaceSection.firstMatch(cargoToml)?.group(1) ?? '';
  final cargo = _cargoVersionLine.firstMatch(section)?.group(1);
  final pub = _pubspecVersionLine.firstMatch(pubspec);
  if (cargo == null || pub == null) {
    throw const FormatException('no version in Cargo.toml or pubspec.yaml');
  }
  final build = int.parse(pub.group(2) ?? '0');
  final fromCargo = AppVersion.parse(cargo, build: build);
  if (fromCargo == null || cargo != pub.group(1)) {
    throw FormatException(
      'Cargo.toml $cargo and pubspec.yaml ${pub.group(1)} differ',
    );
  }
  return fromCargo;
}

File _cargo(Directory root) => File('${root.path}/Cargo.toml');
File _lock(Directory root) => File('${root.path}/Cargo.lock');
File _pubspec(Directory root) =>
    File('${root.path}/apps/bistre_app/pubspec.yaml');

AppVersion readAppVersion(Directory root) => parseAppVersion(
  _cargo(root).readAsStringSync(),
  _pubspec(root).readAsStringSync(),
);

/// Writes [next] to `Cargo.toml`, the workspace's own packages in `Cargo.lock`,
/// `pubspec.yaml`, `README.md`, `packaging/windows/bistre.iss`, and
/// `packaging/linux/dev.bistre.bistre_app.metainfo.xml`.
void writeAppVersion(Directory root, AppVersion next, {DateTime? releaseDate}) {
  final current = readAppVersion(root);
  final cargo = _cargo(root).readAsStringSync();
  final section = _workspaceSection.firstMatch(cargo)!;
  final newSection = section
      .group(1)!
      .replaceFirst(_cargoVersionLine, 'version = "${next.semver}"');
  _cargo(root).writeAsStringSync(
    cargo.replaceRange(
      section.start,
      section.end,
      '[workspace.package]$newSection',
    ),
  );

  final lock = _lock(root);
  if (lock.existsSync()) {
    final own = RegExp(
      r'(name = "bistre-[a-z-]+"\r?\nversion = )"' +
          RegExp.escape(current.semver) +
          '"',
    );
    lock.writeAsStringSync(
      lock.readAsStringSync().replaceAllMapped(
        own,
        (m) => '${m.group(1)}"${next.semver}"',
      ),
    );
  }

  final pubspec = _pubspec(root).readAsStringSync();
  _pubspec(root).writeAsStringSync(
    pubspec.replaceFirst(_pubspecVersionLine, 'version: $next'),
  );

  final readme = File('${root.path}/README.md');
  if (readme.existsSync()) {
    _updateReadme(readme, next.semver);
  }

  final iss = File('${root.path}/packaging/windows/bistre.iss');
  if (iss.existsSync()) {
    final text = iss.readAsStringSync();
    final updated = text.replaceFirstMapped(
      RegExp(r'(#define MyAppVersion )"[^"]+"'),
      (m) => '${m.group(1)}"${next.semver}"',
    );
    if (updated != text) {
      iss.writeAsStringSync(updated);
    }
  }

  final metainfo = File(
    '${root.path}/packaging/linux/dev.bistre.bistre_app.metainfo.xml',
  );
  if (metainfo.existsSync()) {
    _updateLinuxMetainfo(
      metainfo,
      next.semver,
      _formatUtcDate(releaseDate ?? DateTime.now()),
    );
  }
}

final RegExp _releasesBlock = RegExp(
  r'(<releases\b[^>]*>)([\s\S]*?)(</releases>)',
);
final RegExp _releaseTag = RegExp(r'<release\b([^>]*?)(/?)>');
final RegExp _xmlVersionAttr = RegExp(r'\bversion\s*=\s*"([^"]+)"');
final RegExp _xmlDateAttr = RegExp(r'(\bdate\s*=\s*)"[^"]*"');

const _readmeSemverBody = r'\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?';
const _readmeSemverBeforePlatform =
    r'\d+\.\d+\.\d+(?:-(?!windows-|linux-|android-)[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?';
const _readmeSemverBeforeColor =
    r'\d+\.\d+\.\d+(?:-(?![0-9A-Fa-f]{6}\b)[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?';

final RegExp _readmeArtifactUrl = RegExp(
  '/releases/download/v$_readmeSemverBody/bistre-v$_readmeSemverBeforePlatform-',
);
final RegExp _readmeReleaseDirUrl = RegExp(
  '/releases/download/v$_readmeSemverBody/',
);
final RegExp _readmeBadgeVersion = RegExp(
  'version-v$_readmeSemverBeforeColor-',
);
final RegExp _readmeBadgeAlt = RegExp('alt="Version v$_readmeSemverBody"');
final RegExp _readmePolicyHeader = RegExp(
  r'Platform & ABI policy \(v' + _readmeSemverBody + r'\)',
);
final RegExp _readmePolicyUnsupported = RegExp(
  'unsupported in v$_readmeSemverBody',
);

/// Updates README.md release download URLs, checksum/asset links, version badge,
/// and Platform & ABI policy version strings to match [nextVersion].
void _updateReadme(File readme, String nextVersion) {
  final text = readme.readAsStringSync();
  final updated = text
      .replaceAll(
        _readmeArtifactUrl,
        '/releases/download/v$nextVersion/bistre-v$nextVersion-',
      )
      .replaceAll(_readmeReleaseDirUrl, '/releases/download/v$nextVersion/')
      .replaceAll(_readmeBadgeVersion, 'version-v$nextVersion-')
      .replaceAll(_readmeBadgeAlt, 'alt="Version v$nextVersion"')
      .replaceAll(_readmePolicyHeader, 'Platform & ABI policy (v$nextVersion)')
      .replaceAll(_readmePolicyUnsupported, 'unsupported in v$nextVersion');
  if (updated != text) {
    readme.writeAsStringSync(updated);
  }
}

String _formatUtcDate(DateTime dateTime) {
  final utc = dateTime.toUtc();
  final y = utc.year.toString().padLeft(4, '0');
  final m = utc.month.toString().padLeft(2, '0');
  final d = utc.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

void _updateLinuxMetainfo(File metainfo, String nextVersion, String isoDate) {
  final text = metainfo.readAsStringSync();
  final block = _releasesBlock.firstMatch(text);
  if (block == null) return;

  final openTag = block.group(1)!;
  final inner = block.group(2)!;
  final closeTag = block.group(3)!;
  final eol = text.contains('\r\n') ? '\r\n' : '\n';
  final firstRelease = _releaseTag.firstMatch(inner);

  String nextInner;
  if (firstRelease != null) {
    final attrs = firstRelease.group(1)!;
    final slash = firstRelease.group(2)!;
    final existingVersion = _xmlVersionAttr.firstMatch(attrs)?.group(1);
    if (existingVersion == nextVersion) {
      final updatedAttrs = _xmlDateAttr.hasMatch(attrs)
          ? attrs.replaceFirstMapped(
              _xmlDateAttr,
              (m) => '${m.group(1)}"$isoDate"',
            )
          : '${attrs.trimRight()} date="$isoDate"${slash.isEmpty ? '' : ' '}';
      nextInner = inner.replaceRange(
        firstRelease.start,
        firstRelease.end,
        '<release$updatedAttrs$slash>',
      );
    } else {
      final before = inner.substring(0, firstRelease.start);
      final lastNl = before.lastIndexOf('\n');
      final indent = lastNl == -1 ? '' : before.substring(lastNl + 1);
      final inserted =
          '<release version="$nextVersion" date="$isoDate" />$eol$indent';
      nextInner = inner.replaceRange(
        firstRelease.start,
        firstRelease.start,
        inserted,
      );
    }
  } else {
    final beforeBlock = text.substring(0, block.start);
    final lastNl = beforeBlock.lastIndexOf('\n');
    final baseIndent = lastNl == -1 ? '' : beforeBlock.substring(lastNl + 1);
    final childIndent = '$baseIndent  ';
    nextInner =
        '$eol$childIndent<release version="$nextVersion" date="$isoDate" />$eol$baseIndent';
  }

  final updated = text.replaceRange(
    block.start,
    block.end,
    '$openTag$nextInner$closeTag',
  );
  if (updated != text) {
    metainfo.writeAsStringSync(updated);
  }
}

/// The version a pull request ships: its own when above [base] (a jump set by hand), else
/// the patch after [base]. The build number always ends above both.
AppVersion versionAbove(AppVersion current, AppVersion base) {
  final build = (current.build > base.build ? current.build : base.build) + 1;
  if (current.compareTo(base) > 0) {
    return current.build > base.build
        ? current
        : AppVersion(
            current.major,
            current.minor,
            current.patch,
            build,
            preRelease: current.preRelease,
          );
  }
  return AppVersion(base.major, base.minor, base.patch + 1, build);
}
