---
name: open-evo-code
description: Evolutionary and algorithmic code optimization with profiling-first ceiling separation, bounded mutable blocks, immutable subprocess evaluators, anti-Goodhart gates, frozen holdout verification, and differential Rust/Dart porting.
non_triggers:
  - One-off bug fixes or features without a deterministic evaluator
  - UI styling or layout edits
reads:
  - docs/STACK.md
writes:
  - Bounded algorithm candidates, immutable evaluator harness, and differential equivalence tests
---

# Skill: Open Evolutionary Code Optimization (`open-evo-code`)

Use this workflow when optimizing modular algorithms, scheduling or packing policies, compaction heuristics, parsers, or hot-path routines against a deterministic evaluator. Pair with `.agents/skills/open-result-reproduction/SKILL.md` to lock the baseline first.

## Procedure

1. **Suitability & Ceiling Separation:**
   - Profile first to separate soft algorithmic bottlenecks from proven hard physical, I/O, or API ceilings.
   - Pair every stretch optimization target with hard invariant floors (correctness, determinism, memory/time bounds, fail-closed safety).
2. **Harness Authoring:**
   - Isolate mutable logic inside explicit bounded blocks (`EVOLVE-BLOCK-START` / `EVOLVE-BLOCK-END`).
   - Run candidate evaluation in an immutable subprocess with strict CPU and memory limits.
   - Prefer deterministic work counters (operations, allocations, comparisons, bytes scanned) over noisy wall-clock timings.
   - Force `score = 0.0` on any invariant violation, `NaN`, panic, timeout, or worst-case scaling failure.
   - Build a strictly disjoint, frozen `holdout_eval` suite that the search loop never reads.
3. **Baseline Verification Gate:**
   - Verify identical deterministic baseline scores across `>= 2` consecutive runs.
   - Run static AST anti-Goodhart checks to block shortcuts (no external engine smuggling, no cross-call memoization or stale caching, no evaluator tampering).
   - Verify at least 1 intentionally broken mutant scores `0.0` before launching search.
4. **Bounded Search & Plateau Stop:**
   - Cap total evaluations and stop early on plateau (`< epsilon` improvement over `K` consecutive runs).
5. **Post-Win Audit & Cross-Language Porting:**
   - Inspect the winning diff line-by-line and strip any benchmark-specific literals or overfit branches.
   - Verify on the frozen `holdout_eval` suite plus worst-case scaling inputs (`N`, `2N`, `4N`).
   - When porting a winning candidate across languages (such as Python to Rust or Dart), write differential equivalence tests covering edge cases and re-benchmark in release AOT mode (`just perf` or targeted release bench).

## Safety Guardrails

- Never optimize against an unverified baseline or an evaluator that passes a broken mutant.
- Never allow the search loop to inspect `holdout_eval` inputs or modify the evaluator harness.
- Keep final production code compliant with `AGENTS.md` and `docs/STACK.md` (no `unsafe`, bounded memory/loops, `#![deny(unsafe_code)]`, zero dead code).

## Verification Check

- Confirm deterministic baseline repeatability (`>= 2` runs), broken-mutant `0.0` gate, and static AST anti-Goodhart checks passed before search.
- Confirm the winning diff passed line-by-line audit, frozen `holdout_eval`, `N`/`2N`/`4N` scaling checks, differential equivalence tests (if ported), and release AOT benchmarks.
