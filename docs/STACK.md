# Bistre Stack Conventions

Loaded on demand when working on Rust, FFI, Flutter, CI, localization, or documentation. Core invariants live in `AGENTS.md`.

## 1. Product Scope

- Public, MIT, local-first, zero-telemetry AI client for Windows (`x64`), Linux (`x64`), and Android (`arm64-v8a` only; 32-bit ARM and x86/x86_64 Android ABIs are not shipped). macOS and iOS are unsupported.
- One pure-Rust core (`crates/bistre-*`) and one thin Flutter UI on `package:flutter/widgets.dart` only (`apps/bistre_app`).
- Specs describe the target; `docs/specs/00-architecture.md` §6 records live implementation status.

## 2. Layer Boundaries (Mechanically Enforced)

- Core crates (`bistre-protocol`, `bistre-crypto`, `bistre-storage`, `bistre-core`): no Flutter, FRB, `openssl`/`native-tls`, GUI, or tray dependencies; `rusqlite` only in `bistre-storage`, `minisign-verify` only in `bistre-crypto`. Emit `DiagnosticKey` (`diag.*`), never English strings. Money is `MoneyMicros(i64)`, never floats.
- `bistre-ffi`: DTO mapping, runtime bootstrap, and 16 ms delta coalescing only.
- `apps/bistre_app`: no Material/Cupertino, `flutter_localizations`, `google_fonts`, third-party state/HTTP/SQL, `dart:io` `Process`/`HttpClient`, hardcoded UI strings, raw `Color`/`HSLColor`/`HSVColor` outside `bistre_theme.dart`, bare `GestureDetector` taps outside design primitives, or physical left/right geometry. State is `ChangeNotifier`/`ValueNotifier` split by domain (do not add new `part of` files or grow `FolioController`); root `WidgetsApp` listens only to appearance and locale.

## 3. Rust Runtime Invariants

- `#![deny(unsafe_code)]` (audited `// SAFETY:` shims only in `bistre-crypto`, `bistre-daemon`, JNI); no `unwrap`, `expect`, `panic!`, `dbg!`, `process::exit`; bounded channels; `cognitive_complexity <= 20`; no blocking I/O on async threads; cancel-safe `tokio::select!` arms; never self-subscribe to a broadcast bus; every await in a run races cancel.
- Child processes: use `no_window_command`, `spawn_contained`/`run_bounded`, and `spawn_detached` with whole-tree kill on timeout. Raw `Command::new`/`spawn`/`output`/`status`, Dart `Process`, and `mmap` are banned.
- Domain invariants live in specs with tests (Spec 01, 02, 04, 06, 10, ADR-0017); never retry a spend cap; reserve Wallet Shield before every paid POST. One version source: `Cargo.toml` = `apps/bistre_app/pubspec.yaml` (`just bump`).
- Objective conditions: limits and triggers are named constants or observable state (count, size, role, explicit input), never vague heuristics. One fact, one home; identifiers carry units (`_ms`, `_bytes`, `_micros`). Derived caches carry a format version and rebuild on mismatch.
- No volatile facts (model IDs, prices, OEM device brands, tracker IDs) in runtime code, comments, or README; wire-protocol versions and test fixtures are exempt.

## 4. Flutter UI Invariants

- Read `docs/DESIGN.md` and `.agents/skills/fullstack-architect/SKILL.md` before UI edits.
- Compose from the 10 Ink Primitives (`apps/bistre_app/lib/design/primitives/ink_primitives.dart`), typed `BistreUiIcon`, vsync-only motion (no `Timer.periodic` in `lib/design/`), streaming deltas in a leaf `ValueNotifier`, Reduce motion honoured, labelled tap targets >= 40 px (48 dp on touch), and `TextEditingController.text` untouched in `build()` or while composing.
- Check every touched layout: phone (< 720 dp), desktop, 200% text, RTL, light and dark. Spec 11 performance budgets are hard failures.

## 5. Prompts, Copy, Code Hygiene

- Engineering discipline: before adding anything, ask what can be deleted; before patching anything, ask what whole layer should be replaced. Act only on real, evidence-backed flaws, fix the root once, lock the invariant in an automated check, and stop the moment extra polish stops moving real user value.
- Prompts the app sends are code: one bullet, one job; zero filler or all-caps emphasis; name the concrete failure to stop; lock every built-in prompt with deterministic unit tests.
- Writing: plain, specific words; challenge flawed logic directly without softening; zero em dashes (U+2014), minimal markdown (plain prose and flat lists), and zero slop words (`just guard`); UI copy is plain everyday language per locale (`just i18n-check`).
- Comments (3-part rule):
  - Explain why, invariants, ordering constraints, units/bounds, or `SAFETY:` proofs; never restate what the signature or next line already shows.
  - Skip `///` doc comments on self-explanatory helpers and fields where the name and types say everything.
  - Never put internal tracking/audit IDs (`A-xxx`, `R2-xx`, `EVO-xx`) in comments; state the invariant directly instead.
