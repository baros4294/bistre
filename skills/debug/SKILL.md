---
name: debug
description: Isolate root causes of bugs, failing tests, runtime errors, or performance regressions with a minimal reproducer and environment-vs.-code triage before applying a targeted fix.
non_triggers:
  - Greenfield feature implementation with no observed failure
  - Styling or layout polish unrelated to functional defects
reads:
  - state/SESSION_STATE.md
  - docs/STACK.md
writes:
  - Minimal regression test and root-cause fix
  - state/SESSION_STATE.md
---

# Skill: Debug

## Procedure

1. Reproduce and triage first (environment vs. code vs. already resolved):
   - Run the smallest command that triggers the exact reported failure (`cargo nextest run -p <crate> <name>` or `flutter test <file> --plain-name <name>`) and record the verbatim error message, stack trace location, and exit code in `state/SESSION_STATE.md`.
   - Separate environment, dependency, or toolchain faults (such as Git Bash `link` shadowing MSVC `link.exe` on Windows) from application code defects before editing source files.
   - Abstention check: if a rigorous reproducer covering all reported conditions and edge cases passes on the current codebase, verify recent commits and stop with a zero-diff report.
2. Trace callers and data flow: search all callers of the failing symbol and inspect boundary inputs before hypothesizing a fix.
3. Form one falsifiable hypothesis at a time: test it with targeted inspection or assertion output; record disproven hypotheses under rejected alternatives in `state/SESSION_STATE.md`.
4. Fix the root cause once in shared logic rather than patching downstream callers or adding special-case branches.
5. Keep a focused regression test (or calibrated benchmark for performance fixes) that fails before the patch and passes after.

## Safety Guardrails

- Never mask failures by swallowing errors, loosening assertions, skipping tests, modifying test-runner hooks, or adding input-specific fast-paths that overfit tests.
- Bounded retry rule: if 2 consecutive fix attempts fail on the same root error, stop editing, re-read the verbatim failing output, record it in `state/SESSION_STATE.md`, and pivot strategy or escalate to the user.

## Verification Check

- Confirm the new regression test fails without the fix and passes with the fix.
- Run `./scripts/agent-check.sh` and the full affected test suite to confirm zero regressions or new warnings.
