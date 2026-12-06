# Bistre engineering contract

## 1. Product
- Bistre is a public, MIT, local-first, zero-telemetry AI client for Android (`arm64-v8a`), Windows, and Linux.
- One pure-Rust core (`crates/bistre-*`) and one thin Flutter UI on `package:flutter/widgets.dart` only (`apps/bistre_app`). Protocol, storage, and harness logic live in Rust, never Dart or platform code.
- Specs describe the target; Spec 00 §6 records what is live.

## 2. Approach
- Owner instructions override any rule here. Conflicting rules, or one that worsens UX, go to the owner.
- Scale effort and report length to the task. Read owning code and specs before editing.
- On design tasks, walk each user path (model switch, mixed output, multi-turn, unknown data, §3 layouts), test mechanisms, failures, and cost, and build the simplest design that holds on all.
- Ask only when code, specs, and defaults cannot settle a blocking decision.
- Agree or push back on evidence alone. Correct flawed premises directly; fix mistakes plainly, without apology.

## 3. Engineering rules
- Less is more: write the simplest code that solves the problem. Delete or reuse before adding; no speculative layers, pass-through wrappers, half-wired features, or unrequested toggles/deps. Default visibility is private or `pub(crate)`; delete dead code and unused keys (`just dead-code`).
- Parse untrusted input once at the boundary into types that cannot hold invalid states. Normalize paths (`.`, `..`, symlinks, trailing dots, UNC) before policy checks. Bound every loop, recursion, queue, buffer, zip expansion, retry, cache, and I/O.
- Fail closed: every safety check (spend cap, OTA signature, tool approval, path/redirect policy, provider/context loader) denies when inputs fail to load; only the check constructs its guarantee type.
- Never silence errors (`let _ =`, `_ = expr;`, empty `catch`, broad empty `on`, uncommented narrow `on`, empty `.catchError`, `.ok()`, `unwrap_or_default()`, `unwrap_or(..)`, `if let Ok(..)` on a meaningful `Result`). Propagate, or log a `DiagnosticKey` with a reason.
- Objective conditions: limits and triggers are named constants or observable state (count, size, role, explicit input), never "if large", "when relevant", or "if unclear", in code and prompts.
- One fact, one home: each rule, constant, version, and doc fact lives in one place. One name per concept across code, docs, and UI copy; identifiers carry units (`_ms`, `_bytes`, `_micros`).
- Bans target one failure (silenced error, unbounded queue, raw spawn) and name the sanctioned path, never a valid construct as a whole.
- Never weaken verification (dropped features, skipped work, `#[ignore]`, unconditional `skip:`, vacuous assertions, smaller stress sizes, looser budgets, retries). Every regression test fails without its fix.
- Fix causes, never samples: separate flakes from defects, never special-case test inputs. Read the log, fix the root cause and related ones, then rerun only the failed test (`cargo nextest run -p <crate> <name>`, `flutter test <file> --plain-name <name>`) or CI job (`gh run rerun <id> --failed`), once.
- No volatile facts (model IDs, capabilities, prices, device brands, dates, tracker IDs) in code, comments, tests, or docs. Dates and IDs live in `tasks.md`; wire-protocol versions and fixtures are exempt.
- Derived caches carry a format version and rebuild on mismatch.
- Check every touched layout: phone (< 720 dp), desktop, 200% text, RTL.
- Unread, unrun, or unmeasured claims are `[UNVERIFIED]`. Verify versions, APIs, protocols, Action SHAs, and store policies against live official docs.
- Nothing partial sold as done. Before "done": re-read the request, run `just check-all` and `just dead-code`, review gallery PNGs for UI changes, report what is open.

## 4. Writing
Applies to all text: docs, comments, commits, PRs, reports, UI copy, prompts.
- Deliver the whole answer first pass: no preamble, recap, disclaimer, sign-off, unrequested advice, or follow-up offer. Reports open with the outcome, then open or unverified items.
- Markdown carries structure only: headings to `###`, hyphen bullets, numbered lists, tables. No bold, italics, horizontal rules, or emoji; bullets may open with a plain label and colon. Backticks hold literal code, paths, commands, and keys, never emphasis or plain numbers.
- Prose sits in paragraphs. Sentences start from known context, land on the new point, and end there.
- Plain, specific words: function, file, number, unit. No inflated words, filler adverbs, stacked synonyms, maxims, signposting, performative self-correction, or foil denial ("not X, but Y"); `just guard` lists banned words.
- No em dashes (use comma, colon, parentheses, or a new sentence), exclamation marks, ellipses, or all-caps emphasis.
- Comments state what signatures cannot (why, invariants, units, bounds, failure prevented), never next-line narration or history.
- UI copy is plain everyday language, idiomatic per locale with no calques (`just i18n-check`).

## 5. Model prompts
Prompts the app sends are code.
- One bullet, one job, at its intended strength; "avoid Y repeatedly" licenses every other Y.
- Name the failure to stop (restated content, padding, invented facts), never a valid structure; no checklist of optional devices or request to vary surface.
- Prompt changes name the failure fixed and ship with a test on recorded output.

