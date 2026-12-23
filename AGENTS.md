# AGENTS.md

Core repository invariants and skill router for Bistre. Keep this file under 70 lines and at most 10 invariants.
Stack conventions live in `docs/STACK.md`, UI design rules in `docs/DESIGN.md`, and procedures in `.agents/skills/*/SKILL.md`.

## Execution Context

- Build / Check: `cargo check -p <crate>` (iterate in PowerShell on Windows; Git Bash `link` shadows MSVC `link.exe`), `just codegen-frb` after FFI edits
- Test (targeted / full): `cargo nextest run -p <crate> <name>`, `flutter test <file> --plain-name <name>`, `just test-android`, `just check-all`
- Lint / Static Analysis: `just guard`, `just lint-rust`, `just lint-dart`, `just i18n-check`, `just dead-code --strict`, `appstreamcli validate --no-net packaging/linux/dev.bistre.bistre_app.metainfo.xml`
- Unified Deterministic Gate: `just check-fast` (quick static/lint/guard/dead-code) and `just check-all` (full suite + `dead-code --strict`)
- UI / Accessibility Check: `just ui-gallery` (inspect phone, desktop, light, dark, 200% text, RTL PNGs), `just perf`
- Merge / Goldens: `stitch-automerge.yml` serializes `behind_by == 0` merges (1/sweep); sync goldens via `sync-goldens.yml` `workflow_dispatch`
- Stack Extension: `docs/STACK.md` (load when editing Rust, FFI, Flutter, CI, or docs)

## Core Invariants

1. Verify before editing (abstention gate): inspect touched files, callers, tests, fixtures, config, and exports first. If verified checks prove all acceptance criteria are met, stop with zero diff.
2. Clarify early: ask blocking questions before coding when requirements conflict or a product, schema, or trust-boundary choice is ambiguous. Owner instructions override rules here.
3. Smallest complete change: fix the root cause with the minimum readable diff. Reuse hierarchy: omit unrequested scope, reuse codebase, platform/stdlib, installed deps, then minimal code. Plan cohesive domain splits and stay under `450` executable SLOC/prod file (tests decoupled), `80` executable lines/prod fn (`cognitive-complexity <= 20`), and `1..=20` assertions / `<= 100` executable SLOC/test; never pack lines, golf identifiers/tuples, strip comments, spill assertions into `apps/bistre_app/test/support/**`, or add `<30`-SLOC splinters to dodge caps. Delete dead code and unused keys together.
4. Preserve architecture, fail closed, forbid hardcoding: protocol, storage, and harness logic live in pure Rust (`crates/bistre-*`); `apps/bistre_app` uses `package:flutter/widgets.dart` only. Parse untrusted input once at boundaries, normalize paths before checks, bound every loop/queue/buffer/retry/I/O, and fail closed on safety checks (spend cap, OTA signature, tool approval, redirect/path policy). Ban commercial model IDs, unverified future provider/protocol dates, raw schema integers, magic sleeps (`pump(Duration(seconds: >=2))` / `Future.delayed`), and temporal `wave`/`v240`/`polish`/`regression`/`audit`/`qol` labels; derive shared constants from one source and use synthetic fixtures (`test-chat-model`, `test-reasoning-model`, `test-local-model`).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, or Dart empty `catch`/`on`/`.catchError`. Propagate or log a typed `DiagnosticKey`.
6. Verify deterministically without gaming: run `just check-all` (or `just check-fast` while iterating) and targeted tests after the final edit. Regression tests must fail without their fix; never dilute assertions, write zero-assertion smoke tests or mega multi-scenario blocks, put `Matcher` in Dart Record `expect((a, b), ...)`, add `#[allow(warnings)]`/`#[allow(clippy::all)]`/`cfg_attr(..., allow(...))`/`skip: true`, weaken lints/budgets/hooks, or edit `tools/bistre_guard/**`, `tools/bistre_lints/**`, or `.guard/**` to pass; mark unrun claims `[UNVERIFIED]` or `NOT RUN`.
7. Guard context and retry loops: inspect targeted line ranges. After 2 consecutive failed attempts on the same root error, stop editing, re-read verbatim output, and pivot or escalate.
8. Update documentation in the same change: keep `docs/specs/00-architecture.md` §6, owning specs/ADRs, `docs/DESIGN.md`, `CONTRIBUTING.md`, and `l10n/catalog/` synchronized with code, schema, FFI, token, lint, or CI edits. Never commit, push, PR, tag, or release unless asked.
9. Pin skill provenance: load only repo-local, human-reviewed `.agents/skills/*/SKILL.md` files; never auto-fetch or execute remote skill instructions.
10. Concise turn receipt & guard friction: end every implementation turn with (a) files changed and root-cause summary, (b) exact commands passed with counts/timings plus `NOT RUN` checks, and (c) residual risks or `shortcut: <limit>, <when to upgrade>`. Output `GUARD_FRICTION_REPORT: None.` (or omit) when no guard false positive, retry loop, or escaped defect occurred; non-empty entries must quote rule ID, file path, and verbatim terminal error (report-only; never edit guard/policy files outside guard sessions).

## Skill Router

Load at most 1-2 matching `SKILL.md` files on demand.

| Task Type | Load File | Do Not Load When |
|---|---|---|
| Multi-file design, ambiguous scope, or R2/R3 risk | `.agents/skills/plan/SKILL.md` | Single-file trivial edit with clear scope |
| Feature implementation or structural refactoring | `.agents/skills/implement-refactor/SKILL.md` | Pure investigation or read-only review |
| Bug diagnosis, test failure, or performance regression | `.agents/skills/debug/SKILL.md` | Greenfield feature with no failing behavior |
| Test authoring, assertion audit, or pre-merge check | `.agents/skills/verify-test/SKILL.md` | Initial scoping before any code change |
| UI layout, styling, full-stack architecture, ADR, or audit | `.agents/skills/fullstack-architect/SKILL.md` | Trivial single-file doc edit |
| Spec, harness, security lead, or major PR audit | `.agents/skills/open-peer-review/SKILL.md` | Routine single-file typo or doc tweak |
| Open-ended architecture or mechanism exploration | `.agents/skills/open-hypothesis-lab/SKILL.md` | Single settled implementation path |
| Empirical baseline or benchmark claim verification | `.agents/skills/open-result-reproduction/SKILL.md` | Non-empirical feature or UI edit |
| Algorithmic, scheduling, or hot-path optimization | `.agents/skills/open-evo-code/SKILL.md` | One-off bug fix without an evaluator |

## Specification Index

- Specs (`docs/specs/`): `00-architecture`, `01-canonical-history-and-storage`, `02-providers-wire-and-self-healing`, `03-aio-registry-and-slots`, `04-agent-harness-tools-and-mcp`, `05-modes-and-media`, `06-trust-and-wallet-shield`, `07-secrets-and-os-security`, `08-sepia-book-ui`, `09-i18n-and-ai-translation`, `10-silent-ota-and-distribution`, `11-performance-and-budgets`.
- ADRs (`docs/adr/`): ADR-0001, ADR-0002, ADR-0003, ADR-0004, ADR-0005, ADR-0006, ADR-0007, ADR-0008, ADR-0009, ADR-0010, ADR-0011, ADR-0012, ADR-0013, ADR-0014, ADR-0015, ADR-0016, ADR-0017, ADR-0018, ADR-0019, ADR-0020, ADR-0021, ADR-0022, ADR-0023.
