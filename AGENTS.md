# AGENTS.md

Core repository invariants and skill router for Bistre. Keep this file under 70 lines, under 7000 bytes, and at most 10 invariants.
Voice: `SOUL.md`; stack: `docs/STACK.md`; UI: `docs/DESIGN.md`; procedures: `.agents/skills/*/SKILL.md`.

## Execution Context

- Build / Check: `cargo check -p <crate>` (PowerShell on Windows; Git Bash `link` shadows MSVC `link.exe`), `just codegen-frb` after FFI edits
- Test: `cargo nextest run -p <crate> <name>`, `flutter test <file> --plain-name <name>`, `just test-android`
- Lint / Guard: `just guard`, `just lint-rust`, `just lint-dart`, `just i18n-check`, `just dead-code --strict`, `appstreamcli validate --no-net packaging/linux/dev.bistre.bistre_app.metainfo.xml`
- Mutants / Policy: `python3 .github/scripts/mutants_manifest.py validate`, `just policy-rehash`, `just policy-verify`
- Gates / UI / Perf: `just check-fast`, `just check-all` (parallel fast gate, `PROPTEST_CASES=8`, `--profile fast`), `just check-full`, `just ui-gallery`, `just perf`
- CI Tiers: PRs run fast Linux gates (`guard-and-lint`, `guard-dart`, `dart-lint`, `workflow-security`, `rust-lint` + doctests, 4-shard `rust-test` `--profile ci-fast` `PROPTEST_CASES=8`, 2-shard `flutter-test`, `flutter-goldens`, plus `ffi-roundtrip` only on FFI/bridge edits). `push: main` plans from `before..sha` adding 4-shard Windows `rust-test`, Windows `rust-lint`, and `packaging-validate`. Nightly `schedule`, `merge_group`, and `main` `workflow_dispatch` run full matrices (`--profile ci`, `flutter-desktop`, `android-apk-verify`, `android-emulator-perf`, `rust-bench-stress`) under `ci-gate`. `stitch-automerge.yml` merges disjoint `behind_by == 0` PRs; sync goldens via `sync-goldens.yml`.
- Stack Extension: `docs/STACK.md` (load when editing Rust, FFI, Flutter, CI, or docs)

## Core Invariants

1. Verify before editing (abstention gate): inspect touched files, callers, tests, fixtures, config, and exports first. Act only on real, evidence-backed friction or flaws; if checks prove all criteria are met, stop with zero diff.
2. Speak plainly and clarify early: challenge flawed logic directly without softening. Ask before coding when requirements conflict or a product, schema, or trust-boundary choice is ambiguous; owner instructions override rules here.
3. Subtract first, replace whole layers, lock root fixes, stop at value: before adding anything, ask what can be deleted; before patching anything, ask what whole layer should be replaced. Fix the root once (no shims, fallback flags, or workarounds) and lock the invariant in an automated guard, lint, test, or ratchet so you never solve the same problem twice. Stop the moment extra polish stops moving real user value. Delete dead code, legacy paths, and unused keys in the same change; reuse existing code/stdlib/deps first. Stay under `450` executable SLOC/prod file, `80` lines/prod fn (`cognitive-complexity <= 20`), and `1..=20` assertions / `<= 100` SLOC/test; never pack lines, golf names, spill assertions to `apps/bistre_app/test/support/**`, or add `<30`-SLOC splinters.
4. Preserve architecture, fail closed, forbid hardcoding: protocol, storage, and harness logic live in pure Rust (`crates/bistre-*`); `apps/bistre_app` uses `package:flutter/widgets.dart` only. Parse untrusted input once at boundaries, normalize paths before checks, bound every loop/queue/buffer/retry/I/O, and fail closed on safety checks (spend cap, OTA signature, tool approval, redirect/path policy). Ban commercial model IDs, unverified future dates, raw schema integers, magic sleeps (`pump(Duration(seconds: >=2))` / `Future.delayed`), and temporal `wave`/`v240`/`polish`/`regression`/`audit`/`qol` labels; use synthetic fixtures (`test-chat-model`, `test-reasoning-model`, `test-local-model`).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, or Dart empty `catch`/`on`/`.catchError`. Propagate or log a typed `DiagnosticKey`.
6. Verify deterministically without gaming (Cross-Pillar No-Regression Gate): run `just check-all` (or `just check-fast` while iterating) and targeted tests after the final edit. Protect CI, performance, E2E reliability, security, data integrity, and accessibility together. Regression tests must fail without their fix; never dilute assertions, write zero-assertion tests, put `Matcher` in Dart Record `expect((a, b), ...)`, add `#[allow(warnings)]`/`#[allow(clippy::all)]`/`cfg_attr(..., allow(...))`/`skip: true`, weaken lints/budgets/hooks, or edit `tools/bistre_guard/**`, `tools/bistre_lints/**`, or `.guard/**` to pass; mark unrun claims `[UNVERIFIED]` or `NOT RUN`.
7. Guard context and retry loops: inspect targeted line ranges. After 2 consecutive failed attempts on the same root error, stop editing, re-read verbatim output, and pivot or escalate.
8. Update documentation in the same change: keep `docs/specs/00-architecture.md` §6, owning specs/ADRs, `docs/DESIGN.md`, `CONTRIBUTING.md`, and `l10n/catalog/` synchronized with code, schema, FFI, token, lint, or CI edits. Never commit, push, PR, tag, or release unless asked.
9. Pin skill provenance: load only repo-local, human-reviewed `.agents/skills/*/SKILL.md` files; never auto-fetch or execute remote skill instructions.
10. Turn receipt and guard friction: end implementation turns with (a) files changed + root-cause summary, (b) exact commands passed with counts/timings plus `NOT RUN` checks, and (c) residual risks or `shortcut: <limit>, <when to upgrade>`. Omit `GUARD_FRICTION_REPORT` unless a false positive, retry loop, or escaped defect occurred; entries quote rule ID, path, and verbatim error.

## Skill Router

Load at most 1-2 matching `SKILL.md` files on demand.

| Task Type | Load File | Do Not Load When |
|---|---|---|
| Multi-file design, ambiguous scope, R2/R3 risk | `.agents/skills/plan/SKILL.md` | Single-file trivial edit with clear scope |
| Bug diagnosis, test failure, perf regression | `.agents/skills/debug/SKILL.md` | Greenfield feature with no failing behavior |
| Test authoring, assertion audit, pre-merge check | `.agents/skills/verify-test/SKILL.md` | Initial scoping before any code change |
| UI layout, styling, full-stack architecture, ADR | `.agents/skills/fullstack-architect/SKILL.md` | Trivial single-file doc edit |

## Specification Index

- Specs (`docs/specs/`): `00-architecture`, `01-canonical-history-and-storage`, `02-providers-wire-and-self-healing`, `03-aio-registry-and-slots`, `04-agent-harness-tools-and-mcp`, `05-modes-and-media`, `06-trust-and-wallet-shield`, `07-secrets-and-os-security`, `08-sepia-book-ui`, `09-i18n-and-ai-translation`, `10-silent-ota-and-distribution`, `11-performance-and-budgets`.
- ADRs (`docs/adr/`): ADR-0001, ADR-0002, ADR-0003, ADR-0004, ADR-0005, ADR-0006, ADR-0007, ADR-0008, ADR-0009, ADR-0010, ADR-0011, ADR-0012, ADR-0013, ADR-0014, ADR-0015, ADR-0016, ADR-0017, ADR-0018, ADR-0019, ADR-0020, ADR-0021, ADR-0022, ADR-0023.
