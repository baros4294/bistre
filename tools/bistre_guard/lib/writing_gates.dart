import 'dart:io';

import 'generated_files.dart';

/// Structural document budgets, factual writing hygiene (no slop words or chrome emoji),
/// and filename conventions. Pure cosmetic Markdown styling checks and the 10,000-char
/// character counter were retired in favor of structural line/invariant limits.

/// Maximum lines allowed in root `AGENTS.md` (lean invariant router).
const int maxAgentsLines = 70;

/// Maximum numbered invariants in `AGENTS.md`.
const int maxAgentsInvariants = 10;

/// Maximum lines allowed in `state/SESSION_STATE.md`.
const int maxSessionStateLines = 65;

/// Names tools or starter-kit conventions look up exactly; other names are lowercase.
const Set<String> toolRequiredNames = <String>{
  'AGENTS.md',
  'CLAUDE.md',
  'DESIGN.md',
  'STACK.md',
  'DESIGN_TOKENS.md',
  'SESSION_STATE.md',
  'README.md',
  'LICENSE',
  'CONTRIBUTING.md',
  'SECURITY.md',
  'CODE_OF_CONDUCT.md',
  'THIRD_PARTY_NOTICES.md',
  'SKILL.md',
  'PULL_REQUEST_TEMPLATE.md',
  'ISSUE_TEMPLATE',
  'Cargo.toml',
  'Cargo.lock',
  'CMakeLists.txt',
  'AndroidManifest.xml',
};

/// This file and its test name the banned words and characters, so they are not scanned.
const Set<String> _selfFiles = <String>{
  'tools/bistre_guard/lib/writing_gates.dart',
  'tools/bistre_guard/test/writing_gates_test.dart',
};

/// Marketing and filler words that say nothing a plain word would not.
final RegExp slopWords = RegExp(
  r'\b(seamless(ly)?|effortless(ly)?|delv(e|es|ed|ing)|world-class|cutting-edge'
  r'|state-of-the-art|best-in-class|game-?changers?|supercharg(e|es|ed|ing)'
  r'|unleash(es|ed|ing)?|leverag(e|es|ed|ing)|utiliz(e|es|ed|ing|ation)'
  r'|robust(ly|ness)?|bullet-?proof|rock-solid|battle-tested|blazing(ly)?'
  r'|tapestry|streamlin(e|es|ed|ing)|empower(s|ed|ing)?|holistic(ally)?'
  r'|synerg(y|ies|istic)|paradigm|next-gen|future-proof|meticulous(ly)?)\b',
  caseSensitive: false,
);

/// Pictographic emoji blocks (symbols, dingbats, and the supplemental planes).
bool _isEmoji(int rune) =>
    (rune >= 0x1F300 && rune <= 0x1FAFF) || (rune >= 0x2600 && rune <= 0x27BF);

const Set<String> _binaryExts = <String>{
  '.png', '.jpg', '.jpeg', '.webp', '.gif', '.ico', '.icns', '.ttf', '.otf', //
  '.woff2', '.vec', '.zip', '.gz', '.wav', '.mp3', '.mp4', '.jar', '.so',
};

bool _isProse(String rel) {
  if (_selfFiles.contains(rel) || isExactGeneratedFile(rel)) return false;
  if (rel.contains('/fixtures/') || rel.endsWith('.lock')) return false;
  if (rel.endsWith('verification-metadata.xml')) return false;
  final dot = rel.lastIndexOf('.');
  final ext = dot < 0 ? '' : rel.substring(dot).toLowerCase();
  return !_binaryExts.contains(ext);
}

/// Filler/slop words and emoji in source and docs.
void checkProse(Directory root, List<String> files, List<String> errors) {
  for (final rel in files) {
    if (!_isProse(rel)) continue;
    final String text;
    try {
      text = File('${root.path}/$rel').readAsStringSync();
    } on FileSystemException {
      // Not UTF-8 text (a binary without a known extension): nothing to read.
      continue;
    }
    final hasSlop = slopWords.hasMatch(text);
    final hasHighCodeUnit = text.codeUnits.any((cu) => cu >= 0x2600);
    if (!hasSlop && !hasHighCodeUnit) continue;
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final at = '$rel:${i + 1}';
      if (hasSlop) {
        final slop = slopWords.firstMatch(line);
        if (slop != null) {
          errors.add(
            '[writing] $at uses "${slop.group(0)}"; say what it does instead.',
          );
        }
      }
      if (hasHighCodeUnit && line.runes.any(_isEmoji)) {
        errors.add('[writing] $at has an emoji; use words.');
      }
    }
  }
}

