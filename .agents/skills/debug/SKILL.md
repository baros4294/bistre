---
name: debug
description: Isolate root causes of bugs, failing tests, runtime errors, or performance regressions with a minimal reproducer and environment-vs-code triage before applying a targeted fix.
non_triggers:
  - Greenfield feature implementation with no observed failure
  - Styling or layout polish unrelated to functional defects
reads:
  - docs/STACK.md
writes:
  - Minimal regression test and root-cause fix
---

# Skill: Debug

## Procedure

1. Reproduce and triage first (environment vs code vs already resolved):
   - Run the smallest command that triggers the exact failure (`cargo nextest run -p <crate> <name>` or `flutter test <file> --plain-name <name>`) and capture the verbatim error, stack trace, and exit code.
   - Separate environment, dependency, or toolchain faults (such as Git Bash `link` shadowing MSVC `link.exe` on Windows) from application defects before editing source files.
   - Abstention check: if a reproducer covering all reported conditions passes on current `main`, verify recent commits and stop with zero diff.
2. Trace callers and data flow: inspect all callers of the failing symbol and boundary inputs before hypothesizing a fix.
3. Form one falsifiable hypothesis at a time: test it with targeted inspection or assertion output, noting disproven hypotheses before pivoting.
4. Fix the root cause once in shared logic rather than patching downstream callers or adding special-case branches.
5. Keep a focused regression test (or calibrated benchmark for performance fixes) that fails before the patch and passes after.

## Guardrails

- Follow `AGENTS.md` invariants 5-7: never silence errors, loosen assertions, skip tests, or overfit inputs; stop after 2 consecutive failed attempts on the same root error and pivot or escalate.

## Exit Check

- Confirm the regression test fails without the fix and passes with it.
- Run `just check-all` and the affected test suite with zero new warnings or regressions.
