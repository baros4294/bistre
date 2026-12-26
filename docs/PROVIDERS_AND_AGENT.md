# Providers and Agent Harness

Bistre speaks directly to AI providers and local tools from `crates/bistre-core` without third-party LLM or MCP SDK wrappers.

## Provider Wire Dialects

`ProviderDialect` supports four native HTTP/SSE wire protocols over `hyper` + `rustls` with `rustls-platform-verifier`:

1. **OpenAI Responses (`openai`)**: `/v1/responses` streaming SSE, reasoning summaries, server-side compaction, image/audio/video generation, and built-in web search.
2. **OpenAI Chat Completions (`openai_compatible`)**: `/v1/chat/completions` for OpenRouter, Ollama, LM Studio, vLLM, and custom compatible gateways, with streaming tool calls and reasoning delta extraction.
3. **Anthropic Messages (`anthropic`)**: `/v1/messages` with prompt caching breakpoints, extended thinking blocks, thinking signatures, and tool use/result pairing.
4. **Google Gemini (`gemini`)**: `streamGenerateContent` with thought parts, multimodal inline/file data, and function call/response turns.

### Server-Tool Idle Lifecycle Matrix

`StreamState` tracks in-flight provider-hosted tools with a keyed `ActiveServerTools` ledger (`BTreeSet<String>` plus pause-start timing state) in `crates/bistre-core/src/providers/wire_stream.rs`, and `StreamIdleTracker::observe_frame` (`crates/bistre-core/src/providers/idle_timeout.rs`) holds `IdlePhase::InServerTool` (600s budget) while `state.has_active_server_tools()` is `true`. Once the last active hosted tool exits, the tracker restores the prior semantic phase (`InVisibleText` 120s or `InThinking` 240s) with a fresh deadline. Duplicate start or stop frames are idempotent, and hosted tool argument deltas never clear the ledger; only matching tool completions, terminal events, or subsequent model text/thought/client-tool output clear it.

| Provider Dialect | Enter Ledger (`InServerTool`) | Hold Active Across | Exit / Clear Ledger |
|---|---|---|---|
| **OpenAI Responses** | `response.output_item.added` for `web_search_call`, `code_interpreter_call`, `file_search_call`, `image_generation_call`, `mcp_call` (keyed by item `id` or `output_index`) | Intermediate status/progress frames and parallel hosted tools | Matching `response.output_item.done` (by key), `response.completed`, or model text/thought output |
| **Anthropic Messages** | `content_block_start` for `server_tool_use` (keyed by block `id` or `index`) | `input_json_delta`, `content_block_stop`, and parallel `server_tool_use` blocks | Matching `*_tool_result` block (`tool_use_id`), `message_stop`, or model text/thought output |
| **Google Gemini Interactions** | `step.start` / `content.start` for `google_search_call`, `google_search`, `url_context_call`, `code_execution_call` (keyed by tool kind + `id`/`index`) | Hosted tool `arguments_delta` / `arguments` and `step.stop` / `content.stop` | Matching `google_search_result` / `url_context_result` / `code_execution_result` step, interaction completion, or subsequent model text, thought, or client `function_call` output |

### History Projection and Replay Policy

- `ParsedHistory` (`crates/bistre-core/src/context/parsed_history/`) parses canonical DAG nodes along the active branch once per turn, stripping excluded nodes and preserving role alternation (`enforce_role_alternation_parsed`) while keeping goal reminders distinct from user turns.
- Cross-provider reasoning handoff (`format_cross_provider_reasoning_handoff`) strips opaque signatures when switching providers and caps carried reasoning text with an explicit omitted-character marker.
- Image retention (`plan_image_retention`) tracks recent multimodal nodes by node ID so older image payloads drop cleanly under context budgets while preserving text turns.
- Context breakdown (`context_breakdown.rs`) computes input, output, and reserve token budgets from the model context window and `auto_compact_at_percent` (clamped `50..=95`).
- Paid side effects write an execution intent to SQLite before dispatching HTTP requests, attach idempotency keys where supported, and never auto-retry after any response token or side effect has arrived.

## Agent Harness and Tools

The agent loop (`crates/bistre-core/src/agent/` and `engine/engine_runs*.rs`) runs inside `bistre-core` with cooperative cancellation raced against every `await`.

### Modes and Continuation

- **Chat / Act / Plan**: Threads run in `chat`, `act`, or `plan` mode. Plan mode restricts mutations to read-only inspection and planning tools.
- **Persistent continuation and background tasks**: Long-running commands tracked in `background_tasks` wake the agent when they finish so threads can continue work across turns without polling.
- **Steering queue**: Mid-run user messages enqueue into `steering_queue` and inject cleanly between tool steps without aborting in-flight tool execution.

