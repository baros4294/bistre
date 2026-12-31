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

1. Verify the requirement is open: inspect targeted files, callers, tests, fixtures, config, and exports. Act only on evidence-backed friction or defects; if current code satisfies every acceptance criterion under a verified check, report `NO-OP` and stop with zero diff.
2. Clarify early and challenge flawed premises plainly: when requirements conflict, logic is flawed, or a product, schema, or trust-boundary choice is ambiguous, push back directly without softening and batch blocking questions before writing code. Flag risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes for user approval before opening a PR.
3. Assign a risk tier:
   - `R1 (Low)`: isolated local change with no schema, API, security, or data-loss impact.
   - `R2 (Production)`: multi-file change, public interface edit, state migration, or shared utility edit.
   - `R3 (High Assurance)`: auth/permissions, cryptography, Wallet Shield, concurrency, or process/safety paths.
4. Apply canonical repo standards: follow `SOUL.md` (direct architectural replacement over timid patches, UX psychology, original local-first workflows, minimalist deep modules, KISS 4 built-in providers), `docs/ARCHITECTURE.md` (Flutter/Rust boundary and fail-closed invariants), and `docs/UI_DESIGN.md` (visual, spatial, motion, smooth-scrolling, unlimited-item, and accessibility specification). Verify Flutter, Dart, Rust, and package APIs from official docs or source code directly; delete unused paths before adding; keep only changes that beat ground-truth baselines or remove net complexity.
5. Decompose into an ordered sequence of atomic edits. List exact file paths, symbols to touch, code to delete or reuse, the owning doc update explaining the invariant, the structural test or guard (with clear doc pointers) that locks it permanently, and the verification command for each step.
6. Summarize scope, file map, abstention/repro status, decisions, rejected alternatives, and risk tier before editing.

## Guardrails

- Do not edit production code, tests, or dependencies while executing this skill.
- Do not invent unrequested requirements, flags, cosmetic tweaks, or speculative layers.
- Flag any irreversible operation (destructive migration, external API write, credential change) and any risky surface removal or preference-sensitive change for explicit user approval before opening a PR.

## Exit Check

- Every file in the plan has an evidence-backed reason to change and every caller of modified signatures is listed.
- An executable verification command (`just check-all`, plus `just test-goldens`, inline Before/After PNG tables, and an audited 60 fps MP4 walkthrough per `docs/UI_DESIGN.md` `MP4 Walkthrough Verification` for UI/UX, layout, or motion edits) is named before implementation starts.
