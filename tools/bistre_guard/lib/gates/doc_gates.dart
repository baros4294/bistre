import 'dart:io';

/// Verifies every relative Markdown link in repository documentation resolves on disk.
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

/// Verifies Spec/ADR indexes in `AGENTS.md`, ADR template structure, concrete doc paths,
/// zero boilerplate, skill frontmatter, and `bistre_lints` registration parity.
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

  // Spec 00 must keep the implementation-status table.
  final spec00 = File('${repoRoot.path}/docs/specs/00-architecture.md');
  if (spec00.existsSync() &&
      !spec00.readAsStringSync().contains('## 6. Implementation Status')) {
    errors.add(
      '[doc-status] docs/specs/00-architecture.md must keep "## 6. Implementation Status".',
    );
  }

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

  // Verify every registered bistre_lints rule is enabled in analysis_options.yaml and tested.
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

String _relativePath(Directory root, File file) {
  final rootPath = root.absolute.path.replaceAll('\\', '/');
  final filePath = file.absolute.path.replaceAll('\\', '/');
  if (filePath.startsWith('$rootPath/')) {
    return filePath.substring(rootPath.length + 1);
  }
  return filePath;
}
