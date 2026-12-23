---
name: plan
description: Verify open scope, clarify ambiguities, audit callers and blast radius, assign risk tier, and write a minimal execution brief before editing code.
non_triggers:
  - Single-file trivial edits with clear scope
  - Pure bug reproduction without architectural ambiguity
reads:
  - docs/STACK.md
writes:
  - Execution brief in conversation before editing code
---

# Skill: Plan

## Procedure

1. Verify the requirement is genuinely open: inspect targeted files, callers, tests, fixtures, config, and exports. If current code already satisfies every acceptance criterion under a verified check, report `NO-OP` and stop with zero diff.
2. Clarify early: when requirements conflict or a product, schema, or trust-boundary choice is ambiguous, batch blocking questions before writing code.
3. Assign a risk tier:
   - `R1 (Low)`: isolated local change with no schema, API, security, or data-loss impact.
   - `R2 (Production)`: multi-file change, public interface edit, state migration, or shared utility edit.
   - `R3 (High Assurance)`: auth/permissions, cryptography, Wallet Shield, concurrency, or process/safety paths.
4. Decompose into the smallest ordered sequence of atomic edits. List exact file paths, symbols to touch, and the verification command for each step.
5. Identify what to delete or reuse (existing helper, stdlib, installed dependency) before adding new code.
6. Summarize scope, file map, abstention/repro status, decisions, rejected alternatives, and risk tier before editing.

## Guardrails

- Do not edit production code, tests, or dependencies while executing this skill.
- Do not invent unrequested requirements, flags, or speculative layers.
- Flag any irreversible operation (destructive migration, external API write, credential change) for explicit approval first.

## Exit Check

- Every file in the plan has an explicit reason to change and every caller of modified signatures is listed.
- An executable verification command (`just check-all`) is named before implementation starts.
