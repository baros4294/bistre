---
name: open-hypothesis-lab
description: Step-gated divergent hypothesis generation, adversarial critique, randomized pairwise tournament ranking, and lineage-tracked evolution for open-ended architectural or mechanism exploration.
non_triggers:
  - Single settled implementation path with no competing designs
  - Routine bug fix or minor refactoring
reads:
  - docs/STACK.md
writes:
  - Ranked hypothesis synthesis, discriminator experiments, and dismissed ledger
---

# Skill: Open Hypothesis Lab (`open-hypothesis-lab`)

Use this workflow when exploring open-ended architectural, algorithmic, or mechanism design problems where multiple distinct approaches could succeed.

## Procedure

1. **Goal Framing & Hard Invariants:**
   - Lock the primary objective, hard invariant floors (correctness, fail-closed security, zero silent degradation), and soft architectural ceilings.
2. **Evidence Grounding Brief:**
   - Compile a compact baseline brief summarizing verified SOTA, quantitative baselines, and known dead ends from codebase inspection or verified sources.
   - Never fabricate citations, measurements, or benchmark figures; mark unmeasured facts `[UNVERIFIED]`.
3. **Dual-Track Divergent Generation:**
   - Generate root hypotheses across orthogonal angles, explicitly retaining both the strongest `in_contract` design and the strongest `paradigm_shift` alternative.
   - Deduplicate near-identical proposals before review.
4. **Adversarial Review & Pairwise Tournament:**
   - Critique each hypothesis on mechanistic soundness, novelty, falsifiability, and feasibility; move invariant-failing ideas into `dismissed_ledger` with the violated invariant.
   - Run randomized pairwise comparisons (mitigating A/B position bias) and compute Elo or Bradley-Terry standings programmatically. Report winners only from completed standings.
5. **Targeted Evolution & Lineage:**
   - Evolve finalists to fix review weaknesses or synthesize complementary parents, tracking `parent_ids` explicitly.
   - Re-run tournament comparisons so evolved children must beat their parents to advance.
6. **Synthesis Delivery:**
   - Deliver ranked hypotheses, an `in_contract` vs `paradigm_shift` trade-off comparison, concrete discriminator experiments, and the `dismissed_ledger`.

## Safety Guardrails

- Never relax hard invariant floors (correctness, fail-closed security, zero silent degradation) to rescue a hypothesis.
- Never report tournament winners from informal judgment when pairwise standings are incomplete.
- Never fabricate SOTA claims, citations, or baseline numbers.

## Verification Check

- Confirm both `in_contract` and `paradigm_shift` tracks are represented and compared.
- Confirm every evolved candidate lists `parent_ids` and every eliminated candidate appears in `dismissed_ledger`.
- Confirm each top hypothesis includes a falsifiable discriminator experiment.
