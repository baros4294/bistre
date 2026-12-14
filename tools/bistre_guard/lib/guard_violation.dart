import 'dart:convert';

/// One structured guard finding supporting both human-readable output and `--format jsonl`
/// 1-shot agent remediation (`file`, `line`, `rule`, `severity`, `message`, `fix_hint`).
class GuardViolation {
  const GuardViolation({
    required this.file,
    required this.line,
    required this.rule,
    required this.severity,
    required this.message,
    required this.fixHint,
  });

  final String file;
  final int line;
  final String rule;
  final String severity;
  final String message;
  final String fixHint;

  Map<String, Object?> toJson() => <String, Object?>{
    'file': file,
    'line': line,
    'rule': rule,
    'severity': severity,
    'message': message,
    'fix_hint': fixHint,
  };

  String toJsonLine() => jsonEncode(toJson());

  String formatHuman() {
    final loc = file.isEmpty ? '' : (line > 0 ? '$file:$line ' : '$file ');
    return '[$rule] $loc$message';
  }

  /// Parses a legacy `[rule] path:line message` error string into a structured [GuardViolation].
  factory GuardViolation.fromLegacyError(String raw) {
    var rule = 'guard';
    var rest = raw.trim();
    final ruleMatch = RegExp(r'^\[([a-z0-9_-]+)\]\s*(.*)$').firstMatch(rest);
    if (ruleMatch != null) {
      rule = ruleMatch.group(1)!;
      rest = ruleMatch.group(2)!.trim();
    }

    var file = '';
    var line = 0;
    var message = rest;
    final locMatch = RegExp(
      r'^([A-Za-z0-9_./\-]+(?:\.[A-Za-z0-9_]+)?)(?::(\d+))?(?::)?\s+(.*)$',
    ).firstMatch(rest);
    if (locMatch != null &&
        (locMatch.group(1)!.contains('/') ||
            locMatch.group(1)!.contains('.') ||
            locMatch.group(1) == 'justfile')) {
      file = locMatch.group(1)!;
      line = int.tryParse(locMatch.group(2) ?? '') ?? 0;
      message = locMatch.group(3)!;
    }

    return GuardViolation(
      file: file,
      line: line,
      rule: rule,
      severity: 'error',
      message: message,
      fixHint: fixHintForRule(rule),
    );
  }
}

/// Returns a deterministic 1-shot remediation hint for each guard rule.
String fixHintForRule(String rule) {
  return switch (rule) {
    'policy-lock' => 'Revert unauthorized guard/lint/hook/config edits, or run interactive `just policy-rehash` in a human TTY if the policy change is approved.',
    'ratchet-dir-files' => 'Group new files into a focused subdirectory so directory file counts stay <= 25 (or shrink pre-2B directories).',
    'ratchet-file-lines' => 'Split new logic into a cohesive module so source files stay <= 450 lines.',
    'ratchet-root-md' => 'Move new documentation under `docs/` instead of adding root-level Markdown files.',
    'lint-bypass' || 'rust-lint-bypass' => 'Remove the forbidden lint suppression (`type=lint`, `all`, `cfg_attr(..., allow(...))`, or safety/dead-code ignore) and fix the root cause.',
    'ffi-safety' => 'Guard `extern "C"/"system"` FFI entrypoints with `std::panic::catch_unwind` and remove `not_unsafe_ptr_arg_deref` suppressions.',
    'rust-regex-outside-lazylock' =>
      'Hoist `Regex::new(...)` into a `static RE: LazyLock<...>` initializer.',
    'rust-secret-derive-debug' => 'Remove `Debug` from `#[derive(...)]` and implement `fmt::Debug` manually redacting secrets.',
    'rust-sqlite-without-rowid' => 'Remove `WITHOUT ROWID` from tables containing variable-length TEXT or BLOB columns.',
    'rust-literal-store-true' => 'Default `"store"` to `false` or gate behind an explicit user privacy opt-in.',
    'rust-shell-allowlist-filename' => 'Reject command paths with separators or resolve against trusted system directories instead of `.file_name()`.',
    'error-silencing' => 'Propagate errors with `?` or log a typed `DiagnosticKey`; never silence with `let _ =`, `.ok()`, or `unwrap_or*`.',
    'sprawl' => 'Extract a standalone class/notifier instead of adding `part of`, and prune stale entries from `legacyPartOfAllowlist`.',
    'i18n' || 'i18n-sync' || 'rust-parity' => 'Update `l10n/catalog/*.bistre-l10n.json` to match `en` and Rust `DiagnosticKey`, then run `just i18n-gen`.',
    'code-slop' =>
      'Resolve the marker comment or track remaining open work in `tasks.md`.',
    'doc-link' || 'doc-path' || 'doc-anchor' || 'doc-index' => 'Fix the broken path, heading anchor, or spec/ADR index entry in the same change.',
    'doc-budget' => 'Keep `AGENTS.md` <= 70 lines (<= 10 invariants) and `state/SESSION_STATE.md` <= 65 lines.',
    'ci-security' => r'Pin GitHub Actions to 40-char SHAs, pass `${{ ... }}` via `env:`, set `timeout-minutes:`, and keep root permissions read-only.',
    'eol-hygiene' || 'encoding' => 'Save as UTF-8 without BOM using LF line endings (CRLF only for `.bat`/`.cmd`/`.iss`/`.rc`).',
    'generated-integrity' => 'Regenerate with `just codegen-frb` or `just i18n-gen`; never hand-edit generated files.',
    _ => 'Fix the reported violation and re-run `just guard`.',
  };
}
