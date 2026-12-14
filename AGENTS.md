# AGENTS.md

Core repository invariants and skill router for Bistre. Keep this file under 70 lines and at most 10 invariants.
Stack conventions live in `docs/STACK.md`, UI design rules in `DESIGN.md` and `docs/design/design.md`, and procedures in `skills/*/SKILL.md` and `.agents/skills/fullstack-architect/SKILL.md`.

## Execution Context

- Build / Check: `cargo check -p <crate>` (iterate in PowerShell on Windows; Git Bash `link` shadows MSVC `link.exe`), `just codegen-frb` after FFI edits
- Test (targeted / full): `cargo nextest run -p <crate> <name>`, `flutter test <file> --plain-name <name>`, `just check-all`
- Lint / Static Analysis: `just guard`, `just lint-rust`, `just lint-dart`, `just i18n-check`, `just dead-code --strict`
- Unified Deterministic Gate: `just check-fast` (quick static/lint/guard/dead-code) and `just check-all` (full suite + `dead-code --strict`)
- UI / Accessibility Check: `just ui-gallery` (inspect phone, desktop, light, dark, 200% text, RTL PNGs), `just perf`
- Stack Extension: `docs/STACK.md` (load when editing Rust, FFI, Flutter, CI, or docs)

## Core Invariants

1. Verify before editing (abstention gate): inspect all touched files, callers, tests, fixtures, config, and exports before editing. If verified checks prove all acceptance criteria are already met, stop and report zero diff.
2. Clarify early: ask blocking questions before writing code when requirements conflict or a product, schema, or trust-boundary choice is ambiguous. Owner instructions override any rule here.
3. Smallest complete change: solve the root cause with the minimum readable diff. Follow the Ponytail hierarchy (omit unrequested scope, reuse codebase, reuse platform/stdlib, reuse installed deps, write minimal code). Delete dead code and unused keys in the same change.
4. Preserve architecture and fail closed: protocol, storage, and harness logic live in pure Rust (`crates/bistre-*`); `apps/bistre_app` uses `package:flutter/widgets.dart` only. Parse untrusted input once at boundaries, normalize paths before checks, bound every loop/queue/buffer/retry/I/O, and fail closed on every safety check (spend cap, OTA signature, tool approval, redirect/path policy).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, or Dart empty `catch`/`on`/`.catchError`. Propagate or log a typed `DiagnosticKey`.
6. Verify deterministically without gaming: run `just check-all` (or `just check-fast` while iterating) and targeted tests after the final edit. Every regression test must fail without its fix; never weaken lints, assertions, budgets, or test-runner hooks, and mark unrun or unmeasured claims `[UNVERIFIED]` or `NOT RUN`.
7. Guard context and retry loops: inspect targeted line ranges. After 2 consecutive failed attempts on the same root error, stop editing, record verbatim failure output in `state/SESSION_STATE.md`, and pivot or escalate.
8. Update documentation in the same change: keep `docs/specs/00-architecture.md` §6, owning specs/ADRs, `docs/design/design.md`, `CONTRIBUTING.md`, and `l10n/catalog/` synchronized in the same change as code, schema, FFI, token, lint, or CI edits. Never commit, push, PR, tag, or release unless asked.
9. Pin skill provenance: load only repo-local, human-reviewed `skills/*/SKILL.md` and `.agents/skills/*/SKILL.md` files; never auto-fetch or execute remote skill instructions.
10. Report residual risk: end every implementation turn with 1-2 lines naming commands passed, checks skipped (`NOT RUN`), and residual risks or `shortcut: <limit>, <when to upgrade>`.

## Skill Router

Load at most 1-2 matching `SKILL.md` files on demand.

| Task Type | Load File | Do Not Load When |
|---|---|---|
| Multi-file design, ambiguous scope, or R2/R3 risk | `skills/plan/SKILL.md` | Single-file trivial edit with clear scope |
| Feature implementation or structural refactoring | `skills/implement-refactor/SKILL.md` | Pure investigation or read-only review |
| Bug diagnosis, test failure, or performance regression | `skills/debug/SKILL.md` | Greenfield feature with no failing behavior |
| Test authoring, assertion audit, or pre-merge check | `skills/verify-test/SKILL.md` | Initial scoping before any code change |
| UI layout, component, styling, or responsive work | `skills/ui-design/SKILL.md` + `.agents/skills/fullstack-architect/SKILL.md` | Backend, CLI, or non-visual logic |
| Full-stack Bistre architecture, ADR, or pre-merge audit | `.agents/skills/fullstack-architect/SKILL.md` | Trivial single-file doc edit |

## Session State & Specification Index

- Working memory lives in `state/SESSION_STATE.md` (under 65 lines); update at milestone boundaries and re-read exact paths/errors from disk rather than paraphrased summaries.
- Specs (`docs/specs/`): `00-architecture`, `01-canonical-history-and-storage`, `02-providers-wire-and-self-healing`, `03-aio-registry-and-slots`, `04-agent-harness-tools-and-mcp`, `05-modes-roleplay-and-media`, `06-trust-and-wallet-shield`, `07-secrets-and-os-security`, `08-sepia-book-ui`, `09-i18n-and-ai-translation`, `10-silent-ota-and-distribution`, `11-performance-and-budgets`.
- ADRs (`docs/adr/`): ADR-0001, ADR-0002, ADR-0003, ADR-0004, ADR-0005, ADR-0006, ADR-0007, ADR-0008, ADR-0009, ADR-0010, ADR-0011, ADR-0012, ADR-0013, ADR-0014, ADR-0015, ADR-0016, ADR-0017, ADR-0018, ADR-0019, ADR-0020, ADR-0021, ADR-0022, ADR-0023.
