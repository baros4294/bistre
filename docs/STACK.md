# Bistre Stack and Repository Conventions

Loaded on demand when working on Rust, FFI, Flutter, CI, localization, or documentation. Core invariants live in `AGENTS.md`.

## 1. Product Scope

- Public, MIT, local-first, zero-telemetry AI client for Windows (`x64`), Linux (`x64`), and Android (`arm64-v8a` only; 32-bit ARM and x86/x86_64 Android ABIs are not shipped). macOS and iOS are unsupported in v2.7.0.
- One pure-Rust core (`crates/bistre-*`) and one thin Flutter UI on `package:flutter/widgets.dart` only (`apps/bistre_app`).
- Specs describe the target; `docs/specs/00-architecture.md` §6 records live implementation status.

## 2. Layer Boundaries (Mechanically Enforced)

- Core crates (`bistre-protocol`, `bistre-crypto`, `bistre-storage`, `bistre-core`): no Flutter, FRB, `openssl`/`native-tls`, GUI, or tray dependencies; `rusqlite` only in `bistre-storage`, `minisign-verify` only in `bistre-crypto`. Emit `DiagnosticKey` (`diag.*`), never English strings. Money is `MoneyMicros(i64)`, never floats.
- `bistre-ffi`: DTO mapping, runtime bootstrap, and 16 ms delta coalescing only.
- `apps/bistre_app`: no Material/Cupertino, `flutter_localizations`, `google_fonts`, third-party state/HTTP/SQL, `dart:io` `Process`/`HttpClient`, hardcoded UI strings, raw `Color`/`HSLColor`/`HSVColor` outside `bistre_theme.dart`, bare `GestureDetector` taps outside design primitives, or physical left/right geometry. State is `ChangeNotifier`/`ValueNotifier` split by domain (do not add new `part of` files or grow `FolioController`); root `WidgetsApp` listens only to appearance and locale.

## 3. Rust, Process, and Runtime Invariants

- `#![deny(unsafe_code)]` (audited `// SAFETY:` shims only in `bistre-crypto`, `bistre-daemon`, JNI); no `unwrap`, `expect`, `panic!`, `dbg!`, `process::exit`; bounded channels; `cognitive_complexity <= 20`; no blocking I/O on async threads; cancel-safe `tokio::select!` arms; never self-subscribe to a broadcast bus; every await in a run races cancel.
- Child processes: use `no_window_command`, `spawn_contained`/`run_bounded`, and `spawn_detached` with whole-tree kill on timeout. Raw `Command::new`/`spawn`/`output`/`status`, Dart `Process`, and `mmap` are banned.
- Domain invariants live in specs with tests (Spec 01, 02, 04, 06, 10, ADR-0017); never retry a spend cap; reserve Wallet Shield before every paid POST. One version source: `Cargo.toml` = `apps/bistre_app/pubspec.yaml` (`just bump`).
- Objective conditions: limits and triggers are named constants or observable state (count, size, role, explicit input), never vague heuristics. One fact, one home; identifiers carry units (`_ms`, `_bytes`, `_micros`). Derived caches carry a format version and rebuild on mismatch.
- No volatile facts (model IDs, prices, OEM device brands, tracker IDs) in runtime code, comments, or README; wire-protocol versions and test fixtures are exempt.

## 4. Flutter UI Invariants

- Read `docs/DESIGN.md` and `.agents/skills/fullstack-architect/SKILL.md` before UI edits.
- Compose from the 10 Ink Primitives (`apps/bistre_app/lib/design/primitives/ink_primitives.dart`), typed `BistreUiIcon`, vsync-only motion (no `Timer.periodic` in `lib/design/`), streaming deltas in a leaf `ValueNotifier`, Reduce motion honoured, labelled tap targets >= 40 px (48 dp on touch), and `TextEditingController.text` untouched in `build()` or while composing.
- Check every touched layout: phone (< 720 dp), desktop, 200% text, RTL, light and dark. Spec 11 performance budgets are hard failures.

