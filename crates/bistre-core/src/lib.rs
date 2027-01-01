//! Pure Rust domain engine for Bistre (ADR-0003).
//!
//! Invariants:
//! - Zero dependency on Flutter, `flutter_rust_bridge`, GUI toolkits, or OS tray crates.
//! - Unifies Embedded (Android) and Local Daemon (Desktop IPC) behind `EngineClient`.
//! - Stores API keys strictly in node-local `SecretVault` (Windows DPAPI / OS vault), never plaintext SQLite.
//! - Streams real responses over OS-native HTTP/TLS transports across Big 3 + Custom dialects (Spec 02).

#![recursion_limit = "256"]

#[cfg(feature = "desktop-host")]
use crate::tool_spill::err_ota_integrity;
pub(crate) mod agent;
pub(crate) mod catalog;
pub(crate) mod context;
pub(crate) mod engine;
pub mod mcp;
pub(crate) mod media;
#[cfg(feature = "desktop-host")]
pub(crate) mod ota;
pub(crate) mod platform;
pub(crate) mod providers;
pub use bistre_runtime::task_spawn;
#[cfg(test)]
mod tests;
pub(crate) mod tools;

pub use agent::agent_tools::{ToolPermission, WireFunctionDef, WireSchema, WireTool};
#[cfg(feature = "desktop-host")]
pub use agent::bg_tasks::{BackgroundTaskManager, ShellLaunchMode};
#[cfg(feature = "desktop-host")]
pub use agent::cron;
#[cfg(feature = "desktop-host")]
pub use agent::reactive_wakeup::dispatch_task_control;
#[cfg(feature = "desktop-host")]
pub use agent::shell_exec;
pub use agent::{goal, hooks};
pub use catalog::utility;
pub use context::replay_policy;
#[cfg(feature = "desktop-ipc")]
pub use engine::engine_rpc::LocalIpcEngine;
pub use engine::events::{BroadcastEvent, EngineEventReceiver};
#[cfg(feature = "desktop-host")]
#[doc(hidden)]
pub mod daemon_rpc {
    #[cfg(feature = "desktop-ipc")]
    pub use crate::catalog::settings_projection::EngineSettingsClient;
    #[cfg(feature = "desktop-ipc")]
    pub use crate::engine::bin_rpc::{binary_rpc_handler_names, extra_binary_rpc_handler_names};
    pub use crate::engine::bin_rpc::{try_dispatch_binary_rpc, try_dispatch_core_binary_rpc};
    #[cfg(feature = "desktop-ipc")]
    pub use crate::engine::engine_rpc::{
        ENGINE_RPC_CLASSIFICATIONS, ENGINE_RPC_METHODS, json_rpc_handler_names,
    };
    pub use crate::engine::engine_rpc::{
        dispatch_engine_rpc, to_payload, try_dispatch_binary_body_rpc,
    };
    #[cfg(feature = "desktop-ipc")]
    pub use crate::engine::render_projection::EngineRenderClient;
}
pub use media::{attachments, remote_cleanup};
#[cfg(feature = "desktop-host")]
#[doc(hidden)]
pub use ota::release_cli::run_ota_manifest_cli;
#[cfg(any(windows, target_os = "linux"))]
pub use platform::audio;
#[cfg(feature = "desktop-host")]
pub use platform::desktop_helpers;
#[cfg(target_os = "android")]
pub use platform::http_clients::{
    android_jstring_to_string, register_android_class_loader, register_android_jvm,
};
#[doc(hidden)]
pub use platform::mini_zip;
pub use platform::power;
pub use platform::{data_wipe, http_types, net, process_util, url_parse, vault_key};
pub use providers::{AtomicStopSignal, credentials, privacy_policy};
#[cfg(feature = "desktop-host")]
pub use tools::rules;
pub use tools::{OutputTrustPolicy, ToolExecutionOutput, classify_tool_risk, secret_paths, skills};
#[cfg(feature = "desktop-host")]
pub use tools::{tool_glob, tool_grep, tool_read_with_media};

