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

1. Audit `git diff` against task scope and `SOUL.md` mandates: verify every edit upholds direct architectural replacement (reject timid, safe, or lazy incremental patches over weak layers; replace weak layers from scratch; beat ground-truth baselines or delete net complexity; never relax stretch targets to match current baselines), objective human visual and cognitive psychology (OKLCH, APCA/WCAG, Gestalt, Fitts's and Hick's laws, Miller's limits, preattentive hierarchy) paired with restrained creativity, anti-me-too competitor parity (use competitors and Mobbin strictly to identify user friction and workflow expectations; never clone or copy competitor UI or features; design original local-first workflows), empirical code-architecture science (Ousterhout deep modules with zero single-use wrapper traits or pass-through boilerplate, shallow control-flow nesting via early returns/guard clauses enforced by `bistre_forbid_deep_nesting`, zero atoms of confusion, locality of behavior, pure-core / effectful-shell separation; Rust parse-don't-validate, typestate and closed enums, cache-friendly zero-copy layouts, zero silent fallbacks or production `.unwrap()`/`.expect()` enforced by `rust-prod-unwrap-expect`; Flutter thin UI layer over Rust projections, `const` immutable widgets, exhaustive sealed `switch`, localized `RepaintBoundary` and narrow listenable scopes), dark brown soot-and-sepia pigment palette with red reserved strictly for critical or destructive states (`bistre_forbid_non_critical_red`, `bistre-palette-critical-red`), show-don't-tell UI/UX (visual state/hierarchy over redundant explanatory prose), unlimited-item scaling (clean vertical lists or compact vertical fuzzy-searchable dropdowns over horizontal extensible item/chip rows), generic UI pattern and copy hygiene (zero decorative emoji, decorative pill clutter, gratuitous gradients, heavy/raw glow shadows, nested bordered boxes, marketing buzzwords, instructional filler, LLM narration comments, parrot docstrings, or dead compat shims), strict technical writing (`doc-technical-writing`), zero U+2014 em dashes, and clean minimal markdown. Check all modified callers, error paths, and reversibility, confirm risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes were flagged for user approval before opening a PR, and flag unnecessary churn or weak logic plainly without softening.
2. Lock invariants permanently and reject weak tests:
   - Assert observable outputs, state transitions, and boundary/failure cases (empty, bounds, invalid input, permission/concurrency checks), never "runs without throwing".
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
