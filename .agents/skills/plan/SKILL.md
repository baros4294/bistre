---
name: plan
description: Verify open scope, clarify ambiguities, audit callers and blast radius, assign risk tier, and write a minimal execution brief before editing code.
non_triggers:
  - Single-file trivial edits with clear scope
  - Pure bug reproduction without architectural ambiguity
reads:
  - docs/ARCHITECTURE.md
writes:
  - Execution brief in conversation before editing code
---

# Skill: Plan

## Procedure

1. Verify the requirement is genuinely open: inspect targeted files, callers, tests, fixtures, config, and exports. Act only on real, evidence-backed friction or flaws; if current code already satisfies every acceptance criterion under a verified check, report `NO-OP` and stop with zero diff.
2. Clarify early and challenge flawed premises plainly: when requirements conflict, logic is flawed, or a product, schema, or trust-boundary choice is ambiguous, push back directly without softening and batch blocking questions before writing code. Flag risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes for user approval before opening a PR.
3. Assign a risk tier:
   - `R1 (Low)`: isolated local change with no schema, API, security, or data-loss impact.
   - `R2 (Production)`: multi-file change, public interface edit, state migration, or shared utility edit.
   - `R3 (High Assurance)`: auth/permissions, cryptography, Wallet Shield, concurrency, or process/safety paths.
4. Follow `SOUL.md` direct architectural replacement mandate (reject timid, safe, or lazy incremental patches; replace weak layers from scratch over patching; beat ground-truth baselines or delete net complexity; never relax stretch targets to match current baselines). Make maximizing User Experience the primary UI/UX goal, grounded in objective human visual and cognitive psychology (OKLCH, APCA/WCAG, halation, simultaneous contrast, Gestalt, Fitts's and Hick's laws, Miller's working-memory limits, preattentive hierarchy). Enforce original local-first design: analyze user friction and workflow expectations directly; never clone or copy competitor UI or features; design original local-first workflows grounded in objective human visual and cognitive psychology. Keep minimalist code grounded in empirical software engineering and cognitive-load science (Ousterhout deep modules over single-use wrapper traits or pass-through boilerplate, shallow control-flow nesting via early returns and guard clauses, zero atoms of confusion, locality of behavior, pure-core / effectful-shell separation; Rust parse-don't-validate, typestate and closed enums, cache-friendly zero-copy layouts, zero silent fallback shims or unjustified `.unwrap()`/`.expect()`; Flutter thin UI layer over Rust projections, `const` immutable widgets, exhaustive sealed `switch`, localized `RepaintBoundary` and narrow listenable scopes). Apply the UI/UX Design Specification in `docs/UI_DESIGN.md`: OKLCH soot-brown pigment palette (`H = 52-68 deg`, Light/Sepia/Dark) with `status.critical` (`H = 26 deg`) reserved strictly for critical or destructive states, APCA `Lc` floors (body `>= Lc 75`, dark `-Lc 75` to `-Lc 90`), `4/8 dp` grid, `radius.xs..lg` (`4/6/10/14`), ban standalone `> 1.5 dp` colorized left-border blockquote/callout bars without a rounded-rectangle container (allowing colorized left-border accents paired with rounded-rectangle corners), `720 dp` prose/composer rail (`<= 800 dp` code blocks), Material Design 3 breakpoints (`<600`, `600-839`, `840-1199`, `>=1200 dp`), max 2 font families with `FontFeature.tabularFigures()`, 1-3 word sentence-case labels and `<Failure>: <Cause>. <Fix>` errors, unified sidebar (`32/44 dp` rows, zero idle hover gaps), clean single-column drill-down subpages (`Section > Item > Item settings`) for deep entity separation plus single-column continuous scrolling with single-expand menus within a page (forbid dual sidebars and side-by-side 2-column or 3-pane master-detail splits), `<= 1.5 dp` action-bar alignment, `<= 0.5 dp` uniform dropdown columns, smooth critically damped vsync transitions matching sidebar smoothness with zero bounce or overshoot (`0/80/140/100/200/160 ms`, `0 ms` under `disableAnimations`) across all popovers, menus, dialogs, subpages, panels, and disclosures (forbid instant `Duration.zero` pop-in/out or un-animated `showDialog`/`Navigator`/overlay/expansion transitions), smooth scrolling across desktop and mobile scroll views (desktop wheel/trackpad smoothing and smooth scroll physics), `< 1.0 s` skeleton suppression, VSYNC-level SSE streaming via `scheduleFrameCallback` without instant word-burst chunking or fade-in animations on streamed tokens or text, KISS anti-hardcode (allow only the 4 built-in providers `OpenRouter`, `OpenAI`, `Anthropic`, `Google` as built-in presets; forbid extra hardcoded provider presets or canned prompt templates), and `test/ui_guards/` + CI lints. Verify Flutter, Dart, Rust, and package APIs from official docs or source code directly; delete unused paths before adding; enforce show-don't-tell UI/UX (communicate state, hierarchy, and actions visually; allow rich, helpful UX affordances and context while stripping redundant filler) and unlimited-item scaling (design extensible selectors, pickers, and collections as clean vertical lists or compact vertical fuzzy-searchable dropdowns rather than horizontal item lists or chip rows); keep only changes that beat baseline metrics or remove net complexity while preserving layer boundaries.
5. Decompose into an ordered sequence of atomic edits. List exact file paths, symbols to touch, what to delete or reuse, the owning doc update explaining the invariant and why it exists, the high-signal structural test or guard (with clear doc pointers, not brittle one-off regexes) that locks it permanently, and the verification command for each step.
6. Summarize scope, file map, abstention/repro status, decisions, rejected alternatives, and risk tier before editing.

## Guardrails

- Do not edit production code, tests, or dependencies while executing this skill.
- Do not invent unrequested requirements, flags, cosmetic tweaks, or speculative layers.
- Flag any irreversible operation (destructive migration, external API write, credential change) and any risky product/surface removal (such as removing the context ring or assistant tab) or preference-sensitive change for explicit user approval before opening a PR.

## Exit Check

- Every file in the plan has an evidence-backed reason to change and every caller of modified signatures is listed.
- An executable verification command (`just check-all`, plus `just test-goldens`, inline Before/After PNG tables, and an audited 60 fps CFR H.264 High@L4.2 MP4 walkthrough at 16 ms VSYNC steps per `docs/UI_DESIGN.md` `MP4 Walkthrough Verification` for UI/UX, layout, or motion edits) is named before implementation starts.