#[cfg(feature = "desktop-host")]
pub(crate) use agent::bg_tasks;
pub(crate) use agent::{
    agent_approvals, agent_context, agent_tools, approval, reactive_wakeup, tool_batch,
};
#[cfg(feature = "desktop-ipc")]
pub(crate) use bistre_ipc_client::{
    client as ipc_client, pool as ipc_pool, relaunch as ipc_relaunch,
};
pub(crate) use catalog::{registry, settings_bundle, utility_chat, utility_tools};
pub(crate) use context::{
    context_breakdown, context_exclusion, context_prune, grounding, harness_prompt, history_limit,
    history_recall, long_decode, reasoning_details, token_estimate as tokenizer, tps_metrics,
    turn_context, wire_history, wire_history_gemini,
};
pub(crate) use engine::off_worker;
pub(crate) use engine::{
    chat_extras, durability, engine_client, engine_grounding, engine_rpc, engine_runs, events,
    run_commit, wallet,
};
#[cfg(feature = "desktop-host")]
pub(crate) use mcp::mcp_stdio;
pub(crate) use mcp::{mcp_era, mcp_listen, mcp_refresh, mcp_registry, mcp_tasks};
pub(crate) use media::{
    attachment_upload, chat_files, live_voice, media_fallback, media_gen, media_jobs, media_pick,
    media_wire, mime_sniff, office_text, voice,
};
#[cfg(feature = "desktop-host")]
pub(crate) use ota::{ota_install, ota_manifest};
pub(crate) use platform::{diag_log, forensic_cleanup, http_clients, ssrf, storage_files};
pub(crate) use providers::{
    capability_cache, custom_headers, error_policy, finish, provider_backoff, provider_prefs,
    raw_exchange, request_body, sse, wire_parse, wire_stream,
};

pub(crate) use events::ok_opt;
#[cfg(test)]
pub(crate) use tests::{egress_tests, test_support, wallet_flow_tests};
pub(crate) use tool_spill::{err_internal as internal_err, err_invalid as invalid_input};
pub(crate) use tools::{
    assistant_tools, computer_use, paid_tools, tool_call_ids, tool_spill, web_search, web_tools,
};
#[cfg(feature = "desktop-host")]
pub(crate) use tools::{fs_tools, shell_progress};

pub use bistre_crypto::VaultKey;
pub use bistre_protocol::{BootSnapshot, ThreadSnapshotRequest};
#[doc(hidden)]
pub use context::context_prune::apply_masked_tools as bench_apply_masked_tools;
#[doc(hidden)]
pub use context::grounding::extract_markdown_link_sources;
#[doc(hidden)]
pub(crate) use context::history_helpers as compaction;
#[doc(hidden)]
pub use context::token_estimate::count_tokens as bench_count_tokens;
pub use context::token_estimate::is_initialized as tokenizer_is_initialized;
pub use context_breakdown::ContextBreakdown;
pub use context_prune::PruneThreadContextResult;
#[doc(hidden)]
pub use engine::bin_rpc::all_binary_rpc_handler_names;
pub use engine::bin_rpc::try_dispatch_binary_rpc;
pub use engine::engine_queries::{
    CheckpointMetadata, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry,
    register_allocator_reclaim_hook,
};
pub use engine::run_machine;
pub use engine::thread_snapshot::ThreadSnapshot;
pub use engine_client::EngineClient;
pub use engine_grounding::NodeGrounding;
pub use engine_rpc::dispatch_engine_rpc;
#[doc(hidden)]
pub use engine_rpc::to_payload;
use engine_runs::utc_day_start_unix_ms;
pub use platform::diag_log::{
    format_redacted_panic_text, install_redacted_panic_hook, record_rss_sample,
    record_slow_cold_start, record_slow_query,
};
#[doc(hidden)]
pub use providers::{
    sse::{SseFrame, SseFramer},
    wire_stream::StreamState,
};

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::events::{emit, emit_logged};
use bistre_crypto::LocalSecretVault;
use bistre_protocol::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreError, BistreResult, CronJobRecord, CursorEventRecord, DiagnosticKey,
    DraftRecord, EngineEvent, GenerationParams, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros,
    NodeRecord, NodeRole, PowerGuardStatus, ProviderDialect, ProviderModelInfo, ProviderPatch,
    ProviderProfile, RunStepKind, RunStepRecord, SearchHit, SearchNodesFilter, SteeringLane,
    SteeringMessage, StorageFileEntry, StorageStats, StreamChunk, SystemPowerEvent, ThreadMode,
    ThreadPatch, ThreadSummary, ToolRiskTier, UpdateCheckResult,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use credentials::KeyRing;
