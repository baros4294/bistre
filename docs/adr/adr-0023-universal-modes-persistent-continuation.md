# ADR-0023: Universal Act/Plan Modes, Persistent Continuation, and Exhaustive Run Disposition

- Status: Accepted
- Date: 2026-12-13
- Supersedes: Redundant `Chat` vs `Code` thread mode split and boolean-only run completion in `engine_runs.rs`

## Context

1. Premature stream termination (`eof_without_finish`, thinking-only stops, and `max_tokens` truncation) previously committed runs as `RunStatus::Completed`. Typing "continue" manually caused `project_turn_history` to drop empty assistant nodes and merge consecutive user messages, discarding prior reasoning and causing models to restart thinking from scratch.
2. Splitting conversation modes into `Chat`, `Plan`, and `Code` implied Bistre is a coding-only IDE, created redundancy with `/plan` and `/build`, and made `Chat` vs `Code` behave identically in the tool catalog.
3. `/goal` required manual invocation to get persistent completion guarantees, while single-turn chats had no automatic recovery from interrupted streams.

## Decision

1. Universal two-mode model (`ThreadMode::Act | ThreadMode::Plan`):
   - `Act` is the universal default execution mode for answering, writing, research, and tools (subject to Trust Preset). Legacy stored values (`"chat"`, `"code"`, `"build"`, `"act"`) parse directly into `ThreadMode::Act` with zero database migration.
   - `Plan` enforces read-only exploration and refuses write/mutation tools fail-closed.
   - Slash commands expose `/act` (with `/build` alias) and `/plan`.
2. Exhaustive `RunDisposition` and `RunStatus::Incomplete`:
   - `crates/bistre-core/src/continuation.rs` classifies incomplete turns (`ThinkingOnlyStop`, `StreamInterrupted`, `OutputLengthLimit`) and maps terminal run outcomes exhaustively via `RunDisposition` so an interrupted, truncated, or thinking-only turn never finishes as `RunStatus::Completed`.
   - `FfiNodeRecord` exposes `interrupted` and `truncated` flags parsed once from `provider_meta_json`.
3. Default Persistent Mode (`AppSettings.persistent_mode = true`, per-thread `kv_meta["thread_persistent:<id>"]`):
   - Tier 1 (Response Completeness): bounded auto-continuation (`MAX_AUTO_CONTINUATIONS = 3`) on thinking-only stops, stream EOF interruptions, and length truncation. Each continuation reserves and settles Wallet Shield budget separately, injects a bounded thought tail (<= 4,000 chars) + recovery prompt without creating fake user bubbles, and temporarily steps reasoning effort down one notch on a 2nd consecutive thinking-only EOF. If a continuation POST fails after partial output was captured, the partial turn commits immediately with its incomplete diagnostic so nothing is lost.
   - Tier 2 (Goal Persistence): when an open `/goal` exists and Persistent Mode is on, runs bounded verification checks (`goal.max_checks`) and persists `GoalStatus::Stopped` on cancellation or check exhaustion. Single-turn Q&A incurs zero extra LLM calls.
4. Dedicated `continue_turn(thread_id, assistant_node_id)` RPC / FFI action:
   - Resumes an incomplete assistant node directly using its stored partial content and bounded thought tail without appending a duplicate user message, exposed via an inline `Continue` button and `/continue`.

## Rejected Alternatives

- Keeping three modes (`Chat | Plan | Code`): `Chat` and `Code` shared the same tool catalog, overlapped with `/build`, and signaled a coding-only IDE rather than a general assistant.
- Running a verifier LLM call on every non-goal multi-tool turn: adds latency and token cost to routine questions without a clear completion contract; scoping Tier 2 checks strictly to explicit `/goal` threads keeps single-turn Q&A at zero extra calls.
- Inserting synthetic user `"Continue"` bubbles into canonical history: pollutes the transcript, triggers consecutive-user-message merging, and discards prior reasoning.

## Consequences & Verification

- Interrupted and thinking-only turns self-heal automatically by default while strictly honoring Wallet Shield spend caps and retry bounds.
- Users can always resume any incomplete reply in one tap without losing prior thoughts.
- Mode selection is universal across coding, writing, and research workflows.
- Rust wire-level tests in `crates/bistre-core/src/egress_tests.rs` verify auto-continuation, effort step-down, `RunStatus::Incomplete`, `continue_turn` thought-tail replay without duplicate user nodes, zero extra calls on single-turn Q&A, and legacy mode alias parsing.
- `just check-all` and `./scripts/agent-check.sh` enforce zero dead code, zero error silencing, and full Flutter/Rust parity.
