# Providers and Agent Harness

Bistre speaks directly to AI providers and local tools from `crates/bistre-core` without third-party LLM or MCP SDK wrappers.

## Provider Wire Dialects

`ProviderDialect` supports four native HTTP/SSE wire protocols over `hyper` + `rustls` with `rustls-platform-verifier`:

1. **OpenAI Responses (`openai`)**: `/v1/responses` streaming SSE, reasoning summaries, server-side compaction, image/audio/video generation, and built-in web search.
2. **OpenAI Chat Completions (`openai_compatible`)**: `/v1/chat/completions` for OpenRouter, Ollama, LM Studio, vLLM, and custom compatible gateways, with streaming tool calls and reasoning delta extraction.
3. **Anthropic Messages (`anthropic`)**: `/v1/messages` with prompt caching breakpoints, extended thinking blocks, thinking signatures, and tool use/result pairing.
4. **Google Gemini (`gemini`)**: `streamGenerateContent` with thought parts, multimodal inline/file data, and function call/response turns.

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
- **Checkpoint-verified speculative edits (`speculative_edit`)**: Pure state machine, rollback planner, and verification classification live in `crates/bistre-protocol/src/speculative_edit.rs`, while `crates/bistre-core/src/tools/speculative_edit.rs` enforces workspace confinement, checkpoint-before-disk ordering (`workspace_checkpoints`), explicit verification commands (no implicit command auto-detection), shell-tier approval policy, and `wrap_untrusted` framing on verification output. Passing checks commit the batch and retain checkpoints for rewind; verification failure, mid-batch apply errors, or cancellation automatically roll back modified/deleted files byte-for-byte, delete newly created files, prune speculative checkpoint rows, and return structured failure diagnostics.
- **Capability-scoped tool sandbox and approvals**: Each turn mints a short-lived, unforgeable `CapabilityToken` (`bistre-protocol::capability`) through `ToolApprovalBroker` bound to the active workspace roots, allowed network hosts, tool scopes, risk ceiling, trust preset, policy revision, and remaining Wallet Shield spend budget. Every tool dispatch and speculative prefetch verifies this capability token before executing; interactive approvals layer single-use `ToolExecutionPermit` grants on top and can be revoked synchronously via `revoke_approvals` / `revoke_approvals_for_key`.
- **Workspace hooks**: Project hooks are hashed and must be explicitly approved (`approve_workspace_hooks`) before execution; any digest change invalidates approval.

### MCP, Skills, Memory, and Subagents

- **MCP (`crates/bistre-core/src/mcp/`)**: Native Streamable HTTP and stdio JSON-RPC client supporting protocol version negotiation, tool discovery, and encrypted per-server bearer tokens.
- **Skills**: Markdown `SKILL.md` bundles loaded from app storage or the mounted workspace (workspace skills shadow same-named app skills; disabled skills are excluded from `/` completion and model invocation).
- **Memory, Hybrid Recall, and Cron**: Scoped `memory_entries` persist user/agent notes with full Latin FTS5 (`memory_entries_fts`) and CJK recall under SQL-enforced workspace isolation. `history_search` and memory lookup share a zero-dependency deterministic hybrid ranker (`bistre-protocol::hybrid_search` + `StorageHandle::hybrid_search`) combining normalized FTS5 BM25, canonical DAG branch ancestry (`dag_edges`, `dag_refs`, including unfolded `BranchFold` spans), explicit tool-result outcomes, pinned status, and hyperbolic recency decay while preserving `wrap_untrusted` framing on all recalled tool outputs and memory entries. `cron_jobs` schedule recurring prompts with 5-field cron expressions.
- **Subagents**: Stateless, bounded child turns (`spawn_subagent`) that inherit a strictly narrowed `CapabilityToken` derived from the parent turn's token via `CapabilityAuthority::narrow` (denying network egress, bounding expiry and tool allowlists, and optionally narrowing workspace subpaths and Wallet Shield spend budgets without ever widening parent authority), executing through the shared approval broker, workspace hook, cancellation, and spend-reservation pipeline without mutating the parent conversation node chain.
- **Wallet Shield**: Fixed-point micro-USD accounting (`wallet_ledger`) enforces per-chat and daily spend limits fail-closed before dispatching billable requests.