use power::{NoopPowerGuardBackend, PowerCoordinator, PowerGuardBackend};
use tokio::sync::{Notify, broadcast};
use uuid::Uuid;

/// Crate semver exposed in health diagnostics.
pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Longest a new run waits for the previous run in the same chat to stop.
pub(crate) const PREVIOUS_RUN_STOP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

const EVENT_BUS_CAPACITY: usize = 64;

/// Boxed future type for object-safe async `EngineClient` implementations.
pub use bistre_runtime::BoxFuture;

enum LazyVault {
    Unopened { pending_key: Option<VaultKey> },
    Opened(Arc<LocalSecretVault>),
}

fn open_vault_locked(data_dir: &Path, state: &mut LazyVault) -> Arc<LocalSecretVault> {
    match state {
        LazyVault::Opened(vault) => Arc::clone(vault),
        LazyVault::Unopened { pending_key } => {
            let key = pending_key.take();
            let vault = match LocalSecretVault::open(data_dir, key) {
                Ok(v) => Arc::new(v),
                Err(err) => {
                    events::warn_err(&err, "lazy local secret vault open failed");
                    Arc::new(LocalSecretVault::locked_unavailable(
                        data_dir,
                        "vault_unavailable",
                    ))
                }
            };
            *state = LazyVault::Opened(Arc::clone(&vault));
            vault
        }
    }
}

/// In-process Rust engine backed by `StorageHandle`, `LocalSecretVault`, `PowerCoordinator`, and OS-native HTTP/TLS.
pub struct InProcessEngine {
    data_dir: PathBuf,
    storage: Arc<StorageHandle>,
    /// Atomically guarded lazy secret vault and pending startup key.
    vault: Mutex<LazyVault>,
    /// Serializes runtime `unlock_vault` and `reset_vault` transitions.
    vault_lifecycle_lock: Arc<tokio::sync::Mutex<()>>,
    http: http_clients::SwappableHttpPool,
    /// Update feeds and artifacts (`http_clients::ota_client`); never carries credentials.
    #[cfg(feature = "desktop-host")]
    ota_http: http_clients::SwappableHttpPool,
    /// Hardened transport for every model-directed fetch (never the provider client), lazily initialized.
    web: std::sync::OnceLock<ssrf::PublicWebTransport>,
    /// Loopback-or-public MCP HTTP transport (redirects refused, per-call timeout), lazily initialized.
    mcp_http: std::sync::OnceLock<mcp::McpHttpTransport>,
    /// Live single-flight pricing registry (no hardcoded model rates), lazily initialized.
    pricing: std::sync::OnceLock<Arc<registry::PricingRegistry>>,
    /// Per-`(provider_id, model_id)` runtime set of models that rejected reasoning fields with 400.
    reasoning_unsupported: Arc<Mutex<std::collections::HashSet<(String, String)>>>,
    /// Single-writer per-thread registry for active run cancellation, waking, and completion.
    run_registry: Arc<engine::thread_run_registry::ThreadRunRegistry>,
    /// One backoff per provider shared by every run.
    provider_backoff: Arc<provider_backoff::ProviderBackoff>,
    /// Run-scoped stale-read guard for workspace edits.
    #[cfg(feature = "desktop-host")]
    read_ledger: Arc<tools::ReadLedger>,
    /// Single tool dispatch gate (one-use permits, synchronous revocation).
    broker: Arc<approval::ToolApprovalBroker>,
    /// Live tool-approval waiters keyed by `call_id`.
    pending_approvals: agent_tools::PendingApprovalMap,
    /// Thread-scoped auto-approved tool names granted via `ApproveForThread`.
    thread_auto_approvals: agent_tools::ThreadAutoApprovals,
    /// Threads granted one upcoming run of unpriced requests via `allow_unpriced_once`.
    unpriced_allowed: Mutex<std::collections::HashSet<String>>,
    power: Arc<PowerCoordinator>,
    events_tx: broadcast::Sender<BroadcastEvent>,
    active_runs: Arc<AtomicU32>,
    /// Coordinates exclusive store swaps (restore / sync pull commit) against active runs and GC.
    pub(crate) maintenance_barrier: Arc<tokio::sync::RwLock<()>>,
    /// Serializes storage GC, database backup/restore, and snapshot sync operations.
    maintenance_lock: Arc<tokio::sync::Mutex<()>>,
    /// Set once a desktop installer took over; the daemon then exits as the app leaves.
    update_handed_over: Arc<AtomicBool>,
    /// The last signature-verified OTA manifest; `stage_update` acts only on this, never on
    /// fields round-tripped through the UI.
    #[cfg(feature = "desktop-host")]
    verified_update: Arc<Mutex<Option<ota::VerifiedManifest>>>,
    /// Every spawned run; shutdown cancels and drains them before closing storage.
    run_tasks: Arc<Mutex<task_spawn::ErasedJoinSet<()>>>,
    /// Release key override (tests only); unset uses `ota::OFFICIAL_RELEASE_PUBKEY_B64`.
    #[cfg(feature = "desktop-host")]
    ota_release_key: std::sync::OnceLock<String>,
    /// Package kind override (tests only, so a check reads the same asset on every host);
    /// unset uses `OtaTarget::current`.
    #[cfg(feature = "desktop-host")]
    ota_target: std::sync::OnceLock<Option<ota_manifest::OtaTarget>>,
    /// Active bidirectional Live Voice WebSocket sessions, lazily initialized.
    live_voice: std::sync::OnceLock<Arc<voice::LiveVoiceManager>>,
    /// Offline desktop local STT model manager and idle-unloading worker, lazily initialized.
    local_stt: std::sync::OnceLock<Arc<media::local_stt::LocalSttManager>>,
    /// Native host-bridge coordinator and ephemeral screenshot buffer (`computer_use`), lazily initialized.
    host_actions: std::sync::OnceLock<Arc<computer_use::HostActionBroker>>,
    /// Event-driven background shell task coordinator, lazily initialized on first use.
    #[cfg(feature = "desktop-host")]
    bg_tasks: std::sync::OnceLock<Arc<BackgroundTaskManager>>,
    /// Signaled whenever `settings.ui_prefs` or `settings.tray_labels` changes in `kv_meta`.
    tray_config_changed: Arc<Notify>,
    /// Bounded TTL cache for draft-invariant composer context breakdowns.
    breakdown_cache: context_breakdown::InvariantBreakdownCache,
    /// Bounded TTL/LRU cache for exact pre-send provider token counts.
    exact_token_cache: bistre_protocol::token_count_wire::ExactTokenCountCache,
    /// Optional deterministic replay seams (`None` in production builds).
    #[cfg(any(test, feature = "replay-harness"))]
    replay: run_machine::replay::ReplayConfig,
    /// Readiness gate for deferred boot housekeeping (awaited before runs/media jobs start).
    boot_housekeeping: engine::engine_queries::BootHousekeepingGate,
}

