---
name: implement-refactor
description: Implement features or refactor existing code using the smallest complete readable diff while preserving codebase architecture, code cleanliness, business intent, and trust-boundary safety.
non_triggers:
  - Read-only code reviews or pure bug diagnosis before root cause is known
  - UI visual layout or responsive styling work (pair with skills/ui-design/SKILL.md)
reads:
  - state/SESSION_STATE.md
  - docs/STACK.md
writes:
  - Source files and targeted tests
  - state/SESSION_STATE.md
---

# Skill: Implement and Refactor

## Reuse and Minimalism Hierarchy (Ponytail)

Take the first option that completely solves the root requirement:
1. Eliminate: omit unrequested features, toggles, or wrappers; state omissions in 1 line.
2. Reuse codebase: call an existing helper, module, component, or pattern in the repository.
3. Reuse platform: use standard library or runtime primitives unless the repository wraps them.
4. Reuse installed dependency: never add a new package for logic that fits cleanly in local code.
5. Write minimal readable code: deletion beats addition; avoid increasing nesting, function length, or static-analysis warnings.

## Stack Checks (`docs/STACK.md`)

- Rust (`crates/bistre-*`): keep types narrow and visibility `pub(crate)` or private by default; make invalid states unrepresentable with exhaustive enums; preserve ownership, bounds, Wallet Shield reservations, and `#![deny(unsafe_code)]`.
- Flutter (`apps/bistre_app`): keep state minimal and domain-isolated (do not add new `part of` files or grow `FolioController`); pair with `skills/ui-design/SKILL.md` and `.agents/skills/fullstack-architect/SKILL.md` for visual, layout, or accessibility edits.

## Safety Guardrails

- Satisfy business and domain intent directly; never substitute brittle heuristics for structured fields.
- Update every caller, test, fixture, type export, localization key, and doc affected by signature or behavioral changes.
- Preserve existing error handling, validation, and logging when moving or merging code; never weaken trust-boundary validation, data-loss guards, security checks, or accessibility semantics.
- Mark any intentional bounded trade-off inline as: `shortcut: <limit>, <when to upgrade>`.
- Comment only non-obvious why constraints in 1 line; never narrate what the code does.

## Verification Check

- Run `./scripts/agent-check.sh` (or `--fast` while iterating, then full before finishing) and confirm zero new static-analysis warnings or dead code.
- Add or update at least one focused test for every new branch, loop, parser, or stateful behavior, and verify the test fails when the fix is absent.
- Inspect `git diff --stat` and `git diff` to confirm zero unrelated edits or dead code before finishing, then update `state/SESSION_STATE.md`.