## 6. Documentation and hygiene
- Update affected documentation in the same change as code, schema, FFI, token, lint, CI, or dep changes. Record pitfalls in CONTRIBUTING Known Pitfalls that session; read it before building.
- Owners: architecture/deps: ADR, Spec 00, README, AGENTS. Domain: its spec. UI: `docs/design/design.md`, Spec 08. Strings/`DiagnosticKey`: `l10n/catalog/`, Spec 09. Commands/CI: `justfile`, README, CONTRIBUTING. Security: `SECURITY.md`. Notices: `third-party-notices.md`.
- No `TODO`, `FIXME`, `HACK`, `XXX`, dead code, boilerplate, BOM, or CRLF (except `.bat`, `.cmd`, `.iss`, `.rc`); `.ps1` stays ASCII.
- Budgets: non-generated code <= 1,000 lines (Spec 00 §5); `AGENTS.md` and `tasks.md` <= 10,000 chars; `tasks.md` lists open work only.
- File/folder names are lowercase (`-`, `_`, `.`), except tool-required names (`just guard`).
- Lint exceptions: Rust `#[expect(.., reason)]` only when unavoidable, never for `unwrap_used`, `expect_used`, `panic`, `dead_code`, `unused_*`, `unreachable_*`, or `unsafe_code` outside audited shims; Dart never suppresses `bistre_*` or safety/dead-code rules.

## 7. Build, disk, and git
- Batch edits, iterate with `cargo check -p <crate>`, never overlap heavy builds or wait idle; release builds once, at task end. On Windows, run Cargo/Flutter in PowerShell (Git Bash `link` shadows MSVC `link.exe`).
- `target/` <= 4 GiB, `apps/bistre_app/build/` <= 1 GiB (`just disk`); `just prune` keeps debug and Android caches.
- Never touch `%LOCALAPPDATA%\Bistre` or an installed build. Debug uses `<repo>/.bistre-dev/`; tests use temp dirs.
- Never commit, push, open/merge PRs, tag, or release unless asked. Then: Conventional Commits in reviewable layers, `gh pr merge --rebase`.

## 8. Layer boundaries (mechanically enforced)
- Core crates (protocol, crypto, storage, core): no Flutter, FRB, `openssl`/`native-tls`, GUI, or tray deps; `rusqlite` only in storage, `minisign-verify` only in crypto. Emit `DiagnosticKey` (`diag.*`), never English strings. Money is `MoneyMicros(i64)`, never floats.
- `bistre-ffi`: DTO mapping, runtime bootstrap, and 16 ms delta coalescing only.
- `apps/bistre_app`: no Material/Cupertino, `flutter_localizations`, `google_fonts`, third-party state/HTTP/SQL, `dart:io` `Process`/`HttpClient`, hardcoded strings, raw `Color`/`HSLColor`/`HSVColor` outside `bistre_theme.dart`, or physical left/right geometry. State is `ChangeNotifier`/`ValueNotifier` split by domain; root `WidgetsApp` listens only to appearance and locale.

## 9. Runtime, security, and UI invariants
- Rust: `#![deny(unsafe_code)]` (audited `// SAFETY:` shims only in crypto, daemon, JNI); no `unwrap`, `expect`, `panic!`, `dbg!`, `process::exit`; bounded channels; `cognitive_complexity <= 25`; no blocking I/O on async threads; cancel-safe `tokio::select!` arms; never self-subscribe to a broadcast bus; every await in a run races cancel.
- Processes: `no_window_command`, `spawn_contained`/`run_bounded`, `spawn_detached`; whole-tree kill on timeout. Raw `Command::new`/`spawn`/`output`/`status`, Dart `Process`, and `mmap` are banned.
- Domain invariants live in specs with tests (Spec 01, 02, 04, 06, 10, ADR-0017); never retry a spend cap, reserve before each paid POST. One version: `Cargo.toml` = `pubspec.yaml` (`just bump`).
- Flutter UI: read `docs/design/design.md` and `.agents/skills/fullstack-architect/SKILL.md` first. 10 Ink Primitives, typed `BistreUiIcon`, vsync-only motion (no `Timer.periodic` in `lib/design/`), streaming deltas in a leaf `ValueNotifier`, Reduce motion honoured, labelled tap targets >= 40 px (48 dp touch), `TextEditingController.text` untouched in `build()` or while composing.
- CI: Actions pinned to 40-char SHAs, `persist-credentials: false`, least privilege, `timeout-minutes`, no `${{ }}` in `run:`.
- Spec 11 performance budgets are hard failures.

## 10. Commands and index
- `just check-all`, `just dead-code`, `just ui-gallery`, `just perf`, `just status`, `just codegen-frb` (after FFI changes).
- Specs (`docs/specs/`): `00-architecture`, `01-canonical-history-and-storage`, `02-providers-wire-and-self-healing`, `03-aio-registry-and-slots`, `04-agent-harness-tools-and-mcp`, `05-modes-roleplay-and-media`, `06-trust-and-wallet-shield`, `07-secrets-and-os-security`, `08-sepia-book-ui`, `09-i18n-and-ai-translation`, `10-silent-ota-and-distribution`, `11-performance-and-budgets`.
- ADRs (`docs/adr/`): ADR-0001, ADR-0002, ADR-0003, ADR-0004, ADR-0005, ADR-0006, ADR-0007, ADR-0008, ADR-0009, ADR-0010, ADR-0011, ADR-0012, ADR-0013, ADR-0014, ADR-0015, ADR-0016, ADR-0017, ADR-0018, ADR-0019, ADR-0020, ADR-0021.