/// Unified snapshot of live and durable work that keeps an active-scoped daemon alive.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ActiveWorkSummary {
    pub active_runs: u32,
    pub durable_runs: u32,
    pub live_background_tasks: u32,
    pub enabled_cron_jobs: u32,
}

impl ActiveWorkSummary {
    /// Combined active work count; uses `active_runs.max(durable_runs)` so the `DidResume`
    /// handoff between SQLite `Running` and worker registration never drops to 0.
    #[must_use]
    pub const fn total(&self) -> u32 {
        let runs = if self.active_runs >= self.durable_runs {
            self.active_runs
        } else {
            self.durable_runs
        };
        runs.saturating_add(self.live_background_tasks)
            .saturating_add(self.enabled_cron_jobs)
    }

    /// Whether any live or durable work is currently keeping the daemon active.
    #[must_use]
    pub const fn is_active(&self) -> bool {
        self.total() > 0
    }
}

impl std::fmt::Debug for InProcessEngine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InProcessEngine")
            .field("active_runs", &self.active_runs.load(Ordering::Relaxed))
            .finish_non_exhaustive()
    }
}

impl InProcessEngine {
    /// Opens the local SQLite WAL store and OS-backed `SecretVault` inside `data_dir`.
    /// `vault_key` seals the vault on Linux/Android (see [`vault_key::resolve_vault_key`]); Windows
    /// passes `None` and uses DPAPI.
    pub fn open(
        data_dir: impl AsRef<Path>,
        vault_key: Option<VaultKey>,
    ) -> BistreResult<Arc<Self>> {
        Self::open_with_power_guard(data_dir, Arc::new(NoopPowerGuardBackend), vault_key)
    }

