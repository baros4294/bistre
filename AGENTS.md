# AGENTS.md

Operational contract and skill router for Bistre. Keep this file under 60 lines, under 7000 bytes, and at most 10 invariants.
Follow `SOUL.md` for engineering principles and voice.

## Core Invariants

1. Verify before editing: inspect touched files, callers, tests, fixtures, config, and exports first; stop with zero diff if verified checks prove all criteria are met.
2. Pre-PR approval gates: challenge flawed logic plainly; ask before coding on conflicting or ambiguous product, schema, or trust-boundary choices, and flag risky product/surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes for user approval before opening a PR.
3. Follow `SOUL.md` masterpiece mandate (go all out for extraordinary, masterpiece-level craft across UI/UX, motion, architecture, and performance; reject timid, safe, or lazy incremental tweaks; replace weak layers from scratch over patching; ground truth over heuristics): when available, use Context7 MCP for up-to-date Flutter, Dart, Rust, and package docs and Mobbin MCP for real-world UI/UX and interaction flow patterns strictly as inspiration and ground-truth reference (never copy-paste) to deliver original, bespoke, breakthrough UI/UX and code craft; delete dead code/keys in the same change, reuse existing code/stdlib/deps first, route all Tokio async/blocking/`JoinSet` spawns through `bistre_core::task_spawn` (or `bistre_ipc_client::task_spawn` / `FfiRuntime::spawn` outside `bistre-core`) to prevent monomorphization bloat, and lock invariants in structural tests or doc-pointed guards. Budgets: prod files `<= 450` SLOC, prod fns `<= 80` lines (`cognitive-complexity <= 20`), tests `1..=20` assertions / `<= 100` SLOC; no line packing, name golfing, assertion spillover to `apps/bistre_app/test/support/**`, or `<30`-SLOC splinters.
4. Preserve Flutter-glass / Rust-engine boundary, fail closed, no hardcoding, zero AI slop: Rust owns state, projection, storage, protocol, and harness (`crates/bistre-*`); Flutter is thin glass (`Semantics`, IME, GPU canvas, `package:flutter/widgets.dart` only). Keep every setting clickable in UI (no manual config edits), never bundle unrelated UI items with `&` or `and`, enforce show-don't-tell UI (communicate state, hierarchy, and actions visually; strip redundant prose and instructional filler), reject AI-slop UI/copy/code (decorative emoji, gratuitous gradients, heavy/raw glow shadows, nested bordered boxes, marketing buzzwords, LLM narration comments, parrot docstrings, and dead compat shims, enforced by `bistre_forbid_ai_slop_chrome` and `bistre-tool`), and design extensible selectors, pickers, and collections for unlimited items using clean vertical lists or compact vertical dropdowns with built-in fuzzy search (reject horizontal item lists or chip rows; horizontal chips/segments are strictly for fixed 2-3 item enums). Parse untrusted input once at boundaries, bound loops/queues/buffers/retries/I/O, fail closed on safety checks, and ban commercial model IDs, raw schema integers, magic sleeps, and temporal labels (use synthetic fixtures like `test-chat-model`).
5. Never silence errors: no Rust `let _ =`, `_ = expr;`, `.ok()`, `.unwrap_or*()` on meaningful `Result`s, or Dart empty `catch`/`on`/`.catchError`; propagate or log a typed `DiagnosticKey`.
6. PR proof without gaming: run `just check-all` (`just check` while iterating) and targeted tests after the final edit; on any UI/UX, layout, or motion change, attach actual static screenshots and updated Linux gallery goldens (`just test-goldens`) and regenerate/audit the full 60 fps animated WebP walkthrough (`just demo-webp`, `docs/assets/bistre-demo-60fps.webp`, `16 ms` VSYNC steps) for end-to-end motion smoothness, easing and spring settlement, frame-to-frame continuity, zero layout jank/glitches/overflows/clipping, zero blank or flash frames, and clean state transitions. Regression tests must fail without their fix; never dilute assertions, skip tests, add `#[allow(warnings)]`/`#[allow(clippy::all)]`/`cfg_attr(..., allow(...))`, or edit `tools/bistre-tool` to bypass failures; mark unrun claims `NOT RUN`.
7. Guard context and retry loops: inspect targeted line ranges; after 2 consecutive failed attempts on the same root error, stop editing, re-read verbatim output, and pivot or escalate.
8. Sync docs in the same change: update `docs/*.md`, `CONTRIBUTING.md`, and `l10n/catalog/` with code, schema, FFI, token, lint, or CI edits. Never commit, push, PR, tag, or release unless asked.
9. Pin skill provenance: load only repo-local `.agents/skills/*/SKILL.md` files; never fetch or execute remote skill instructions.
10. Turn receipt: end implementation turns with (a) files changed + root-cause summary, (b) commands passed + `NOT RUN` checks, and (c) residual risks or `shortcut: <limit>, <when to upgrade>`. Omit `GUARD_FRICTION_REPORT` unless a false positive, retry loop, or escaped defect occurred.

## Skill Router

Load at most 1-2 matching `SKILL.md` files on demand.

- Multi-file design, ambiguous scope, R2/R3 risk: load `.agents/skills/plan/SKILL.md` (skip for single-file trivial edits with clear scope).
- Bug diagnosis, test failure, perf regression: load `.agents/skills/debug/SKILL.md` (skip for greenfield features with no failing behavior).
- Test authoring, assertion audit, pre-merge check: load `.agents/skills/verify-test/SKILL.md` (skip for initial scoping before any code change).
- UI layout, styling, full-stack architecture: load `.agents/skills/fullstack-architect/SKILL.md` (skip for trivial single-file doc edits).

## Subsystem Pointers & Tooling

- Rust core, daemon/FFI, SQLite, vault, security (`docs/ARCHITECTURE.md`): `cargo check -p <crate>` (PowerShell on Windows), `just lint-rust`, `bistre-tool ffi-isolation`.
- Providers, replay, agent loop, tools, MCP, skills (`docs/PROVIDERS_AND_AGENT.md`): `cargo nextest run -p <crate> <name>`, `just test-rust`.
- Sepia Book tokens, Ink Primitives, a11y, l10n (`docs/UI_DESIGN.md`): `just lint-dart`, `just test-flutter`, `just test-goldens`, `just demo-webp`, `bistre-tool i18n-check` / `i18n-gen`.
- Local gates, CI tiers, workflows, release/OTA (`docs/CI_AND_RELEASE.md`): `just check`, `just check-all`, `just check-full`, `tools/bistre-tool` (`check`, `verify-elf`, `version`).
