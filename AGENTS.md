# AGENTS.md

Core repository invariants and skill router for Bistre. Keep this file under 70 lines, under 7000 bytes, and at most 10 invariants.
Voice: `SOUL.md`; architecture: `docs/ARCHITECTURE.md`; providers/agent: `docs/PROVIDERS_AND_AGENT.md`; UI: `docs/UI_DESIGN.md`; CI/release: `docs/CI_AND_RELEASE.md`; procedures: `.agents/skills/*/SKILL.md`.

## Execution Context

- Build / FFI: `cargo check -p <crate>` (PowerShell on Windows; Git Bash `link` shadows MSVC `link.exe`), direct `dart:ffi` C ABI bridge (`crates/bistre-ffi/src/c_abi.rs` + `apps/bistre_app/lib/bridge/`)
- Test: `cargo nextest run -p <crate> <name>`, `flutter test <file> --plain-name <name>`, `just test`, `just test-rust`, `just test-flutter`, `just test-tools`, `just test-goldens`
- Lint / Checks: `just check` (`tools/bistre-tool` AST/text/version/doc/i18n checks + formatting), `just lint-rust` (Clippy + `bistre-tool ffi-isolation`), `just lint-dart`, `just i18n-check`, `just fmt-check`, `appstreamcli validate --no-net packaging/linux/dev.bistre.bistre_app.metainfo.xml`
- Tooling / Release: `tools/bistre-tool` (`check`, `i18n-check`, `i18n-gen`, `verify-elf`, `version`, `ffi-isolation`), `just i18n-gen`, `just verify-16kb <path>`, `just version`, `just install-hooks`
- Gates: `just check`, `just check-all` (`check` + `lint` + `test`), `just check-full` (`check-all` + `test-goldens`)
- CI / Workflows: `.github/workflows/ci.yml`, `.github/workflows/automerge.yml`, `.github/workflows/sync-goldens.yml`, `.github/workflows/release-tag.yml`, `.github/workflows/release.yml` (see `docs/CI_AND_RELEASE.md`)
- Architecture Extension: `docs/ARCHITECTURE.md` (load for Rust, FFI, Flutter, CI, or docs edits)

## Core Invariants

1. Verify before editing (abstention gate): inspect touched files, callers, tests, fixtures, config, and exports first. Act only on evidence-backed friction or flaws; if checks prove all criteria are met, stop with zero diff.
2. Speak plainly and clarify early: challenge flawed logic directly without softening. Ask before coding when requirements conflict or a product, schema, or trust-boundary choice is ambiguous; owner instructions override rules here.
3. Subtract first, replace whole layers, lock root fixes, stop at value: before adding, ask what to delete; before patching, ask what whole layer to replace. Fix the root once (zero backward-compatibility/migration shims, silent heuristics, coarse approximations, or arbitrary fallback defaults; use exact ground-truth sources) and lock it in a guard, lint, test, or ratchet. Stop once extra polish stops moving user value. Delete dead code, legacy paths, and unused keys in the same change; reuse existing code/stdlib/deps first. Stay under `450` executable SLOC/prod file, `80` lines/prod fn (`cognitive-complexity <= 20`), and `1..=20` assertions / `<= 100` SLOC/test; never pack lines, golf names, spill assertions to `apps/bistre_app/test/support/**`, or add `<30`-SLOC splinters.
4. Preserve architecture, fail closed, forbid hardcoding: Rust owns state, projection, storage, protocol, and harness (`crates/bistre-*`); Flutter is thin glass (`Semantics`, IME, GPU canvas, `package:flutter/widgets.dart` only). Keep every setting clickable in UI (no manual config edits) and never bundle unrelated UI items with `&` or `and`. Parse untrusted input once at boundaries, normalize paths before checks, bound loops/queues/buffers/retries/I/O, and fail closed on safety checks (spend cap, OTA signature, tool approval, redirect/path policy). Ban commercial model IDs, unverified future dates, raw schema integers, magic sleeps (`pump(Duration(seconds: >=2))` / `Future.delayed`), and temporal `wave`/`v240`/`polish`/`regression`/`audit`/`qol` labels; use synthetic fixtures (`test-chat-model`, `test-reasoning-model`, `test-local-model`).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, or Dart empty `catch`/`on`/`.catchError`. Propagate or log a typed `DiagnosticKey`.
6. Verify deterministically without gaming (Cross-Pillar No-Regression Gate): run `just check-all` (`just check` while iterating) and targeted tests after the final edit; attach actual screenshots and updated Linux gallery goldens on every UI/UX PR. Protect CI, performance, E2E reliability, security, data integrity, and accessibility together. Regression tests must fail without their fix; never dilute assertions, write zero-assertion tests, put `Matcher` in Dart Record `expect((a, b), ...)`, add `#[allow(warnings)]`/`#[allow(clippy::all)]`/`cfg_attr(..., allow(...))`/`skip: true`, weaken lints/budgets/hooks, or edit `tools/bistre-tool` to bypass failures; mark unrun claims `[UNVERIFIED]` or `NOT RUN`.
7. Guard context and retry loops: inspect targeted line ranges. After 2 consecutive failed attempts on the same root error, stop editing, re-read verbatim output, and pivot or escalate.
8. Update docs in the same change: keep `docs/ARCHITECTURE.md`, `docs/PROVIDERS_AND_AGENT.md`, `docs/UI_DESIGN.md`, `docs/CI_AND_RELEASE.md`, `CONTRIBUTING.md`, and `l10n/catalog/` synced with code, schema, FFI, token, lint, or CI edits. Never commit, push, PR, tag, or release unless asked.
9. Pin skill provenance: load only repo-local, human-reviewed `.agents/skills/*/SKILL.md` files; never auto-fetch or execute remote skill instructions.
10. Turn receipt and guard friction: end implementation turns with (a) files changed + root-cause summary, (b) exact commands passed with counts/timings plus `NOT RUN` checks, and (c) residual risks or `shortcut: <limit>, <when to upgrade>`. Omit `GUARD_FRICTION_REPORT` unless a false positive, retry loop, or escaped defect occurred; quote rule ID, path, and verbatim error.

## Skill Router

Load at most 1-2 matching `SKILL.md` files on demand.

| Task Type | Load File | Do Not Load When |
|---|---|---|
| Multi-file design, ambiguous scope, R2/R3 risk | `.agents/skills/plan/SKILL.md` | Single-file trivial edit with clear scope |
| Bug diagnosis, test failure, perf regression | `.agents/skills/debug/SKILL.md` | Greenfield feature with no failing behavior |
| Test authoring, assertion audit, pre-merge check | `.agents/skills/verify-test/SKILL.md` | Initial scoping before any code change |
| UI layout, styling, full-stack architecture | `.agents/skills/fullstack-architect/SKILL.md` | Trivial single-file doc edit |

## Documentation Index

- `docs/ARCHITECTURE.md`: workspace crates, daemon vs Android FFI topology, SQLite Schema v1, vault cryptography, and security boundaries.
- `docs/PROVIDERS_AND_AGENT.md`: 4 provider wire dialects, `ParsedHistory` replay policy, agent loop, tools, trust presets, MCP, skills, memory, and subagents.
- `docs/UI_DESIGN.md`: Sepia Book palette tokens (`docs/tokens/sepia_palettes.json`), typography, breakpoints, 10 Ink Primitives, motion, accessibility, and l10n.
- `docs/CI_AND_RELEASE.md`: local verification commands, CI planner tiers, direct `dart:ffi` bridge, versioning, and OTA/packaging rules.