- No `TODO`, `FIXME`, `HACK`, `XXX`, dead code, boilerplate, BOM, or CRLF (except `.bat`, `.cmd`, `.iss`, `.rc`); `.ps1` stays ASCII.
- Lint exceptions: Rust `#[expect(.., reason)]` only when unavoidable, never for `unwrap_used`, `expect_used`, `panic`, `dead_code`, `unused_*`, `unreachable_*`, or `unsafe_code` outside audited shims; Dart never suppresses `bistre_*` or safety/dead-code rules.
- File/folder names are lowercase (`-`, `_`, `.`), except tool-required names in `tools/bistre-lint-ast/src/guard/gates/naming_gates.rs`.
- Naming guard (`just guard`): file names forbid `_and_`, `-and-`, and CamelCase `And`, and stay `<= 38` chars / `<= 4` word segments (excluding test suffixes). Rust and Dart function, type, and test identifiers forbid `_and_` (and CamelCase `And` on types/Dart), stay `<= 50` chars, and `<= 6` snake_case segments. Natural `"and"` in prose, docs, and comments stays allowed. Legacy exceptions are ratcheted in `.guard/policy.lock.json`.

## 6. Build, CI, Documentation Ownership

- Batch edits, iterate with `cargo check -p <crate>`, never overlap heavy builds; run release builds once at task end. On Windows, run Cargo/Flutter in PowerShell (Git Bash `link` shadows MSVC `link.exe`).
- Budgets: `target/` <= 4 GiB, `apps/bistre_app/build/` <= 1 GiB (`just disk`; `just prune` keeps debug and Android caches). Never touch `%LOCALAPPDATA%\Bistre` or an installed build; debug uses `<repo>/.bistre-dev/`; tests use temp dirs.
- CI: Actions pinned to 40-char SHAs, `persist-credentials: false`, least privilege, `timeout-minutes`, no `${{ }}` in `run:`.
- CI Tiering & Caches: PRs and PR-scoped `workflow_dispatch` runs execute fast Linux gates (`guard-and-lint`, `dart-lint`, `workflow-security`, `rust-lint`, 4-shard `rust-test` under `--profile ci-fast` and `PROPTEST_CASES=8`, 2-shard `flutter-test`, `flutter-goldens`, plus `ffi-roundtrip` only when `bistre-ffi` or `apps/bistre_app/lib/bridge/` changes). `push` to `main` plans selectively from `before..sha` (falling back to full matrix only if `before` is zero/missing/unreachable), adding Linux doctests, Windows `rust-lint`, 4-shard Windows `rust-test` (without Flutter SDK), and `packaging-validate`. Nightly `schedule`, `merge_group`, and `workflow_dispatch` on `main` run the full unconditional matrix (`--profile ci`, `flutter-desktop`, `android-apk-verify`, `android-emulator-perf`, and `rust-bench-stress`) under `ci-gate`. Rust test caches (`rust-fortress-v4-*`) cache external dependencies only (`cache-workspace-crates: false`, `CARGO_PROFILE_TEST_DEBUG=0`), and active caches are capped at 9.5 GiB via `prune-caches`. Run `just check-fast` while iterating, `just check-all` for the parallel sub-2m local gate, `just check-full` for the exhaustive workspace + doctests + heavy binaries suite, and `cargo test --locked --profile bench-callgrind -p bistre-core --test callgrind_harness` / `BISTRE_STRESS_RUN=1 cargo nextest run --locked -p bistre-core --test stress_contention --test office_text_alloc` for Callgrind and stress checks.
- Documentation owners (update in the same change): architecture/deps -> ADR, Spec 00, `README.md`, `AGENTS.md`, `docs/STACK.md`; domain -> owning spec; UI -> `docs/DESIGN.md`, Spec 08; strings/`DiagnosticKey` -> `l10n/catalog/`, Spec 09; commands/CI -> `justfile`, `README.md`, `CONTRIBUTING.md`; security -> `SECURITY.md`; notices -> `THIRD_PARTY_NOTICES.md`. Record build/platform pitfalls in `CONTRIBUTING.md`.
- Commands: `just guard`, `just check-fast`, `just check-all`, `just check-full`, `just check-cross-targets`, `just lint-rust`, `just lint-dart`, `just test-rust`, `just test-flutter`, `just test-android`, `just test-goldens`, `just sync-goldens`, `just ui-gallery`, `just perf`, `just perf --app-memory`, `just dead-code --strict`, `just policy-rehash`, `just status`, `just codegen-frb`, `just i18n-gen`, `just i18n-check`.
