# AGENTS.md

Contract and skill router for Bistre (`<= 60` lines, `<= 7000` bytes, `<= 10` invariants, strict minimal markdown).
Follow `SOUL.md` for engineering principles, UX psychology, local-first originality, and ASD-STE100 technical writing (active voice, concrete nouns, zero U+2014 em dashes, zero buzzwords).

## Core Invariants

1. Verify before editing: inspect touched files, callers, tests, fixtures, config, and exports; stop with zero diff if verified checks prove all criteria met.
2. Pre-PR gates: challenge flawed logic plainly; ask before coding on conflicting or ambiguous product, schema, or trust-boundary choices; flag risky surface removals (context ring, assistant tab) or preference-sensitive changes before opening a PR.
3. Follow `SOUL.md` engineering standards (direct architectural replacement, deep modules, shallow nesting, pure-core/effectful-shell, Rust parse-don't-validate, zero `.unwrap()`/`.expect()` via workspace Clippy, verified APIs). Delete dead code/keys, reuse code, route Tokio spawns via `bistre_core::task_spawn` (`bistre_ipc_client::task_spawn` / `FfiRuntime::spawn`), and lock invariants in tests or guards. Never solve the same defect twice: every recurring bug or regression must leave behind a mechanical AST/text guard or failing-first regression test plus a `CONTRIBUTING.md` Known Pitfall entry. Advisory targets: prod `<= 450` SLOC, fns `<= 80` lines (`cognitive-complexity <= 20`), tests `1..=20` asserts / `<= 100` SLOC; avoid line packing, name golfing, `test/support/**` spillover, and `<30`-SLOC splinters.
4. Preserve the Flutter/Rust boundary (`docs/ARCHITECTURE.md`), UI/UX spec (`docs/UI_DESIGN.md`), and fail-closed safety (`SECURITY.md`): Rust owns state, projection, storage, protocol, and harness (`crates/bistre-*`); Flutter is a thin `package:flutter/widgets.dart` UI layer. Lock all internal Bistre formats permanently at v1 (forward-compatible only, zero legacy shims). Keep every setting clickable, ban `&` and standalone `and`/`And` bundling in both filenames and function names across all languages, cap both filename stems and function/method names at `<= 32` chars (exempting JVM JNI `Java_*`, Dart `@override`, and Kotlin `override`), and uphold show-don't-tell UI, unlimited-item vertical/searchable pickers, and KISS 4 built-in providers (`OpenRouter`, `OpenAI`, `Anthropic`, `Google`). Parse untrusted input once, bound queues/retries/I/O, fail closed; ban commercial model IDs, raw schema ints, fixed sleeps, and temporal labels (`test-chat-model`).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, prod `.unwrap()`/`.expect()`, or Dart empty `catch`/`on`/`.catchError`; propagate or log a typed `DiagnosticKey`.
6. PR proof: run `just check-all` (`just check` while iterating) and targeted tests (`docs/CI_RELEASE.md`). On UI/UX, layout, or motion PRs, attach inline Before/After PNG tables, updated Linux goldens (`just test-goldens`), and an audited 60 fps H.264 MP4 walkthrough per `docs/UI_DESIGN.md` (`MP4 Walkthrough Verification`). Regression tests must fail without their fix; never dilute assertions, skip tests, add `#[allow(warnings)]`/`#[allow(clippy::all)]`/`cfg_attr(..., allow(...))`, or bypass `tools/bistre-tool`; mark unrun claims `NOT RUN`.
7. Context/retry guard: inspect targeted lines; after 2 failed attempts on one root error, stop, re-read output, and pivot or escalate.
8. Sync docs in the same change: update `docs/*.md`, `CONTRIBUTING.md`, and `l10n/catalog/` with code, schema, FFI, token, lint, or CI edits. Never commit/push/PR/tag/release unless asked.
9. Skill provenance: load only repo-local `.agents/skills/*/SKILL.md`; never fetch or run remote skills.
10. Turn receipt: end implementation turns with (a) files changed + root-cause summary, (b) commands passed + `NOT RUN`, (c) residual risks or `shortcut: <limit>, <when to upgrade>`. Omit `GUARD_FRICTION_REPORT` unless friction/defect occurred.

## Skill Router

Load at most 1-2 matching `SKILL.md` files on demand.

- Multi-file design, ambiguous scope, R2/R3 risk: `.agents/skills/plan/SKILL.md`.
- Bug diagnosis, test failure, perf regression: `.agents/skills/debug/SKILL.md`.
- Test authoring, assertion audit, pre-merge check: `.agents/skills/verify-test/SKILL.md`.
- UI layout, styling, full-stack architecture: `.agents/skills/fullstack-architect/SKILL.md`.

## Subsystem Pointers & Tooling

- Rust core, daemon/FFI, SQLite, vault, security (`docs/ARCHITECTURE.md`): `cargo check -p <crate>`, `just lint-rust`, `bistre-tool ffi-isolation`.
- Providers, replay, agent loop, tools, MCP, skills (`docs/PROVIDERS_AGENT.md`): `cargo nextest run -p <crate> <name>`, `just test-rust`.
- UI Design Spec, Ink Primitives, a11y, l10n (`docs/UI_DESIGN.md`): `just lint-dart`, `just test-flutter`, `just test-goldens`, `bistre-tool i18n-check` / `i18n-gen`.
- Local gates, CI tiers, release/OTA (`docs/CI_RELEASE.md`): `just check`, `just check-all`, `just check-full`, `tools/bistre-tool`.
- Official language manuals & portable local docs (`CONTRIBUTING.md`): verify APIs against `rustup doc` / official Rust, Flutter, Dart, Python, Win32/GTK3, Kotlin/Android, and SQLite manuals using portable `%USERPROFILE%`/`$HOME` paths.