## 5. Model Prompts, Writing, and Hygiene

- Prompts the app sends are code: one bullet, one job; name the concrete failure to stop; ship prompt changes with a test on recorded output.
- Writing: plain, specific words; zero filler or marketing slop words (`just guard`); comments explain why, invariants, units, bounds, or prevented failure, never next-line narration; UI copy is plain everyday language per locale (`just i18n-check`).
- No `TODO`, `FIXME`, `HACK`, `XXX`, dead code, boilerplate, BOM, or CRLF (except `.bat`, `.cmd`, `.iss`, `.rc`); `.ps1` stays ASCII.
- Lint exceptions: Rust `#[expect(.., reason)]` only when unavoidable, never for `unwrap_used`, `expect_used`, `panic`, `dead_code`, `unused_*`, `unreachable_*`, or `unsafe_code` outside audited shims; Dart never suppresses `bistre_*` or safety/dead-code rules.
- File/folder names are lowercase (`-`, `_`, `.`), except tool-required names in `tools/bistre-lint-ast/src/guard/gates/doc_links.rs`.

## 6. Build, Disk, CI, and Documentation Ownership

- Batch edits, iterate with `cargo check -p <crate>`, never overlap heavy builds; release builds once at task end. On Windows, run Cargo/Flutter in PowerShell (Git Bash `link` shadows MSVC `link.exe`).
- Budgets: `target/` <= 4 GiB, `apps/bistre_app/build/` <= 1 GiB (`just disk`; `just prune` keeps debug and Android caches). Never touch `%LOCALAPPDATA%\Bistre` or an installed build; debug uses `<repo>/.bistre-dev/`; tests use temp dirs.
- CI: Actions pinned to 40-char SHAs, `persist-credentials: false`, least privilege, `timeout-minutes`, no `${{ }}` in `run:`.
- Documentation owners (update in the same change): architecture/deps -> ADR, Spec 00, `README.md`, `AGENTS.md`, `docs/STACK.md`; domain -> owning spec; UI -> `docs/DESIGN.md`, Spec 08; strings/`DiagnosticKey` -> `l10n/catalog/`, Spec 09; commands/CI -> `justfile`, `README.md`, `CONTRIBUTING.md`; security -> `SECURITY.md`; notices -> `THIRD_PARTY_NOTICES.md`. Record session build/platform pitfalls in `CONTRIBUTING.md` Known Pitfalls.
- Commands: `just guard`, `just check-fast`, `just check-all`, `just check-cross-targets`, `just lint-rust`, `just lint-dart`, `just test-rust`, `just test-flutter`, `just test-android`, `just test-goldens`, `just sync-goldens`, `just ui-gallery`, `just perf`, `just perf --app-memory`, `just dead-code --strict`, `just policy-rehash`, `just status`, `just codegen-frb`, `just i18n-gen`, `just i18n-check`.

## 7. Research, Audit, and Optimization Workflows

- High-stakes audits (specs, harnesses, security leads, major PRs): follow `.agents/skills/open-peer-review/SKILL.md` (4 parallel lenses, blind fresh-context verification, severity triage, and dismissed ledger).
- Open-ended architecture exploration: follow `.agents/skills/open-hypothesis-lab/SKILL.md` (hard invariant floors, dual-track `in_contract` vs `paradigm_shift` generation, randomized pairwise tournament, lineage-tracked evolution).
- Baseline verification before optimization: follow `.agents/skills/open-result-reproduction/SKILL.md` (SHA-256 read-only input lock, pre-registered tolerances, blind deterministic runs, zero leakage, strict reproduction verdicts).
- Algorithmic/hot-path optimization (compaction, scheduling, parsing, rendering): follow `.agents/skills/open-evo-code/SKILL.md` (profile first, bounded `EVOLVE-BLOCK`s, immutable subprocess evaluator with deterministic work counters and `0.0` broken-mutant gate, disjoint frozen `holdout_eval`, `N`/`2N`/`4N` scaling audit, and differential Rust/Dart equivalence tests + release AOT re-benchmarking).
