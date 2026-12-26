# Bistre Architecture

Bistre is a local-first AI client with a pure-Rust engine and a thin Flutter glass shell (`Semantics`, IME, GPU canvas on `package:flutter/widgets.dart` only, zero Material or Cupertino). State, projection, domain rules, provider wire dialects, cryptographic vaulting, SQLite persistence, and the agent harness live exclusively in Rust under `crates/`. Keeping Flutter as thin glass gives desktop (daemon IPC) and Android (in-process) one source of truth, prevents split-brain state, and isolates untrusted I/O and persistence in Rust.

## Workspace Crates

The Cargo workspace (Rust edition 2024, MSRV 1.100, version `2.8.0`) contains seven runtime crates plus one build/verification tool:

- `crates/bistre-protocol`: shared DTOs, `DiagnosticKey` taxonomy, canonical node/turn/run types, IPC wire frames, and settings schemas. Zero I/O dependencies.
- `crates/bistre-crypto`: AEAD secret encryption (`chacha20poly1305`), Argon2id key derivation (`argon2`), zeroizing key material (`zeroize`), and OS-backed vault adapters (DPAPI on Windows, Secret Service / keyctl on Linux, Android Keystore bridge via FFI).
- `crates/bistre-storage`: canonical SQLite Schema v1 persistence (`rusqlite` with bundled modern SQLite and `backup`), WAL single-writer actor with bounded short-lived readers, FTS5 search, attachment blobs, checkpoints, and `rusqlite::backup::Backup` online backups.
- `crates/bistre-core`: `InProcessEngine`, provider clients, `ParsedHistory` context assembly, `TurnStepSnapshot` per-turn caching, Wallet Shield fixed-point spend accounting, agent harness, tool runtime, MCP client, subagents, skills, cron scheduler, sync archives, and OTA manifest verification.
- `crates/bistre-ipc-client`: desktop client connecting to `bistre-daemon` over Unix domain sockets (Linux) or named pipes (Windows) with framed JSON-RPC and event subscriptions.
- `crates/bistre-daemon`: headless desktop engine host managing the single `InProcessEngine`, sleep-immunity / wake-lock lifecycle, and local IPC for the desktop shell.
- `crates/bistre-ffi`: direct `dart:ffi` C ABI bridge. Desktop builds compile thin IPC delegation to `bistre-daemon` by default; Android builds enable `--features in-process-engine` to host `InProcessEngine` in-process alongside the Kotlin foreground service.
- `tools/bistre-tool`: repository guard, formatting, dead-code, i18n, FFI isolation, and desktop size/perf ratchet checker (`bistre-tool check`, `bistre-tool ffi-isolation`, `bistre-tool size-check`, `bistre-tool perf`).

## Runtime Topology

1. **Desktop (Linux, Windows)**: `bistre_app` loads `bistre-ffi` (default features) and talks to `bistre-daemon` through `bistre-ipc-client`, sharing one daemon process, one SQLite writer, and one event bus (`engine_events_log`). `bistre-tool ffi-isolation` enforces that default `bistre-ffi` does not pull `bistre-core` or `bistre-storage` into desktop UI builds. Desktop release bundles split Flutter AOT debug symbols outside the shipped bundle (`--split-debug-info=build/debug-info`), optimize native C/Rust/C++ links for size, and strip non-runtime MSVC build leftovers (`.pdb`, `.lib`, `.exp`, `.ilk`, `.iobj`, `.ipdb`) from `runner/Release`.
2. **Android**: `bistre_app` compiles `bistre-ffi` with `--features in-process-engine`. `BistreApplication` kicks off `FlutterLoader.startInitialization` before `MainActivity` creation, `AndroidManifest.xml` enables `ImpellerLazyShaderInitialization=true` so Frame 1 compiles only its solid-fill pipeline, `baseline-prof.txt`/`startup-prof.txt` pack cold-start embedding classes into primary DEX for ART `speed-profile` AOT compilation, `AndroidLifecycleCoordinator` runs background prewarm at `Thread.MIN_PRIORITY`, and `MainActivity` plus the run-scoped foreground service supply Android Keystore vault keys, wake locks, share intents, and host actions over platform method channels.

