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
    final base = '[$rule] $loc$message';
    if (fixHint.isEmpty || message.contains('Fix:')) {
      return base;
    }
    return '$base Fix: $fixHint';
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

/// Returns a deterministic self-steering remediation hint for each guard rule.
String fixHintForRule(String rule) {
  return switch (rule) {
    'policy-lock' => 'Revert unauthorized guard/lint/hook/config edits; never modify policy files to silence a check (approved policy updates use interactive TTY `just policy-rehash`).',
    'ratchet-dir-files' => 'Group new files into a cohesive domain subdirectory so directory file counts stay <= 25; do not merge unrelated code to dodge directory caps.',
    'ratchet-file-lines' || 'ratchet-file-sloc' => 'Split by domain behavior into a cohesive sibling module (<= 450 production SLOC, <= 650 test SLOC); do not delete assertions, pack lines, golf identifiers, spill into test/support/, or create <30-SLOC pass-through wrappers.',
    'ratchet-subsystem-sloc' => 'Remove duplicate or dead code and reuse shared helpers instead of growing subsystem total SLOC; never strip comments or pack lines.',
    'splinter-file' => 'Merge this <30-SLOC pass-through splinter into its owning cohesive domain module (or make it a pure re-export barrel); do not split thin single-caller files to dodge SLOC caps.',
    'ratchet-root-md' => 'Move new documentation under `docs/` instead of adding root-level Markdown files.',
    'lint-bypass' || 'rust-lint-bypass' => 'Remove the forbidden lint suppression (`type=lint`, `all`, `warnings`, `clippy::complexity`, `cfg_attr(..., allow(...))`, or safety/dead-code ignore) and fix the root cause.',
    'ffi-safety' => 'Guard `extern "C"/"system"` FFI entrypoints with `std::panic::catch_unwind` and remove `not_unsafe_ptr_arg_deref` suppressions.',
    'rust-regex-outside-lazylock' => 'Hoist `Regex::new(...)` into a `static RE: LazyLock<...>` or `OnceLock` initializer; never compile regexes inside runtime functions.',
    'rust-secret-derive-debug' => 'Remove `Debug` from `#[derive(...)]` and implement `fmt::Debug` manually redacting secrets with `"[REDACTED]"`.',
    'rust-sqlite-without-rowid' => 'Remove `WITHOUT ROWID` from SQLite tables containing variable-length TEXT or BLOB columns to avoid B-tree write amplification.',
    'rust-sqlite-errorcode-cast' => 'Use `rusqlite::ffi::SQLITE_*` integer constants (e.g. `SQLITE_FULL`, `SQLITE_READONLY`, `SQLITE_CORRUPT`) instead of casting `rusqlite::ErrorCode` discriminants.',
    'clippy-complexity' => 'Decompose new/modified functions to <= 80 lines, <= 6 arguments, and cognitive complexity <= 20; never add `#[allow(clippy::...)]` or grow legacy crate baselines.',
    'plan-path' => 'Replace the stale or nonexistent path/recipe in the plan document with a verified repository path or `justfile` recipe.',
    'rust-async-blocking' => 'Move blocking `std::fs`, `Connection::open`, or `Command::output` calls into `tokio::task::spawn_blocking` or use async equivalents.',
    'rust-reqwest-client' => 'Obtain HTTP clients from the shared pool in `crates/bistre-core/src/platform/http_clients.rs` instead of calling `reqwest::Client::new`/`builder`.',
    'rust-literal-store-true' => 'Default `"store"` to `false` or gate behind an explicit user privacy opt-in.',
    'rust-shell-allowlist-filename' => 'Reject command paths with separators or resolve against trusted system directories instead of `.file_name()`.',
    'error-silencing' => 'Propagate errors with `?` or log a typed `DiagnosticKey`; never silence with `let _ =`, `_ =`, `.ok()`, or `unwrap_or*`.',
    'sprawl' => 'Extract a standalone class/notifier instead of adding `part of`, and prune stale entries from `legacyPartOfAllowlist`.',
    'weak-test' || 'test-bounds' => 'Keep every test case between 1..20 real behavioral assertions and <= 100 SLOC; split multi-scenario mega-tests into focused domain tests and never write zero-assertion smoke tests or tautologies.',
    'test-density' => 'Keep every Flutter domain test file at >= 3 assertions per 100 executable SLOC; extract bloated setup into `test/support/` fixtures or add real behavioral assertions.',
    'test-runtime' => 'Keep every logical Flutter test file within the <= 10.0s execution budget; eliminate redundant pumps, oversized synthetic fixtures, or sleeps.',
    'test-shard-parity' => 'Register every non-gallery `apps/bistre_app/test/**/*_test.dart` suite exactly once across `apps/bistre_app/test/shards/shard_{1..4}_test.dart`, prune stale entries, and keep `ffi_roundtrip_test.dart` tagged `ffi`.',
    'record-matcher' => 'Assert each Record field with its own `expect(field, matcher)` or compare plain values; Dart `package:matcher` compares Records with `==` and never invokes nested Matchers.',
    'assertion-delta' => 'Restore dropped assertions or split tests without deleting coverage; net assertion drops > 10% require an explicit owner-approved refactor label.',
    'test-support-assertion' => 'Move `expect(`/`verify(` calls into `*_test.dart` test bodies instead of `apps/bistre_app/test/support/**` (only golden harness matchers are exempt).',
    'test-hygiene' || 'test-sleep' || 'test-gateway' => 'Keep Flutter tests within the domain pyramid (<= 40 files, <= 16 support files, <= 12 KB RecordingStubGateway, <= 40 1:1 goldens); use deterministic pump/clock helpers instead of `pump(Duration(seconds: >=2))` or `Future.delayed`, and reuse `RecordingStubGateway`/`GalleryGateway`.',
    'hardcoded-model' => 'Read models from the provider registry in production code, and use timeless synthetic fixture IDs (`test-chat-model`, `test-reasoning-model`, `test-local-model`) in tests.',
    'temporal-label' => 'Rename temporal `wave`/`v240`/`polish`/`regression`/`audit`/`parity`/`qol` filenames and strip `Wave N`/`vNNN` comments; name files and comments by enduring domain behavior.',
    'manifest-handoff' => 'Restore the required platform contract (`TTS_SERVICE` inside `<queries>` in `AndroidManifest.xml`, `/PURGEDATA` uninstall purge prompt in `packaging/windows/bistre.iss`).',
    'process-spawn' => 'Spawn child processes only via `bistre_core::process_util::no_window_command` and `spawn_contained` (or `run_bounded`); never call raw `Command::new` or Dart `Process.*`.',
    'i18n' || 'i18n-sync' || 'rust-parity' => 'Update `l10n/catalog/*.bistre-l10n.json` to match `en` and Rust `DiagnosticKey`, then run `just i18n-gen`.',
    'code-slop' => 'Resolve the marker comment before merging.',
    'doc-link' || 'doc-path' || 'doc-anchor' || 'doc-index' => 'Fix the broken path, heading anchor, or spec/ADR index entry in the same change.',
    'doc-budget' => 'Keep `AGENTS.md` <= 70 lines & <= 7,000 bytes (<= 10 invariants), `state/SESSION_STATE.md` <= 65 lines & <= 6,500 bytes, `docs/` within its byte ratchet, and preserve required spec headings; never stuff prose onto fewer long lines.',
    'ci-security' => r'Pin GitHub Actions to 40-char SHAs and container images to `@sha256:...` digests, keep `pull_request_target` free of untrusted PR checkouts, pass `${{ ... }}` via `env:`, set `timeout-minutes:`, and keep root permissions read-only.',
    'eol-hygiene' || 'encoding' => 'Save as UTF-8 without BOM using LF line endings (CRLF only for `.bat`/`.cmd`/`.iss`/`.rc`).',
    'generated-integrity' => 'Regenerate with `just codegen-frb` or `just i18n-gen`; never hand-edit generated files.',
    _ =>
      'Fix the reported violation at its root cause and re-run `just guard`.',
  };
}