    /// Opens the engine with an explicit platform `PowerGuardBackend` (Win32 / Linux logind / Android FGS).
    pub fn open_with_power_guard(
        data_dir: impl AsRef<Path>,
        power_backend: Arc<dyn PowerGuardBackend>,
        vault_key: Option<VaultKey>,
    ) -> BistreResult<Arc<Self>> {
        Self::open_with_http(
            data_dir,
            power_backend,
            vault_key,
            None,
            false,
            #[cfg(any(test, feature = "replay-harness"))]
            run_machine::replay::ReplayConfig::default(),
        )
    }

    #[cfg(any(test, feature = "replay-harness"))]
    pub(crate) fn open_with_replay(
        data_dir: impl AsRef<Path>,
        power_backend: Arc<dyn PowerGuardBackend>,
        vault_key: Option<VaultKey>,
        replay: run_machine::replay::ReplayConfig,
    ) -> BistreResult<Arc<Self>> {
        Self::open_with_http(data_dir, power_backend, vault_key, None, true, replay)
    }

    /// Opens the engine over a test provider client (`http_clients::provider_client_resolving`).
    #[cfg(test)]
    pub(crate) fn open_for_test(
        data_dir: impl AsRef<Path>,
        http: http_clients::HttpClient,
    ) -> BistreResult<Arc<Self>> {
        let engine = Self::open_with_http(
            data_dir,
            Arc::new(NoopPowerGuardBackend),
            Some(VaultKey::generate()?),
            Some(http),
            true,
            run_machine::replay::ReplayConfig::default(),
        )?;
        // Tests are hermetic: never fetch live price lists from the internet.
        let mut settings = engine.storage.load_settings()?;
        settings.pricing_auto_refresh = false;
        engine.storage.save_settings(settings)?;
        Ok(engine)
    }

    fn open_with_http(
        data_dir: impl AsRef<Path>,
        power_backend: Arc<dyn PowerGuardBackend>,
        vault_key: Option<VaultKey>,
        preseeded_http: Option<http_clients::HttpClient>,
        fast_test_sync: bool,
        #[cfg(any(test, feature = "replay-harness"))] replay: run_machine::replay::ReplayConfig,
    ) -> BistreResult<Arc<Self>> {
        let started = std::time::Instant::now();
        let dir = data_dir.as_ref().to_path_buf();
        data_wipe::run_pending(&dir)?;
        let db_path = dir.join("bistre.sqlite");
        let storage = if fast_test_sync {
            StorageHandle::open_test_ephemeral(&db_path)?
        } else {
            StorageHandle::open(&db_path)?
        };
        let power = PowerCoordinator::new(power_backend);
        storage.release_all_wallet_reservations()?;
        let boot_housekeeping = engine::engine_queries::BootHousekeepingGate::new();
        let (events_tx, _) = broadcast::channel(EVENT_BUS_CAPACITY);
        let boot_http = preseeded_http.clone();
        let http = engine::engine_queries::init_http_lock(preseeded_http);
        #[cfg(feature = "desktop-host")]
        let ota_http =
            http_clients::SwappableHttpPool::with_optional_client(None, http_clients::ota_client);
        let engine = Arc::new(Self {
            data_dir: dir.clone(),
            storage: Arc::clone(&storage),
            vault: Mutex::new(LazyVault::Unopened {
                pending_key: vault_key,
            }),
            vault_lifecycle_lock: Arc::new(tokio::sync::Mutex::new(())),
            http,
            #[cfg(feature = "desktop-host")]
            ota_http,
            mcp_http: std::sync::OnceLock::new(),
            web: std::sync::OnceLock::new(),
            pricing: std::sync::OnceLock::new(),
            reasoning_unsupported: Arc::new(Mutex::new(std::collections::HashSet::new())),
            run_registry: Arc::new(engine::thread_run_registry::ThreadRunRegistry::new()),
            provider_backoff: Arc::new(provider_backoff::ProviderBackoff::default()),
            #[cfg(feature = "desktop-host")]
            read_ledger: Arc::new(tools::ReadLedger::default()),
            broker: Arc::new(approval::ToolApprovalBroker::try_new()?),
            pending_approvals: Arc::new(Mutex::new(HashMap::new())),
            thread_auto_approvals: Arc::new(Mutex::new(agent_tools::ApprovalMemory::default())),
            unpriced_allowed: Mutex::new(std::collections::HashSet::new()),
            power: Arc::clone(&power),
            events_tx: events_tx.clone(),
            active_runs: Arc::new(AtomicU32::new(0)),
            maintenance_barrier: Arc::new(tokio::sync::RwLock::new(())),
            maintenance_lock: Arc::new(tokio::sync::Mutex::new(())),
            update_handed_over: Arc::new(AtomicBool::new(false)),
            #[cfg(feature = "desktop-host")]
            verified_update: Arc::new(Mutex::new(None)),
            run_tasks: Arc::new(Mutex::new(task_spawn::ErasedJoinSet::new())),
            #[cfg(feature = "desktop-host")]
            ota_release_key: std::sync::OnceLock::new(),
            #[cfg(feature = "desktop-host")]
            ota_target: std::sync::OnceLock::new(),
            live_voice: std::sync::OnceLock::new(),
            local_stt: std::sync::OnceLock::new(),
            host_actions: std::sync::OnceLock::new(),
            #[cfg(feature = "desktop-host")]
            bg_tasks: std::sync::OnceLock::new(),
            tray_config_changed: Arc::new(Notify::new()),
            breakdown_cache: context_breakdown::InvariantBreakdownCache::default(),
            exact_token_cache: bistre_protocol::token_count_wire::ExactTokenCountCache::default(),
            #[cfg(any(test, feature = "replay-harness"))]
            replay,
            boot_housekeeping,
        });
        engine.boot_housekeeping.start(
            #[cfg(feature = "desktop-host")]
            dir,
            Arc::downgrade(&engine),
            Arc::clone(&storage),
            Arc::clone(&power),
            boot_http,
        );
        let (vault_state, vault_detail) = engine.vault_state_detail();
        platform::vault_rpc::emit_degraded_vault_state(vault_state, vault_detail, &events_tx);
        engine::engine_queries::reconcile_cold_boot_on_open(&engine);
        record_slow_cold_start("engine_open", started.elapsed().as_millis());
        Ok(engine)
    }

