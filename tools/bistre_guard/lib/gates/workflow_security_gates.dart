import 'dart:io';

/// Verifies GitHub Actions workflows satisfy strict security & reliability invariants
/// (mirrors `zizmor --persona auditor`).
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

String _relativePath(Directory root, File file) {
  final rootPath = root.absolute.path.replaceAll('\\', '/');
  final filePath = file.absolute.path.replaceAll('\\', '/');
  if (filePath.startsWith('$rootPath/')) {
    return filePath.substring(rootPath.length + 1);
  }
  return filePath;
}