### Tool Runtime and Trust Presets

- **Built-in tools**: Workspace-scoped file read/write/patch (`imara-diff`), checkpoint-verified speculative multi-file edits (`speculative_edit`), glob/grep search (internal `.gitignore`-aware walker, DP glob matcher, `regex-lite`), shell execution (with process job-object / process-group cleanup), web search/fetch (with SSRF and redirect validation), memory read/write, and checkpoint/rewind.
- **Checkpoint-verified speculative edits (`speculative_edit`)**: Pure state machine, rollback planner (`RollbackStep::expected_after_blake3`, `RollbackReport::{conflicted_files, unpruned_checkpoint_ids}`), and verification classification live in `crates/bistre-protocol/src/speculative_edit.rs`, while `crates/bistre-core/src/tools/speculative_edit.rs` enforces verified capability workspace roots, `read_before_overwrite` via `ReadLedger`, checkpoint-before-disk ordering (`workspace_checkpoints`), explicit verification commands (no implicit command auto-detection), and `wrap_untrusted` framing on verification output. Dispatch enforces advertised-schema membership fail-closed (`ToolScope::AllowList`), resolves the strictest compound permission across `speculative_edit`, `edit`, and `shell` (when `verify` commands are present), prompts on any `verify` command needing an OS shell interpreter, and prompts on any batch containing `op == "delete"` (outside `UnchainedSandbox`). An RAII `SpeculativeEditSession` with a `Drop` rollback guard owns each batch so verification failure, mid-batch apply errors, cancellation, task aborts, or panics run conflict-checked restoration shared with `rewind.rs` (preserving external user edits, retaining conflicted/failed safety checkpoints, reporting `unpruned_checkpoint_ids` on prune errors so `RollbackReport::is_clean()` requires zero failures, zero conflicts, and zero unpruned checkpoints), and invalidate normalized `snap_key` entries in `ReadLedger`.
- **Capability-scoped tool sandbox and approvals**: Each turn mints a short-lived, unforgeable `CapabilityToken` (`bistre-protocol::capability`) through `ToolApprovalBroker` bound to the active workspace roots, allowed network hosts, tool scopes, risk ceiling, trust preset, policy revision, and remaining Wallet Shield spend budget. Every tool dispatch and speculative prefetch verifies this capability token before executing; interactive approvals layer single-use `ToolExecutionPermit` grants on top, refresh tokens strictly via revision-bound `CapabilityAuthority::reissue_monotonic` (failing closed without widening child claims), and revoke synchronously via `revoke_approvals` / `revoke_approvals_for_key` on settings, workspace, or thread-mode changes. `PublicWebTransport` enforces both SSRF public-IP rules and `NetworkHostScope` on the initial request and every HTTP redirect hop, and `verify_tool_network` validates all `web_search` backends (including `auto` and `duckduckgo`) without exemptions.
- **Workspace hooks**: Project hooks are hashed and must be explicitly approved (`approve_workspace_hooks`) before execution; any digest change invalidates approval.

### MCP, Skills, Memory, and Subagents

- **MCP (`crates/bistre-core/src/mcp/`)**: Native Streamable HTTP and stdio JSON-RPC client supporting protocol version negotiation, tool discovery, and encrypted per-server bearer tokens.
  - **HTTP MCP timeout tiers (`HttpRpcBudget`)**: Response-header and JSON body waits are bounded per RPC method rather than inheriting the 10-minute SSE stream ceiling: "server/discover" uses `MCP_DISCOVER_PROBE_TIMEOUT` (10s, matching stdio discovery), "initialize" and "tools/list" use `MCP_CONTROL_TIMEOUT` (30s), and "tools/call" uses `MCP_CALL_TIMEOUT` (60s) for initial headers and JSON bodies.
  - **Shared SSE resume budget (`SseResumeState`)**: `MCP_SSE_MAX_OPEN` (10 minutes) is reserved strictly as one shared wall-clock deadline alongside one cumulative `MAX_MCP_HTTP_RESPONSE_BYTES` cap across the initial `text/event-stream` response and up to `MAX_SSE_RESUME_ATTEMPTS` (3) `Last-Event-ID` `GET` resumptions. Each `200 OK` resumed `GET` inspects `Content-Type`, routing `application/json` replies through the JSON-RPC decoder with `req_id` validation (`matches_expected_id`) and rejecting unexpected content types fail-closed.
  - **404/410 session eviction contract**: HTTP `404` or `410` on a `Last-Event-ID` resume returns a typed `mcp_session_expired` error instead of the prior `mcp_sse_read` / `mcp_sse_empty` error. `settle()` and `is_expired_session_error` never classify `mcp_session_expired` as transient, always evicting the cached HTTP era (`forget_http_era`) and closing/clearing `Mcp-Session-Id` (`close()`) so the next RPC initializes a fresh session.