    pub(crate) async fn await_boot_housekeeping(&self) {
        self.boot_housekeeping.wait().await;
    }

    /// Returns the lazily opened `LocalSecretVault`, opening it on first secret access.
    pub(crate) fn vault(&self) -> Arc<LocalSecretVault> {
        let mut state = bistre_protocol::lock_or_recover(&self.vault, "vault_init");
        open_vault_locked(&self.data_dir, &mut state)
    }

    pub(crate) fn is_vault_absent_unopened(&self) -> bool {
        let state = bistre_protocol::lock_or_recover(&self.vault, "vault_init");
        match &*state {
            LazyVault::Opened(_) => false,
            LazyVault::Unopened { pending_key } => {
                !bistre_crypto::vault_file_exists_for_key(&self.data_dir, pending_key.is_some())
            }
        }
    }

    /// Returns `(VaultState, Option<detail>)` without opening or allocating `LocalSecretVault`
    /// when no vault file exists on disk yet.
    pub(crate) fn vault_state_detail(&self) -> (bistre_protocol::VaultState, Option<String>) {
        let vault = {
            let mut state = bistre_protocol::lock_or_recover(&self.vault, "vault_init");
            match &*state {
                LazyVault::Opened(v) => Arc::clone(v),
                LazyVault::Unopened { pending_key } => {
                    let has_pending_key = pending_key.is_some();
                    if !bistre_crypto::vault_file_exists_for_key(&self.data_dir, has_pending_key) {
                        return if cfg!(windows) || has_pending_key {
                            (bistre_protocol::VaultState::Unlocked, None)
                        } else {
                            (
                                bistre_protocol::VaultState::Locked,
                                Some("no_vault_key".to_owned()),
                            )
                        };
                    }
                    open_vault_locked(&self.data_dir, &mut state)
                }
            }
        };
        vault.state_detail()
    }

    /// Returns the lazily initialized `BackgroundTaskManager`.
    #[cfg(feature = "desktop-host")]
    pub fn bg_tasks(&self) -> &Arc<BackgroundTaskManager> {
        self.bg_tasks.get_or_init(|| {
            Arc::new(BackgroundTaskManager::new(
                self.data_dir.clone(),
                Arc::clone(&self.storage),
                self.events_tx.clone(),
            ))
        })
    }

