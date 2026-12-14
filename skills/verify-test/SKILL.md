---
name: verify-test
description: Author high-signal tests resistant to weak assertions, audit diffs for regressions or test-harness tampering, and assemble deterministic acceptance evidence before completion or merge.
non_triggers:
  - Initial architecture scoping before implementation exists
reads:
  - state/SESSION_STATE.md
  - docs/STACK.md
writes:
  - Test files and state/SESSION_STATE.md
---

# Skill: Verify and Test

## Procedure

1. Review `git diff` against the task scope in `state/SESSION_STATE.md`: verify every modified symbol's callers, edge cases, error paths, reversibility, and backward-compatibility requirements.
2. Audit test strength against self-verification gaming:
   - Confirm tests assert observable outputs, state transitions, and boundary/failure conditions (null/empty, bounds, invalid input, permission/concurrency checks), never just "runs without throwing."
   - For every newly authored or modified test, prove it catches faults by confirming it fails on unpatched code, an explicit negative case, or a targeted mutation.
3. Run deterministic gates in order via `just check-fast` / `just check-all`:
   - Static checks (format, `bistre_guard`, `bistre_i18n`, `dead-code --strict`, `cargo clippy -D warnings`, `flutter analyze` + `bistre_lints`, `cargo-deny`).
   - Targeted unit and integration tests for modified modules.
   - Broader regression suite (`just check-all`) plus `just ui-gallery` and PNG review when UI files changed.
4. For `R2` and `R3` changes, audit the final `git diff` cleanly against `AGENTS.md` and `state/SESSION_STATE.md` before finishing.
5. Record exact commands run, pass/fail outcomes, test-strength proof, and any `NOT RUN` gaps in `state/SESSION_STATE.md`.

## Safety Guardrails

- Never claim a check passed without observing its verbatim exit code and output after the final edit.
- Never weaken production assertions, relax test expectations, downgrade linter rules, or bypass guard ratchets to force a green run.
- Preserve reversibility and human authority: never commit, push, open/merge PRs, tag, or release without explicit owner instruction.
- If an environment lacks a required runner (Android device, Linux host), mark that gate explicitly as `NOT RUN` with the reason.

## Verification Check

- End with a 1-2 line report: exact commands passed, gates marked `NOT RUN`, and residual risks or `shortcut:` markers.
