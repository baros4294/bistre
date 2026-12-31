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

1. Audit `git diff` against task scope and canonical contracts (`SOUL.md`, `AGENTS.md`, `docs/ARCHITECTURE.md`, `docs/UI_DESIGN.md`):
   - Verify direct architectural replacement over timid patches, clean layer boundaries, minimalist code (no single-use wrappers, deep nesting, or silent error handling), KISS 4 built-in providers, zero dead compatibility shims, zero U+2014 em dashes, and ASD-STE100 writing hygiene.
   - Check all modified callers, error paths, and reversibility; confirm risky surface removals (such as context ring or assistant tab) or preference-sensitive changes were flagged for user approval before opening a PR.
   - Flag unnecessary churn or weak logic plainly without softening.
2. Lock invariants permanently and reject weak tests:
   - Assert observable outputs, state transitions, and boundary/failure cases (empty, bounds, invalid input, permission/concurrency checks), never "runs without throwing".
   - For UI changes, verify `apps/bistre_app/test/ui_guards/` covers action-bar vertical center delta `<= 1.5 dp`, uniform dropdown widths and right edges `<= 0.5 dp` with trailing chevrons, zero invisible hover-only trailing gaps, `prose_column <= 720 dp` at `1440x900`, `>= 44x44 dp` touch targets at `390x844`, rendered `RenderParagraph` tabular figures on telemetry, live smooth motion/scroll checks, and APCA/critical-red static token checks.
   - Prefer structural tests and guards with actionable error messages pointing to their owning doc over brittle regexes, and prove every new or modified check fails without its fix, on a negative case, or under targeted mutation.
3. Run deterministic gates in order via `just check` / `just check-all` (see `docs/CI_RELEASE.md`):
   - Static checks: formatting, `bistre-tool` (`check`, `i18n-check`, `ffi-isolation`), `cargo clippy -D warnings`, `dart analyze` + standalone AOT `bistre_lints`, `cargo-deny`.
   - Targeted unit and integration tests for modified modules.
   - Full regression suite (`just check-all`) plus, on every UI/UX, layout, or motion PR, `just test-goldens`, inline Before/After PNG tables, updated Linux gallery goldens, and an audited 60 fps MP4 walkthrough per `docs/UI_DESIGN.md` (`MP4 Walkthrough Verification`).
4. For `R2`/`R3` changes, audit the final `git diff` against `AGENTS.md`.
5. Report exact commands run, pass/fail outcomes, test-strength proof, and any `NOT RUN` gaps.

## Guardrails

- Never claim a check passed without observing its verbatim exit code and output after the final edit.
- Never weaken assertions, relax stretch targets or lints, or bypass guard ratchets to force a green run; follow `SOUL.md` and `AGENTS.md` invariant 6.
- Mark unavailable runners (Android device, Linux host) explicitly as `NOT RUN` with the reason.

## Exit Check

- End with the `AGENTS.md` invariant 10 receipt: commands passed, `NOT RUN` gates, and residual risks or `shortcut:` markers.