    /// Returns `Some(&BackgroundTaskManager)` only if already initialized.
    #[cfg(feature = "desktop-host")]
    pub(crate) fn bg_tasks_if_init(&self) -> Option<&Arc<BackgroundTaskManager>> {
        self.bg_tasks.get()
    }

    /// Returns the lazily initialized offline local STT manager, syncing the persisted model ID.
    pub(crate) fn local_stt(&self) -> &Arc<media::local_stt::LocalSttManager> {
        self.local_stt.get_or_init(|| {
            let mgr = media::local_stt::LocalSttManager::new(self.data_dir.clone());
            match self.storage.load_settings() {
                Ok(settings) => {
                    let model_id = settings.local_stt_model_id.trim();
                    if !model_id.is_empty()
                        && let Err(err) = mgr.select_model(model_id)
                    {
                        tracing::debug!(%err, model_id, "persisted local STT model ignored");
                    }
                }
                Err(err) => {
                    tracing::warn!(%err, "failed to load settings for local STT model sync");
                }
            }
            Arc::new(mgr)
        })
    }

    /// Returns the shared `PowerCoordinator` so desktop daemons or Android shims can report power transitions.
    pub fn power_coordinator(&self) -> Arc<PowerCoordinator> {
        Arc::clone(&self.power)
    }

    /// Returns a signal notified whenever tray settings or labels change in `kv_meta`.
    pub fn tray_config_changed(&self) -> Arc<Notify> {
        Arc::clone(&self.tray_config_changed)
    }

    /// Broadcasts a daemon-initiated desktop window action (`"open"` or `"quit"`) to attached apps.
    pub fn emit_window_action(&self, action: String, activation_token: Option<String>) {
        emit(
            &self.events_tx,
            EngineEvent::WindowActionRequested {
                action,
                activation_token,
            },
        );
    }

    /// Test helper: broadcasts an event on the engine event bus without persistence.
    #[cfg(feature = "desktop-ipc")]
    #[doc(hidden)]
    pub fn emit_event_for_test(&self, ev: EngineEvent) {
        emit(&self.events_tx, ev);
    }

    /// Test helper: appends an event to the durable log and broadcasts it with its cursor.
    #[cfg(feature = "desktop-ipc")]
    #[doc(hidden)]
    pub fn emit_logged_for_test(&self, thread_id: Option<String>, ev: EngineEvent) {
        emit_logged(&self.storage, &self.events_tx, thread_id, ev);
    }

    /// Test helper: broadcasts an event paired with an explicit persisted cursor.
    #[cfg(feature = "desktop-ipc")]
    #[doc(hidden)]
    pub fn emit_with_cursor_for_test(&self, ev: EngineEvent, persisted_cursor: Option<u64>) {
        events::emit_with_cursor(&self.events_tx, ev, persisted_cursor);
    }

