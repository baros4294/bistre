---
name: debug
description: Isolate root causes of bugs, failing tests, runtime errors, or performance regressions with a minimal reproducer and environment-vs-code triage before applying a targeted fix.
non_triggers:
  - Greenfield feature implementation with no observed failure
  - Styling or layout polish unrelated to functional defects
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
4. Fix the root once and subtract before patching: delete dead or redundant paths first. Question accepted implementation defaults, drop old habits, reject safe incremental compromises, and try unproven methods to replace a weak owning layer from scratch with exact ground-truth sources instead of patching downstream callers, adding backward-compatibility/migration shims, or relying on silent heuristics or arbitrary fallback defaults. Accept visible test or benchmark failure while chasing a step-change gain, and keep only what beats the baseline on ground-truth metrics or deletes complexity.
5. Lock the invariant permanently in a focused, high-signal regression test, structural guard (with an actionable error message pointing back to the owning doc), or benchmark that fails before the fix and passes after so the same failure is never solved twice; avoid brittle one-off regex rules. Stop once verified without extra polish.

## Guardrails

- Follow `AGENTS.md` invariants 5-7: never silence errors, loosen assertions, skip tests, or overfit inputs; stop after 2 consecutive failed attempts on the same root error and pivot or escalate.

## Exit Check

- Confirm the regression test fails without the fix and passes with it.
- Run `just check-all` and the affected test suite with zero new warnings or regressions.