/// Every file and folder name is lowercase with no spaces, unless a tool needs the exact
/// name ([toolRequiredNames]) or it is a Kotlin class file.
void checkFileNames(Directory root, List<String> files, List<String> errors) {
  final ok = RegExp(r'^\.?[a-z0-9][a-z0-9._-]*$');
  for (final rel in files) {
    final segments = rel.split('/');
    for (var i = 0; i < segments.length; i++) {
      final name = segments[i];
      final isFile = i == segments.length - 1;
      if (ok.hasMatch(name) || toolRequiredNames.contains(name)) continue;
      if (isFile && name.endsWith('.kt') && rel.contains('/kotlin/')) continue;
      errors.add(
        '[naming] $rel: "$name" must be lowercase with "-", "_" or "." only.',
      );
      break;
    }
  }
}

/// Structural doc budgets: `AGENTS.md` <= [maxAgentsLines] lines and <= [maxAgentsInvariants]
/// numbered invariants, `state/SESSION_STATE.md` <= [maxSessionStateLines] lines, and
/// `tasks.md` holds open work only.
void checkDocBudgets(Directory root, List<String> files, List<String> errors) {
  final agents = File('${root.path}/AGENTS.md');
  if (agents.existsSync()) {
    final lines = agents.readAsStringSync().trimRight().split('\n');
    if (lines.length > maxAgentsLines) {
      errors.add(
        '[doc-budget] AGENTS.md has ${lines.length} lines (> $maxAgentsLines); move stack details to docs/STACK.md.',
      );
    }
    final numbered = lines
        .where((l) => RegExp(r'^\d+\.\s+').hasMatch(l))
        .length;
    if (numbered > maxAgentsInvariants) {
      errors.add(
        '[doc-budget] AGENTS.md lists $numbered numbered invariants (> $maxAgentsInvariants).',
      );
    }
  }

  final sessionState = File('${root.path}/state/SESSION_STATE.md');
  if (sessionState.existsSync()) {
    final lines = sessionState.readAsStringSync().trimRight().split('\n');
    if (lines.length > maxSessionStateLines) {
      errors.add(
        '[doc-budget] state/SESSION_STATE.md has ${lines.length} lines (> $maxSessionStateLines); compact working memory.',
      );
    }
  }

  final tasks = File('${root.path}/tasks.md');
  if (tasks.existsSync()) {
    final finished = RegExp(r'^\s*-\s+(\[(v|g)\]|done:)');
    final lines = tasks.readAsStringSync().split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (finished.hasMatch(lines[i])) {
        errors.add(
          '[doc-budget] tasks.md:${i + 1} lists finished work; delete it.',
        );
      }
    }
  }
}

final RegExp externalInspirationBrands = RegExp(
  r'\b(OpenCode|Kelivo|Hermes|SillyTavern|Manus|LobeChat|Cherry\s*Studio|OpenWebUI|LibreChat)\b',
  caseSensitive: false,
);

/// Rejects external-inspiration brand mentions outside `THIRD_PARTY_NOTICES.md`.
void checkExternalInspirationMentions(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  const allowlisted = <String>{
    'THIRD_PARTY_NOTICES.md',
    'tools/bistre_guard/lib/writing_gates.dart',
    'tools/bistre_guard/test/writing_gates_test.dart',
  };
  const textExts = <String>{
    '.rs', '.dart', '.kt', '.cpp', '.cc', '.h', '.sh', //
    '.md', '.json', '.toml', '.yaml', '.yml', '.txt',
  };
  for (final rel in files) {
    if (allowlisted.contains(rel) || isExactGeneratedFile(rel)) continue;
    if (!textExts.any(rel.endsWith)) continue;
    final f = File('${root.path}/$rel');
    if (!f.existsSync()) continue;
    final String text;
    try {
      text = f.readAsStringSync();
    } on FileSystemException {
      continue;
    }
    if (!externalInspirationBrands.hasMatch(text)) continue;
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final m = externalInspirationBrands.firstMatch(lines[i]);
      if (m != null) {
        errors.add(
          '[external-mention] $rel:${i + 1}: external inspiration mention `${m.group(0)}` is forbidden outside THIRD_PARTY_NOTICES.md.',
        );
      }
    }
  }
}