## Storage and Schema v1

`crates/bistre-storage/src/schema.rs` initializes fresh databases (`user_version = 0`) to canonical Schema v1 in a single `BEGIN IMMEDIATE` transaction verified by `PRAGMA integrity_check`, with zero backward-compatibility or legacy migration shims (Bistre has no legacy schema revisions to preserve, so migration shims only add dead branches and corruption risk). Downgrades (`user_version > 1`) fail closed.

- **Core tables**: `threads`, `nodes` (unique on `(thread_id, id)` with thread-scoped BLAKE3 content-addressed IDs), `dag_edges` (canonical ancestry without parent cascade deletes), `dag_refs` (canonical head pointers without target cascade deletes), `drafts`, `assistants`, `providers`, `kv_meta`, `prompt_templates`, `attachments`.
- **Agent and harness tables**: `agent_runs`, `agent_run_chunks`, `run_steps`, `steering_queue`, `todo_items`, `workspace_checkpoints`, `memory_entries`, `cron_jobs`, `background_tasks`, `tool_execution_intents`, `subagent_transcript_nodes`, `subagent_mailbox`.
- **Operations tables**: `wallet_ledger`, `ota_state`, `engine_events_log`, `pending_remote_deletions`.
- **Durability and backups**: WAL mode with `synchronous = FULL`, single writer serialization, bounded reader pool, and atomic backups using `rusqlite::backup::Backup` to a temporary file followed by `sync_all` and atomic rename.
- **Sync archives**: `crates/bistre-core/src/engine/chat_extras.rs` and `crates/bistre-core/src/platform/archive_validate.rs` package and validate workspace snapshots with SHA-256 verification per attachment and restore them through a staged transaction.

## Cryptography and Security Boundaries

- **Secret vault**: Provider API keys, MCP tokens, and sync passphrases are encrypted at rest via `bistre-crypto` (`XChaCha20-Poly1305`) using keys derived or unwrapped from the OS keystore. Plaintext keys never enter SQLite, logs, or Flutter state.
- **Error boundary**: All Rust boundaries return `BistreResult<T>` carrying a typed `DiagnosticKey` and structured `detail_code`. UI layers localize keys through `l10n/catalog/` without parsing English error strings.
- **Fail-closed safety**: Spend caps (Wallet Shield fixed-point micro-USD ledger), OTA Ed25519/minisign signature checks, per-turn unforgeable capability tokens (`bistre-protocol::capability`, keyed BLAKE3 MAC verified by `ToolApprovalBroker`), single-use tool approval permits, workspace path canonicalization (`cap-std`), and SSRF/redirect egress policies fail closed on any ambiguity.
- **Capability-scoped tool sandbox**: At the start of each turn, `DurableRun` mints a short-lived `CapabilityToken` bound to the turn's exact workspace roots, allowed network hosts, tool allowlist/risk ceiling, trust preset, policy revision, and remaining Wallet Shield spend budget. Tool execution (`tool_batch.rs`, `tool_prefetch.rs`, `agent_tools.rs`) requires a verified `VerifiedCapability` and revokes outstanding tokens synchronously on policy or workspace changes. Subagents (`spawn_subagent`) derive strictly narrowed child tokens via `CapabilityAuthority::narrow`, preventing privilege escalation across workspace roots, network egress, tool scopes, expiry, or spend budgets.
- **Turn execution and ground truth**: `TurnStepSnapshot` captures provider advanced settings, context window, mode, overrides, and canonical tool catalogs once per turn in `engine_runs.rs` / `engine_runs_step.rs`, avoiding repeated per-step storage lookups. Engine decisions use exact ground-truth sources rather than silent heuristics, coarse approximations, or arbitrary fallback defaults so broken invariants fail visibly instead of drifting across runs or platforms. History compaction relies on provider server-side compaction rather than local summary rewriting.
