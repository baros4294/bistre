---
name: debug
description: Isolate root causes of bugs, failing tests, runtime errors, or performance regressions with a minimal reproducer and environment-vs-code triage before applying a targeted fix.
non_triggers:
  - Greenfield feature implementation with no observed failure
  - Styling or layout adjustments unrelated to functional defects
reads:
  - docs/ARCHITECTURE.md
writes:
  - Minimal regression test and root-cause fix
---

# Skill: Debug

## Procedure

1. Reproduce and triage with evidence first (environment vs code vs already resolved):
   - Run the smallest command that triggers the exact failure (`cargo nextest run -p <crate> <name>` or `flutter test <file> --plain-name <name>`) and capture the verbatim error, stack trace, and exit code.
   - Separate environment, dependency, or toolchain faults (such as Git Bash `link` shadowing MSVC `link.exe` on Windows) from application defects before editing source files.
   - Abstention check: if a reproducer covering all reported conditions passes on current `main`, verify recent commits and stop with zero diff.
2. Trace callers and data flow: inspect all callers of the failing symbol and boundary inputs before hypothesizing a fix. Challenge flawed assumptions plainly without softening.
3. Test one falsifiable hypothesis at a time with targeted inspection or assertion output, noting disproven hypotheses before pivoting.
4. Follow `SOUL.md` direct architectural replacement mandate (reject timid, safe, or lazy incremental patches; never relax stretch targets to match current baselines; use ground truth over heuristics) focused on maximizing User Experience grounded in objective human visual and cognitive psychology and minimalist code with empirical code-architecture science (Ousterhout deep modules without single-use wrapper traits, shallow control-flow nesting via early returns and guard clauses, zero atoms of confusion, locality of behavior, pure-core / effectful-shell separation, parse-don't-validate with typestate/closed enums, zero silent fallback shims or unjustified `.unwrap()`/`.expect()`): delete dead paths first, replace a weak owning layer cleanly from scratch instead of patching downstream callers or adding compatibility shims, preserve Bistre's dark brown soot-and-sepia OKLCH pigment palette (`H = 52-68 deg`) with `status.critical` (`H = 26 deg`) reserved strictly for critical or destructive states, uphold the `docs/UI_DESIGN.md` UI/UX Design Specification (APCA `Lc` contrast floors, `4/8 dp` grid, `720 dp` prose/composer rail, Material Design 3 breakpoints, `FontFeature.tabularFigures()`, unified sidebar with single-column drill-down subpages (`Section > Item > Item settings`) and single-column continuous scrolling with single-expand menus (forbid dual sidebars and side-by-side 2-column or 3-pane master-detail splits), `<= 1.5 dp` action-bar alignment, `<= 0.5 dp` uniform dropdown columns, smooth critically damped vsync transitions with zero bounce or overshoot (`0 ms` under `disableAnimations`) across all popovers, menus, dialogs, subpages, panels, and disclosures, smooth scrolling across desktop and mobile scroll views (desktop wheel/trackpad smoothing and smooth scroll physics), VSYNC-level SSE streaming via `scheduleFrameCallback` without instant word-burst chunking or fade-in animations on streamed tokens or text, KISS anti-hardcode (allow only the 4 built-in providers `OpenRouter`, `OpenAI`, `Anthropic`, `Google` as built-in presets; forbid extra hardcoded provider presets or canned prompt templates), and `test/ui_guards/`), uphold show-don't-tell UI/UX (communicate visually and allow rich, helpful UX affordances while stripping redundant filler) and unlimited-item scaling (vertical lists or compact vertical fuzzy-searchable dropdowns rather than horizontal item lists or chip rows), and keep only changes that beat baseline metrics or remove net complexity.
5. Lock the invariant permanently in a focused, high-signal regression test, structural guard (with an actionable error message pointing back to the owning doc), or benchmark that fails before the fix and passes after so the same failure is never solved twice; avoid brittle one-off regex rules.

## Guardrails

- Follow `AGENTS.md` invariants 5-7: never silence errors, loosen assertions, skip tests, or overfit inputs; stop after 2 consecutive failed attempts on the same root error and pivot or escalate.

## Exit Check

- Confirm the regression test fails without the fix and passes with it.
- Run `just check-all` and the affected test suite with zero new warnings or regressions.
