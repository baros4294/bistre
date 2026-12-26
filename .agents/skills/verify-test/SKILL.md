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

1. Audit `git diff` against task scope: verify every edit addresses a real, evidence-backed flaw or requirement and keeps only what beats the baseline on ground-truth metrics or deletes complexity. Check all modified callers, error paths, and reversibility, confirm risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes were flagged for user approval before opening a PR, and flag unnecessary churn or weak logic plainly without softening.
2. Lock invariants permanently and reject weak tests:
   - Assert observable outputs, state transitions, and boundary/failure cases (empty, bounds, invalid input, permission/concurrency checks), never "runs without throwing".
   - Prefer high-signal structural tests and guards with actionable error messages pointing back to the owning doc over brittle one-off regex checks, and prove every new or modified check locks its invariant by confirming it fails without the fix, on a negative case, or under targeted mutation so the same defect is never solved twice.
3. Run deterministic gates in order via `just check` / `just check-all`:
   - Static checks (format, `bistre-tool` (`check`, `i18n-check`, `ffi-isolation`), `cargo clippy -D warnings`, `dart analyze` + `bistre_lints`, `cargo-deny`).
   - Targeted unit and integration tests for modified modules.
   - Full regression suite (`just check-all`) plus `just test-goldens`, PNG review, and actual screenshots + updated Linux gallery goldens on every UI/UX PR.
4. For `R2`/`R3` changes, audit the final `git diff` against `AGENTS.md`. Stop once verification passes without extra polish.
5. Report exact commands run, pass/fail outcomes, test-strength proof, and any `NOT RUN` gaps.

## Guardrails

- Never claim a check passed without observing its verbatim exit code and output after the final edit.
- Visible test or benchmark failure is acceptable while chasing a step-change gain, but never weaken assertions, relax lints, or bypass guard ratchets to force a green run; keep only changes that beat the baseline on ground-truth metrics or delete complexity.
- Mark unavailable runners (Android device, Linux host) explicitly as `NOT RUN` with the reason.

## Exit Check

- End with the `AGENTS.md` invariant 10 receipt: commands passed, `NOT RUN` gates, and residual risks or `shortcut:` markers.
