---
name: verify-test
description: Author high-signal tests resistant to weak assertions, audit diffs for regressions or test-harness tampering, and assemble deterministic acceptance evidence before completion or merge.
non_triggers:
  - Initial architecture scoping before implementation exists
reads:
  - docs/ARCHITECTURE.md
writes:
  - Test files
---

# Skill: Verify

## Procedure

1. Audit `git diff` against task scope and `SOUL.md` mandates: verify every edit upholds direct architectural replacement (reject timid, safe, or lazy incremental patches over weak layers; replace weak layers from scratch; beat ground-truth baselines or delete net complexity; never relax stretch targets to match current baselines), objective human visual and cognitive psychology (OKLCH, APCA/WCAG, Gestalt, Fitts's and Hick's laws, Miller's limits, preattentive hierarchy) paired with restrained creativity, original local-first design (analyze user friction and workflow expectations directly; never clone or copy competitor UI or features; design original local-first workflows), empirical code-architecture science (Ousterhout deep modules with zero single-use wrapper traits or pass-through boilerplate, shallow control-flow nesting via early returns/guard clauses enforced by `bistre_forbid_deep_nesting`, zero atoms of confusion, locality of behavior, pure-core / effectful-shell separation; Rust parse-don't-validate, typestate and closed enums, cache-friendly zero-copy layouts, zero silent fallbacks or production `.unwrap()`/`.expect()` enforced by `rust-prod-unwrap-expect`; Flutter thin UI layer over Rust projections, `const` immutable widgets, exhaustive sealed `switch`, localized `RepaintBoundary` and narrow listenable scopes), the `docs/UI_DESIGN.md` UI/UX Design Specification (OKLCH soot-brown `H = 52-68 deg` pigment palette with `status.critical` at `H = 26 deg` reserved strictly for critical or destructive states via `bistre_forbid_non_critical_red` and `bistre-palette-critical-red`, APCA `Lc` contrast floors and dark-mode anti-halation cap `-Lc 75` to `-Lc 90`, `4/8 dp` grid, `radius.xs..lg`, standalone `<= 1.5 dp` left-border cap (colorized left-border accents paired with rounded-rectangle corners are allowed), `720 dp` prose/composer rail, Material Design 3 breakpoints, 2 font families with `FontFeature.tabularFigures()`, 1-3 word sentence-case labels and `<Failure>: <Cause>. <Fix>` errors, unified sidebar with zero idle hover gaps, clean single-column drill-down subpages (`Section > Item > Item settings`) for deep entity separation plus single-column continuous scrolling with single-expand menus within a page (forbid dual sidebars and side-by-side 2-column or 3-pane master-detail splits), `<= 1.5 dp` action-bar alignment, `<= 0.5 dp` uniform dropdown widths/right edges and `16 dp` trailing chevrons, zero bounce/overshoot vsync motion with `< 1.0 s` skeleton suppression and VSYNC-level SSE streaming via `scheduleFrameCallback` (without instant word-burst chunking or fade-in animations on streamed tokens or text), and `test/ui_guards/` + CI lint bans on standalone `> 1.5 dp` colorized left-border blockquote/callout bars without a rounded-rectangle container, `Chip`/`ActionChip`/`ChoiceChip` in pickers, `IntrinsicHeight`/`IntrinsicWidth` in scroll lists, and non-tabular numeric telemetry), show-don't-tell UI/UX (visual state/hierarchy over redundant explanatory prose), unlimited-item scaling (clean vertical lists or compact vertical fuzzy-searchable dropdowns over horizontal extensible item/chip rows), generic UI pattern and copy hygiene (zero decorative emoji, decorative pill clutter, gratuitous gradients, heavy/raw glow shadows, nested bordered boxes, marketing buzzwords, instructional filler, LLM narration comments, parrot docstrings, or dead compat shims), strict technical writing (`doc-technical-writing`), zero U+2014 em dashes, and clean minimal markdown. Check all modified callers, error paths, and reversibility, confirm risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes were flagged for user approval before opening a PR, and flag unnecessary churn or weak logic plainly without softening.
2. Lock invariants permanently and reject weak tests:
   - Assert observable outputs, state transitions, and boundary/failure cases (empty, bounds, invalid input, permission/concurrency checks), never "runs without throwing".
   - For UI changes, verify `test/ui_guards/` covers action-bar vertical center delta `<= 1.5 dp`, uniform dropdown widths and right edges `<= 0.5 dp` with trailing chevrons, zero invisible hover-only trailing gaps, `prose_column <= 720 dp` at `1440x900`, `>= 44x44 dp` touch targets at `390x844`, and APCA/critical-red static token tests.
   - Prefer high-signal structural tests and guards with actionable error messages pointing back to the owning doc over brittle one-off regex checks, and prove every new or modified check locks its invariant by confirming it fails without the fix, on a negative case, or under targeted mutation so the same defect is never solved twice.
3. Run deterministic gates in order via `just check` / `just check-all`:
   - Static checks (format, `bistre-tool` (`check`, `i18n-check`, `ffi-isolation`), `cargo clippy -D warnings`, `dart analyze` + `bistre_lints`, `cargo-deny`).
   - Targeted unit and integration tests for modified modules.
   - Full regression suite (`just check-all`) plus `just test-goldens`, PNG review, inline Before/After PNG tables, updated Linux gallery goldens, and an audited full-range 60 fps CFR H.264 High@L4.2 MP4 walkthrough (16 ms VSYNC steps, Desktop `1920x1080` + Mobile `1080x2340` / `1080x1920` at `3.0` DPR, uploaded to `stitch/pr-assets`, linked without `<video>` tags, verified via `ffprobe` + start/mid/settled keyframes per `docs/UI_DESIGN.md` `MP4 Walkthrough Verification`) on every UI/UX, layout, or motion PR; merging UI/app PRs to `main` automatically refreshes showcase hero PNGs and 60 fps MP4 walkthroughs via `.github/workflows/publish-demo-assets.yml`.
4. For `R2`/`R3` changes, audit the final `git diff` against `AGENTS.md`.
5. Report exact commands run, pass/fail outcomes, test-strength proof, and any `NOT RUN` gaps.

## Guardrails

- Never claim a check passed without observing its verbatim exit code and output after the final edit.
- Never weaken assertions, relax stretch targets or lints, or bypass guard ratchets to force a green run; follow `SOUL.md` and `AGENTS.md` invariant 6.
- Mark unavailable runners (Android device, Linux host) explicitly as `NOT RUN` with the reason.

## Exit Check

- End with the `AGENTS.md` invariant 10 receipt: commands passed, `NOT RUN` gates, and residual risks or `shortcut:` markers.