- **Skills**: Markdown `SKILL.md` bundles loaded from app storage or the mounted workspace (workspace skills shadow same-named app skills; disabled skills are excluded from `/` completion and model invocation).
- **Memory, Hybrid Recall, and Cron**: Scoped `memory_entries` persist user/agent notes with full Latin FTS5 (`memory_entries_fts`) and CJK recall under SQL-enforced workspace isolation. `history_search` and memory lookup share a zero-dependency deterministic hybrid ranker (`bistre-protocol::hybrid_search` + `StorageHandle::hybrid_search`) combining normalized FTS5 BM25, canonical DAG branch ancestry (`dag_edges`, `dag_refs`, including unfolded `BranchFold` spans), explicit tool-result outcomes, pinned status, and hyperbolic recency decay while preserving `wrap_untrusted` framing on all recalled tool outputs and memory entries. `cron_jobs` schedule recurring prompts with 5-field cron expressions.
- **Subagents**: Stateless, bounded child turns (`spawn_subagent`) that inherit a strictly narrowed `CapabilityToken` derived from the parent turn's token via `CapabilityAuthority::narrow` (denying network egress, bounding expiry and tool allowlists, validating `workspace_subpath` through canonical symlink-rejecting `bistre-crypto::fs_confinement::resolve_confined_dir`, and enforcing cumulative settled plus preflight-reserved `MoneyMicros` against `check_spend_budget` before every paid step), executing through the shared approval broker, workspace hook, cancellation, and spend-reservation pipeline without mutating the parent conversation node chain.
- **Wallet Shield**: Fixed-point micro-USD accounting (`wallet_ledger`) enforces per-chat and daily spend limits fail-closed before dispatching billable requests.

## Deterministic Record-and-Replay Harness

Bistre models offline harness fixtures as BLAKE3 content-addressed bundles anchored to DAG lineage (`crates/bistre-protocol/src/replay/`):

- **Fixture format (`ReplayBundle`)**: Versioned (`schema_version: 1`) JSON bundle containing `ReplayLineage` (thread, run, turn, and DAG node IDs), ordered `RecordedProviderExchange` entries (canonical BLAKE3 `RequestFingerprint`, HTTP status/headers subset, ordered `RecordedWireFrame` SSE or plain-JSON payloads, and an explicit `ExchangeTerminal` marker), ordered `RecordedToolExecution` entries (tool name, `call_id`, canonically sorted JSON `arguments_digest`, risk tier, and `RecordedToolOutcome` preserving untrusted framing metadata), and a domain-tagged BLAKE3 `content_hash`.
- **Strict verification and cursor (`ReplayCursor`)**: Loading a fixture via `ReplayBundle::from_verified_json` or `ReplayCursor::new` recomputes the BLAKE3 digest and fails closed with `DiagnosticKey::CryptoSignatureInvalid` on any tampering. Advancing through recorded provider turns and tool calls fails loudly with structured `ReplayDiagnostic` errors on request fingerprint drift, tool/argument mismatch, out-of-order calls, extra calls, or unconsumed entries.
- **Fault injection**: `ReplayFault` injects deterministic cancellation, mid-stream EOF, stream errors, or tool cancellation (including indeterminate non-replay-safe intent states) at exact exchange/frame or tool execution indices.
- **Engine integration (`crates/bistre-core/src/engine/run_machine/wire_replay.rs`)**: `ReplayEngineBuilder::with_recorder` captures live wire frames from `providers/client.rs` and tool outcomes from `agent/agent_tools.rs` into a sealed `ReplayBundle`. `ReplayEngineBuilder::with_wire_replay` attaches `WireReplayDriver` to replay recorded frames through the real `SseFramer`, dialect `StreamState` parsers, untrusted tool framing (`finalize_tool_output`), cancellation handling, and SQLite DAG persistence with zero network I/O.
- **Offline CI replay workflow**: Run `cargo test --locked -p bistre-protocol replay` and `cargo test --locked -p bistre-core --test wire_replay_harness` to execute the millisecond, zero-network regression suite covering wire quirks, cancellation races, untrusted framing, tamper rejection, and record/replay round-trips.