## Deterministic Record-and-Replay Harness

Bistre models offline harness fixtures as BLAKE3 content-addressed bundles anchored to DAG lineage (`crates/bistre-protocol/src/replay/`):

- **Fixture format (`ReplayBundle`)**: Versioned (`schema_version: 1`) JSON bundle containing `ReplayLineage` (thread, run, turn, and DAG node IDs), ordered `RecordedProviderExchange` entries (canonical BLAKE3 `RequestFingerprint`, HTTP status/headers subset, ordered `RecordedWireFrame` SSE or plain-JSON payloads, and an explicit `ExchangeTerminal` marker), ordered `RecordedToolExecution` entries (tool name, `call_id`, canonically sorted JSON `arguments_digest`, risk tier, and `RecordedToolOutcome` preserving untrusted framing metadata), and a domain-tagged BLAKE3 `content_hash`.
- **Strict verification and cursor (`ReplayCursor`)**: Loading a fixture via `ReplayBundle::from_verified_json` or `ReplayCursor::new` recomputes the BLAKE3 digest and fails closed with `DiagnosticKey::CryptoSignatureInvalid` on any tampering. Advancing through recorded provider turns and tool calls fails loudly with structured `ReplayDiagnostic` errors on request fingerprint drift, tool/argument mismatch, out-of-order calls, extra calls, or unconsumed entries.
- **Fault injection**: `ReplayFault` injects deterministic cancellation, mid-stream EOF, stream errors, or tool cancellation (including indeterminate non-replay-safe intent states) at exact exchange/frame or tool execution indices.
- **Engine integration (`crates/bistre-core/src/engine/run_machine/wire_replay.rs`, `wire_tap.rs`)**: `ReplayEngineBuilder::with_recorder` attaches a unified `WireExchangeTap` finalizer in `providers/client.rs` and tool-outcome recording in `agent/agent_tools.rs` and `agent/tool_prefetch.rs` to seal a `ReplayBundle`. `ReplayEngineBuilder::with_wire_replay` attaches `WireReplayDriver` to replay recorded frames with zero network I/O.
- **Fail-closed privacy and cassette redaction**: Recording fails closed on `options.private_requests` (`AppSettings.provider_stateless_default`): when `true`, zero provider exchanges and zero tool outcomes are buffered or written to `ReplayRecorder`. When recording is permitted, every `frame.data`, HTTP response header value (with credential headers such as `authorization`, `x-api-key`, `x-goog-api-key`, `cookie`, and `set-cookie` scrubbed unconditionally), error body/detail, and tool `output_text`, `summary`, and `diff_text` passes through `diag_log::redact_secrets` before entering `ReplayRecorder`.
- **Unified wire tap and replay fidelity guarantees**: `WireExchangeTap` finalizes on every `providers/client.rs` exit path, capturing real HTTP status codes, redacted response headers, `ExchangeTerminal::HttpError` on non-2xx responses, `ExchangeTerminal::StreamError` on pre-output retryable stream errors (`idle_timeout`, `resume_stall`, `stream_io`, and SSE parse errors), and `is_plain_json` derived from the HTTP `Content-Type` header (`application/json` vs `text/event-stream`). On playback, `WireReplayDriver` reconstructs wire bytes and feeds every frame through `SseFramer`, enforces `allowed_tool_names` and canonical `tools_hash` in `RequestFingerprint`, drives `StreamIdleTracker::observe_frame` per frame, delivers incremental `on_delta` and `on_thinking` callbacks through `engine_runs_stream.rs`'s shared `edge_buf`/WAL flush pipeline, and runs deterministic canonical-order `tool_prefetch` during both recording and replay.
- **Offline CI replay workflow**: Run `cargo test --locked -p bistre-protocol replay` and `cargo test --locked -p bistre-core --test wire_replay_harness` to execute the millisecond, zero-network regression suite covering wire quirks, cancellation races, untrusted framing, tamper rejection, and record/replay round-trips.

