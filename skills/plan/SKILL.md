---
name: plan
description: Verify open scope, clarify ambiguities early, audit callers and blast radius, assign risk tier, and write a minimal execution brief before editing code.
non_triggers:
  - Single-file trivial edits with unambiguous scope
  - Pure bug reproduction without architectural ambiguity
reads:
  - state/SESSION_STATE.md
  - docs/STACK.md
writes:
  - state/SESSION_STATE.md
---

# Skill: Plan

## Procedure

1. Verify the requirement is genuinely open: inspect targeted files, callers, tests, fixtures, config, and public exports. If current code already satisfies every acceptance criterion under a verified check (including edge cases and partial-fix checks), record `NO-OP` in `state/SESSION_STATE.md` and stop with zero diff.
2. Clarify early: if requirements conflict or a product, schema, or trust-boundary choice is ambiguous, batch blocking questions and ask the user before writing code.
3. Assign a risk tier:
   - `R1 (Low)`: isolated local change, no schema/API/security/data-loss impact.
   - `R2 (Production)`: multi-file change, public interface change, state migration, or shared utility edit.
   - `R3 (High Assurance)`: auth/permissions, cryptography, billing/Wallet Shield, concurrency, or process/safety paths.
4. Decompose into the smallest ordered sequence of atomic edits. For each step, list exact file paths, symbols to touch, and the executable verification command.
5. Identify what can be deleted or reused (existing helper, stdlib, installed dependency) before adding new abstractions.
6. Record scope, file map, abstention/repro status, decisions, rejected alternatives, and risk tier in `state/SESSION_STATE.md`.

## Safety Guardrails

- Do not modify production code, tests, or dependencies while executing this skill.
- Do not invent unrequested requirements, configuration flags, or speculative layers.
- Flag any irreversible operation (destructive migration, external API write, credential change) for explicit user approval before execution.

## Verification Check

- Confirm every file in the plan has an explicit reason to change and every caller of modified signatures is listed.
- Confirm `state/SESSION_STATE.md` contains an executable verification command (`./scripts/agent-check.sh`) before handing off to `skills/implement-refactor/SKILL.md`.
