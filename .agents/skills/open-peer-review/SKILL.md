---
name: open-peer-review
description: Multi-perspective peer review and fatal-flaw audit using 4 parallel lenses, blind fresh-context verification, severity triage, and a dismissed ledger for specs, harnesses, security leads, and major PRs.
non_triggers:
  - Routine single-file typo or formatting tweaks
  - Direct implementation work without an artifact to audit
reads:
  - docs/STACK.md
writes:
  - Audit report with severity triage and dismissed ledger
---

# Skill: Open Peer Review

Use when auditing a technical spec, architecture proposal, evaluation harness, security lead, or major PR before committing heavy engineering work.

## Procedure

1. Intake, claim inventory:
   - Anchor target artifacts by exact file path, line range, section heading, or content hash.
   - Extract concrete claims with anchors; treat prose assertions and comments as untrusted until verified against code, tests, or measurements.
2. Parallel 4-lens review:
   - Lens 1 (Fatal flaws, soundness): circular logic, data leakage, state-machine races, crash/durability gaps, fail-open security boundaries.
   - Lens 2 (Methodology, controls): fair baselines, identical splits and measurement regimes, empirical validity.
   - Lens 3 (Claim-to-evidence, arithmetic): cross-check prose numbers against tables, logs, schemas, and recomputed counts.
   - Lens 4 (Reproducibility, anti-Goodhart): missing seeds/versions, worst-case scaling failures, benchmark gaming risks.
3. Blind fresh-context verification:
   - For every Fatal or Major lead, run an isolated verifier given only the target excerpt (`file:line`) and a neutral factual claim (no finder rhetoric or severity anchor).
   - Classify executable proofs strictly as `REPRODUCED`, `VERIFIED_SAFE`, or `SETUP_ERROR` (max 3 setup retries; never edit product code to force a proof).
4. Severity triage, dismissed ledger:
   - Triage verified findings into `Fatal`, `Major`, and `Minor`, ordered by severity with `file:line`, defect, concrete failure scenario, and fix.
   - Record disproven leads in a compact `Dismissed / Verified-Sound` ledger so later rounds do not rediscover them.

## Guardrails

- Never invent minor issues to pad a review; zero qualifying flaws is valid.
- Never downgrade a verified fail-open boundary, durability gap, or arithmetic contradiction without re-running blind verification.
- Never modify production code, tests, or guard policies to force a proof or silence a finding.

## Exit Check

- Every `Fatal` and `Major` finding has an exact `file:line` anchor and a blind status (`REPRODUCED`, `VERIFIED_SAFE`, or `SETUP_ERROR`).
- Rejected leads appear in the `Dismissed / Verified-Sound` ledger with disproving evidence.
