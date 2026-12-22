---
name: open-result-reproduction
description: Clean-room empirical baseline verification with read-only SHA-256 input locking, pre-registered tolerances, blind deterministic execution, fresh-context audit, and strict reproduction verdicts.
non_triggers:
  - Non-empirical feature, UI, or documentation edits
  - Pure code refactoring with no claimed benchmark or baseline metric
reads:
  - docs/STACK.md
writes:
  - Pre-registered reproduction plan, chronological run trace, and reproduction verdict
---

# Skill: Open Result Reproduction (`open-result-reproduction`)

Use this workflow when verifying empirical baselines, published benchmarks, or claimed performance/eval numbers before building or optimizing on top of them.

## Procedure

1. **Target Spec & Read-Only Input Lock:**
   - Extract exact target claims, metrics, units, dispersion, and sample count (`n`).
   - Lock all input datasets, fixtures, and configs read-only with SHA-256 digests.
   - Declare the mode explicitly: `Blind-from-Paper` (implementing from written spec) or `Artifact-Audit` (auditing existing code/data).
2. **Pre-Registered Plan:**
   - Document exact method steps, spec ambiguities, environment pins, and quantitative pass/fail tolerances before running compute.
3. **Blind Implementation & Deterministic Execution:**
   - Pin runtime, compiler, and dependency versions.
   - Implement strictly from the written spec without target-chasing or seed cherry-picking.
   - Verify zero train/test or eval/holdout leakage and log full chronological execution traces.
   - Preserve a strictly separate frozen holdout suite when handing off to `.agents/skills/open-evo-code/SKILL.md`.
4. **Fresh-Context Audit & Strict Verdicts:**
   - Audit metric definitions, units, and edge cases in a clean context.
   - Classify each claim strictly as `Reproduced`, `Partially Reproduced`, or `Not Reproduced`.
   - When a claim is `Partially Reproduced` or `Not Reproduced`, re-anchor all downstream engineering and optimization on the honestly reproduced baseline.

## Safety Guardrails

- Never cherry-pick random seeds, tune hyperparameters against the target number, or silently alter evaluation splits to match a claimed metric.
- Never mix holdout inputs into development runs or leak test answers into the implementation.
- Mark any unrun check or missing environment capability explicitly as `NOT RUN` or `[UNVERIFIED]`.

## Verification Check

- Confirm SHA-256 digests of all locked inputs and pinned toolchain versions are recorded.
- Confirm every target claim carries an explicit verdict (`Reproduced`, `Partially Reproduced`, or `Not Reproduced`) backed by chronological run output.
