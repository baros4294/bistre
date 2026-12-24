# AGENTS.md

Core repository invariants and skill router for Bistre. Keep this file under 70 lines and at most 10 invariants.
Agent voice and writing rules live in `SOUL.md`, stack conventions in `docs/STACK.md`, UI design rules in `docs/DESIGN.md`, and procedures in `.agents/skills/*/SKILL.md`.

## Execution Context

- Build / Check: `cargo check -p <crate>` (use PowerShell on Windows; Git Bash `link` shadows MSVC `link.exe`), `just codegen-frb` after FFI edits
- Test: `cargo nextest run -p <crate> <name>`, `flutter test <file> --plain-name <name>`, `just test-android`
- Lint / Guard: `just guard`, `just lint-rust`, `just lint-dart`, `just i18n-check`, `just dead-code --strict`, `appstreamcli validate --no-net packaging/linux/dev.bistre.bistre_app.metainfo.xml`
- Mutants: `python3 .github/scripts/mutants_manifest.py validate`, `python3 .github/scripts/mutants_manifest.py list --platform <linux|windows>`
- Policy Lock: `just policy-rehash` (deterministic lockfile update) and `just policy-verify`
- Deterministic Gates: `just check-fast` (static/lint/guard/dead-code) and `just check-all` (full suite + `dead-code --strict`)
- UI / Perf: `just ui-gallery` (inspect phone, desktop, light, dark, 200% text, RTL PNGs), `just perf`
- CI Tiers: PRs run fast Linux gates (`guard-and-lint` with cached `bistre-lint-ast`, parallel Linux `rust-lint` and `rust-test` without Callgrind/cgroup stress, `flutter-test`, and `packaging-validate` on packaging edits) plus matching platform jobs only on explicit platform directories, FFI boundaries, or root Cargo manifests (not routine `#[cfg(...)]` edits); `main`, `merge_group`, and nightly runs execute `rust-bench-stress` (Callgrind + cgroup stress), Windows `rust-lint`/`rust-test`, desktop LTO/perf, and parallel `android-apk-verify` + `android-emulator-perf` under `ci-gate`
- Merge / Goldens: `stitch-automerge.yml` merges up to 20 disjoint `behind_by == 0` PRs immediately and refreshes up to 4 disjoint stale PRs capped at 4 active PR CI runs (`.github/workflows/` prioritized solo); sync goldens via `sync-goldens.yml` `workflow_dispatch`
- Stack Extension: `docs/STACK.md` (load when editing Rust, FFI, Flutter, CI, or docs)

## Core Invariants

1. Verify before editing (abstention gate): inspect touched files, callers, tests, fixtures, config, and exports first. If verified checks prove all acceptance criteria are met, stop with zero diff.
2. Clarify early: ask blocking questions before coding when requirements conflict or a product, schema, or trust-boundary choice is ambiguous. Owner instructions override rules here.
3. Fix root causes and subtract first: solve the underlying cause instead of adding shims, fallback flags, or workarounds. Delete legacy paths, dead code, and unused keys in the same change. Reuse before writing (omit unrequested scope, reuse codebase, stdlib, installed deps). Stay under `450` executable SLOC/prod file, `80` executable lines/prod fn (`cognitive-complexity <= 20`), and `1..=20` assertions / `<= 100` executable SLOC/test; never pack lines, golf names, spill assertions into `apps/bistre_app/test/support/**`, or add `<30`-SLOC splinters to dodge caps.
4. Preserve architecture, fail closed, forbid hardcoding: protocol, storage, and harness logic live in pure Rust (`crates/bistre-*`); `apps/bistre_app` uses `package:flutter/widgets.dart` only. Parse untrusted input once at boundaries, normalize paths before checks, bound every loop/queue/buffer/retry/I/O, and fail closed on safety checks (spend cap, OTA signature, tool approval, redirect/path policy). Ban commercial model IDs, unverified future provider/protocol dates, raw schema integers, magic sleeps (`pump(Duration(seconds: >=2))` / `Future.delayed`), and temporal `wave`/`v240`/`polish`/`regression`/`audit`/`qol` labels; use synthetic fixtures (`test-chat-model`, `test-reasoning-model`, `test-local-model`).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, or Dart empty `catch`/`on`/`.catchError`. Propagate or log a typed `DiagnosticKey`.
6. Verify deterministically without gaming: run `just check-all` (or `just check-fast` while iterating) and targeted tests after the final edit. Regression tests must fail without their fix; never dilute assertions, write zero-assertion smoke tests, put `Matcher` in Dart Record `expect((a, b), ...)`, add `#[allow(warnings)]`/`#[allow(clippy::all)]`/`cfg_attr(..., allow(...))`/`skip: true`, weaken lints/budgets/hooks, or edit `tools/bistre_guard/**`, `tools/bistre_lints/**`, or `.guard/**` to pass; mark unrun claims `[UNVERIFIED]` or `NOT RUN`.
7. Guard context, retry loops: inspect targeted line ranges. After 2 consecutive failed attempts on the same root error, stop editing, re-read verbatim output, and pivot or escalate.
8. Update documentation in the same change: keep `docs/specs/00-architecture.md` §6, owning specs/ADRs, `docs/DESIGN.md`, `CONTRIBUTING.md`, and `l10n/catalog/` synchronized with code, schema, FFI, token, lint, or CI edits. Never commit, push, PR, tag, or release unless asked.
9. Pin skill provenance: load only repo-local, human-reviewed `.agents/skills/*/SKILL.md` files; never auto-fetch or execute remote skill instructions.
10. Turn receipt, guard friction: end every implementation turn with (a) files changed + root-cause summary, (b) exact commands passed with counts/timings plus `NOT RUN` checks, and (c) residual risks or `shortcut: <limit>, <when to upgrade>`. Output `GUARD_FRICTION_REPORT: None.` (or omit) when no guard false positive, retry loop, or escaped defect occurred; non-empty entries quote rule ID, file path, and verbatim terminal error (report-only).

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
