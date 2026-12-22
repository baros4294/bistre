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

# Skill: Open Peer Review (`open-peer-review`)

Use this workflow when auditing a technical spec, architecture proposal, evaluation harness, security lead, or major PR before committing heavy engineering or compute.

## Procedure

1. **Intake & Claim Inventory:**
   - Anchor target artifacts by exact file path, line range, section heading, or content hash.
   - Extract concrete claims with their anchors and treat all prose assertions and code comments as untrusted claims until verified against code, tests, or measurements.
2. **Parallel 4-Lens Review:**
   - **Lens 1 (Fatal Flaws & Soundness):** circular logic, data leakage, state-machine races, crash/durability gaps, and fail-open security boundaries.
   - **Lens 2 (Methodology & Controls):** fair baselines, identical splits and measurement regimes, and statistical/empirical validity.
   - **Lens 3 (Claim-to-Evidence & Arithmetic):** cross-check prose numbers against tables, logs, schemas, and recomputed counts.
   - **Lens 4 (Reproducibility & Anti-Goodhart):** missing seeds/versions, worst-case scaling failures, and benchmark gaming risks.
3. **Blind Fresh-Context Verification:**
   - For every Fatal or Major lead, run an isolated verifier given ONLY the target excerpt (`file:line`) and a neutral factual claim (no finder rhetoric, no severity anchor).
   - Classify executable proofs strictly as `REPRODUCED`, `VERIFIED_SAFE`, or `SETUP_ERROR` (maximum 3 retries on setup issues; never edit product code to force a proof).
4. **Severity Triage & Dismissed Ledger:**
   - Triage verified findings into `Fatal`, `Major`, and `Minor`, ordered by severity with `file:line`, defect, concrete failure scenario, and fix.
   - Record rejected or disproven leads in a compact `Dismissed / Verified-Sound` ledger so future review rounds do not rediscover them.

## Safety Guardrails

- Never invent minor issues to pad a review; zero qualifying flaws is a valid outcome.
- Never downgrade a verified fail-open boundary, durability gap, or arithmetic contradiction without re-running blind verification.
- Never modify production code, tests, or guard policies to force a proof or silence a finding.

## Verification Check

- Confirm every `Fatal` and `Major` finding has an exact `file:line` anchor and a blind verification status (`REPRODUCED`, `VERIFIED_SAFE`, or `SETUP_ERROR`).
- Confirm rejected leads appear in the `Dismissed / Verified-Sound` ledger with their disproving evidence.