    /// Captures a unified snapshot of live runs, live background tasks, durable active or parked
    /// runs, and enabled scheduled jobs.
    pub fn active_work_summary(&self) -> ActiveWorkSummary {
        let active_runs = self.active_runs.load(Ordering::SeqCst);
        #[cfg(feature = "desktop-host")]
        let live_background_tasks = self.bg_tasks_if_init().map_or(0, |bg| bg.live_task_count());
        #[cfg(not(feature = "desktop-host"))]
        let live_background_tasks = 0;
        let durable = match self.storage.durable_work_counts() {
            Ok(counts) => counts,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "failed to query durable work counts"
                );
                bistre_storage::DurableWorkCounts::default()
            }
        };
        ActiveWorkSummary {
            active_runs,
            durable_runs: durable.active_or_parked_runs,
            live_background_tasks,
            enabled_cron_jobs: durable.enabled_cron_jobs,
        }
    }

    /// Returns the unified count of active runs, live background tasks, parked durable runs,
    /// and enabled scheduled jobs (active-scoped daemon lifecycle check).
    pub fn active_work_count(&self) -> u32 {
        self.active_work_summary().total()
    }

    /// Returns direct access to the canonical `StorageHandle` for daemon/service hooks.
    pub fn storage(&self) -> Arc<StorageHandle> {
        Arc::clone(&self.storage)
    }

    /// Wakes a run waiting in backoff for `thread_id`.
    fn wake_run(&self, thread_id: &str) -> bool {
        self.run_registry.wake(thread_id)
    }

    pub(crate) fn try_acquire_maintenance_read(
        &self,
        detail: &'static str,
    ) -> BistreResult<tokio::sync::OwnedRwLockReadGuard<()>> {
        Arc::clone(&self.maintenance_barrier)
            .try_read_owned()
            .map_err(|_| tool_spill::err_running(detail))
    }

    fn register_run_handles(
        &self,
        thread_id: &str,
        title: &str,
        durable_run: AgentRunRecord,
        stream_node_id: &str,
        wake: &Arc<Notify>,
    ) -> (
        Arc<tokio::sync::watch::Sender<bool>>,
        Arc<AtomicStopSignal>,
        power::PowerRunLease,
    ) {
        let (stop_signal, done_tx) =
            self.run_registry
                .register(thread_id, durable_run.id.clone(), Arc::clone(wake));
        self.finish_register_run_handles(
            thread_id,
            title,
            durable_run,
            stream_node_id,
            stop_signal,
            done_tx,
        )
    }

    fn try_register_run_handles_if_vacant(
        &self,
        thread_id: &str,
        title: &str,
        durable_run: AgentRunRecord,
        stream_node_id: &str,
        wake: &Arc<Notify>,
    ) -> Option<(
        Arc<tokio::sync::watch::Sender<bool>>,
        Arc<AtomicStopSignal>,
        power::PowerRunLease,
    )> {
        let (stop_signal, done_tx) = self.run_registry.try_register_if_vacant(
            thread_id,
            durable_run.id.clone(),
            Arc::clone(wake),
        )?;
        Some(self.finish_register_run_handles(
            thread_id,
            title,
            durable_run,
            stream_node_id,
            stop_signal,
            done_tx,
        ))
    }

    fn finish_register_run_handles(
        &self,
        thread_id: &str,
        title: &str,
        durable_run: AgentRunRecord,
        stream_node_id: &str,
        stop_signal: Arc<AtomicStopSignal>,
        done_tx: Arc<tokio::sync::watch::Sender<bool>>,
    ) -> (
        Arc<tokio::sync::watch::Sender<bool>>,
        Arc<AtomicStopSignal>,
        power::PowerRunLease,
    ) {
        self.active_runs.fetch_add(1, Ordering::SeqCst);
        let power_lease = self.power.acquire_run_lease(format!("Bistre run {title}"));
        let (started_ev, run_ev) = (
            EngineEvent::RunStarted {
                thread_id: thread_id.to_owned(),
                node_id: stream_node_id.to_owned(),
            },
            EngineEvent::RunStateChanged { run: durable_run },
        );
        for ev in [started_ev, run_ev] {
            emit_logged(
                &self.storage,
                &self.events_tx,
                Some(thread_id.to_owned()),
                ev,
            );
        }
        emit(
            &self.events_tx,
            EngineEvent::PowerStatusChanged {
                status: self.power.status(),
            },
        );
        (done_tx, stop_signal, power_lease)
    }

    #[cfg(feature = "desktop-host")]
    pub(crate) async fn stage_verified_update(
        &self,
        expected_version: String,
        allow_reinstall: bool,
    ) -> BistreResult<String> {
        let verified = bistre_protocol::lock_or_recover(&self.verified_update, "verified_update")
            .clone()
            .filter(|m| m.latest_version() == expected_version)
            .ok_or_else(|| err_ota_integrity("ota_manifest_unverified"))?;
        let events_tx = self.events_tx.clone();
        let version = verified.latest_version().to_owned();
        let ota_http = self.ota_http_client()?;
        ota::stage_update_artifact_with_progress(
            &ota_http,
            &self.data_dir,
            &verified,
            CORE_VERSION,
            self.active_runs.load(Ordering::Relaxed),
            allow_reinstall,
            move |p| {
                emit(
                    &events_tx,
                    EngineEvent::UpdateDownloadProgress {
                        version: version.clone(),
                        downloaded_bytes: p.downloaded_bytes,
                        total_bytes: p.total_bytes,
                        phase: p.phase.to_owned(),
                    },
                );
            },
        )
        .await
    }
}
