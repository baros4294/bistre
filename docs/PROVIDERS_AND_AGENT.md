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

- **Built-in tools**: Workspace-scoped file read/write/patch (`imara-diff`), glob/grep search (internal `.gitignore`-aware walker, DP glob matcher, `regex-lite`), shell execution (with process job-object / process-group cleanup), web search/fetch (with SSRF and redirect validation), memory read/write, and checkpoint/rewind.
- **Capability-scoped tool sandbox and approvals**: Each turn mints a short-lived, unforgeable `CapabilityToken` (`bistre-protocol::capability`) through `ToolApprovalBroker` bound to the active workspace roots, allowed network hosts, tool scopes, risk ceiling, trust preset, policy revision, and remaining Wallet Shield spend budget. Every tool dispatch and speculative prefetch verifies this capability token before executing; interactive approvals layer single-use `ToolExecutionPermit` grants on top and can be revoked synchronously via `revoke_approvals` / `revoke_approvals_for_key`.
- **Workspace hooks**: Project hooks are hashed and must be explicitly approved (`approve_workspace_hooks`) before execution; any digest change invalidates approval.

### MCP, Skills, Memory, and Subagents

- **MCP (`crates/bistre-core/src/mcp/`)**: Native Streamable HTTP and stdio JSON-RPC client supporting protocol version negotiation, tool discovery, and encrypted per-server bearer tokens.
- **Skills**: Markdown `SKILL.md` bundles loaded from app storage or the mounted workspace (workspace skills shadow same-named app skills; disabled skills are excluded from `/` completion and model invocation).
- **Memory and Cron**: Scoped `memory_entries` persist user/agent notes; `cron_jobs` schedule recurring prompts with 5-field cron expressions.
- **Subagents**: Stateless, bounded child turns (`spawn_subagent`) that inherit a strictly narrowed `CapabilityToken` derived from the parent turn's token via `CapabilityAuthority::narrow` (denying network egress, bounding expiry and tool allowlists, and optionally narrowing workspace subpaths and Wallet Shield spend budgets without ever widening parent authority), executing through the shared approval broker, workspace hook, cancellation, and spend-reservation pipeline without mutating the parent conversation node chain.
- **Wallet Shield**: Fixed-point micro-USD accounting (`wallet_ledger`) enforces per-chat and daily spend limits fail-closed before dispatching billable requests.
