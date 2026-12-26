---
name: plan
description: Verify open scope, clarify ambiguities, audit callers and blast radius, assign risk tier, and write a minimal execution brief before editing code.
non_triggers:
  - Single-file trivial edits with clear scope
  - Pure bug reproduction without architectural ambiguity
reads:
  - docs/ARCHITECTURE.md
writes:
  - Execution brief in conversation before editing code
---

# Skill: Plan

## Procedure

1. Verify the requirement is genuinely open: inspect targeted files, callers, tests, fixtures, config, and exports. Act only on real, evidence-backed friction or flaws; if current code already satisfies every acceptance criterion under a verified check, report `NO-OP` and stop with zero diff.
2. Clarify early and challenge flawed premises plainly: when requirements conflict, logic is flawed, or a product, schema, or trust-boundary choice is ambiguous, push back directly without softening and batch blocking questions before writing code. Flag risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes for user approval before opening a PR.
3. Assign a risk tier:
   - `R1 (Low)`: isolated local change with no schema, API, security, or data-loss impact.
   - `R2 (Production)`: multi-file change, public interface edit, state migration, or shared utility edit.
   - `R3 (High Assurance)`: auth/permissions, cryptography, Wallet Shield, concurrency, or process/safety paths.
4. Subtract first, try unproven methods, and challenge the layer: before adding anything, ask what can be deleted; before patching anything, ask what whole layer should be replaced. Try unproven methods, replace weak layers from scratch, drop old habits, question accepted implementation defaults, reject safe incremental compromises, and accept visible test or benchmark failure when chasing a step-change gain. Keep only what beats the baseline on ground-truth metrics or deletes complexity, with zero backward-compatibility or legacy migration shims, silent heuristics, coarse approximations, or arbitrary fallback defaults (use exact ground-truth sources) while preserving layer boundaries.
5. Decompose into an ordered sequence of atomic edits. List exact file paths, symbols to touch, what to delete or reuse, the owning doc update explaining the invariant and why it exists, the high-signal structural test or guard (with clear doc pointers, not brittle one-off regexes) that locks it permanently, and the verification command for each step. Stop scope the moment extra polish stops moving real user value.
6. Summarize scope, file map, abstention/repro status, decisions, rejected alternatives, and risk tier before editing.

## Guardrails

- Do not edit production code, tests, or dependencies while executing this skill.
- Do not invent unrequested requirements, flags, polish, or speculative layers.
- Flag any irreversible operation (destructive migration, external API write, credential change) and any risky product/surface removal (such as removing the context ring or assistant tab) or preference-sensitive change for explicit user approval before opening a PR.

## Exit Check

- Every file in the plan has an evidence-backed reason to change and every caller of modified signatures is listed.
- An executable verification command (`just check-all`, plus `just test-goldens` for UI edits) is named before implementation starts.
