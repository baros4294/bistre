//! Pure Rust domain engine for Bistre (ADR-0003).
//!
//! Invariants:
//! - Zero dependency on Flutter, `flutter_rust_bridge`, GUI toolkits, or OS tray crates.
//! - Unifies Embedded (Android) and Local Daemon (Desktop IPC) behind `EngineClient`.
//! - Stores API keys strictly in node-local `SecretVault` (Windows DPAPI / OS vault), never plaintext SQLite.
//! - Streams real responses over pure `rustls` + `reqwest 0.13` across Big 3 + Custom dialects (Spec 02).

pub(crate) mod agent;
pub(crate) mod catalog;
pub(crate) mod context;
pub(crate) mod daemon;
pub(crate) mod engine;
pub mod mcp;
pub(crate) mod media;
pub(crate) mod ota;
pub(crate) mod platform;
pub(crate) mod providers;
pub(crate) mod sync;
#[cfg(test)]
mod tests;
pub(crate) mod tools;

pub use agent::agent_tools::ToolPermission;
pub use agent::bg_tasks::BackgroundTaskManager;
pub use agent::reactive_wakeup::dispatch_task_control;
pub use agent::{cron, goal, hooks, shell_exec};
pub use catalog::utility;
pub use context::replay_policy;
pub use daemon::{daemon_launch, daemon_serve, ipc_client, power};
pub use media::{attachments, remote_cleanup};
#[doc(hidden)]
pub use ota::release_cli::run_ota_manifest_cli;
pub use platform::{desktop_helpers, net, process_util, vault_key};
pub use providers::{credentials, privacy_policy};
pub use tools::{
    ToolExecutionOutput, classify_tool_risk, secret_paths, skill_archive, skills, tool_glob,
    tool_grep, tool_read_with_media,
};

pub(crate) use agent::{
    agent_approvals, agent_context, agent_tools, approval, bg_tasks, delegate, reactive_wakeup,
    subagents, tool_batch,
};
pub(crate) use catalog::{
    projects, registry, registry_parse, settings_bundle, utility_chat, utility_tools,
};
pub(crate) use context::{
    compaction, compaction_salience, context_breakdown, context_exclusion, context_prune,
    continuation, grounding, harness_prompt, history_limit, history_recall, long_decode,
    reasoning_details, tokenizer, tps_metrics, turn_context, wire_history, wire_history_gemini,
};
pub(crate) use daemon::{ipc_pool, ipc_relaunch, off_worker};
pub(crate) use engine::{
    chat_extras, durability, engine_client, engine_grounding, engine_rpc, engine_runs, events,
    run_commit, wallet,
};
pub(crate) use mcp::{mcp_era, mcp_listen, mcp_refresh, mcp_registry, mcp_stdio, mcp_tasks};
pub(crate) use media::{
    attachment_upload, chat_files, live_voice, media_fallback, media_gen, media_jobs, media_pick,
    media_wire, mime_sniff, office_text, voice,
};
pub(crate) use ota::{ota_install, ota_manifest};
pub(crate) use platform::{
    data_wipe, diag_log, forensic_cleanup, http_clients, ssrf, storage_files,
};
pub(crate) use providers::{
    capability_cache, custom_headers, effort_levels, error_policy, finish, provider_backoff,
    provider_prefs, raw_exchange, request_body, sse, wire_parse, wire_stream, wire_stream_gemini,
};

/// Compiles a static regex inside a `LazyLock` initializer, warning once on error instead of panicking.
macro_rules! compile_static_regex {
    ($pat:expr, $context:expr) => {
        match ::regex::Regex::new($pat) {
            Ok(re) => Some(re),
            Err(err) => {
                ::tracing::warn!(%err, context = $context, "static regex failed to compile");
                None
            }
        }
    };
}
pub(crate) use compile_static_regex;
#[cfg(test)]
pub(crate) use tests::{egress_tests, test_support, wallet_flow_tests};
pub(crate) use tools::{
    assistant_tools, computer_use, fs_tools, paid_tools, shell_progress, skill_install,
    tool_call_ids, tool_spill, web_search, web_search_parse, web_tools,
};

pub use bistre_crypto::VaultKey;
pub use bistre_protocol::BootSnapshot;
use bistre_protocol::lock_or_recover;
#[doc(hidden)]
pub use context::compaction::{
    TurnToolCompactionPolicy, compact_tool_outputs_for_turn, compact_tool_outputs_with_policy,
    project_effective_history,
};
#[doc(hidden)]
pub use context::grounding::extract_markdown_link_sources;
#[doc(hidden)]
pub use context::tokenizer::count_tokens as bench_count_tokens;
pub use context::tokenizer::is_initialized as tokenizer_is_initialized;
pub use context_breakdown::ContextBreakdown;
pub use engine::engine_queries::{
    CheckpointMetadata, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry,
};
pub use engine::run_machine;
pub use engine_client::EngineClient;
pub use engine_grounding::NodeGrounding;
pub use engine_rpc::dispatch_engine_rpc;
use engine_runs::{execute_durable_stream_loop, utc_day_start_unix_ms};
pub use platform::diag_log::{
    format_redacted_panic_text, install_redacted_panic_hook, record_rss_sample,
    record_slow_cold_start, record_slow_query,
};
#[doc(hidden)]
pub use providers::{sse::SseFramer, wire_stream::StreamState};

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::events::{emit, emit_logged};
use bistre_crypto::LocalSecretVault;
use bistre_protocol::{
    AgentRunRecord, AppHealthSnapshot, AppSettings, AssistantPatch, AssistantRecord,
    AttachmentInput, BistreError, BistreResult, CronJobRecord, CursorEventRecord, DiagnosticKey,
    DraftRecord, EngineEvent, GenerationParams, MemoryEntryRecord, ModelCatalogInfo, MoneyMicros,
    NodeRecord, NodeRole, PowerGuardStatus, ProjectRecord, ProviderDialect, ProviderModelInfo,
    ProviderPatch, ProviderProfile, ReasoningEffort, RunStepKind, RunStepRecord, SearchHit,
    SearchNodesFilter, SteeringMessage, StorageFileEntry, StorageStats, StreamChunk,
    SystemPowerEvent, ThreadMode, ThreadPatch, ThreadSummary, ToolRiskTier, UpdateCheckResult,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use credentials::KeyRing;
use power::{NoopPowerGuardBackend, PowerCoordinator, PowerGuardBackend, PowerLeasePolicy};
use tokio::sync::{Notify, broadcast};
use uuid::Uuid;
use zeroize::Zeroizing;

/// Crate semver exposed in health diagnostics.
pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Longest a new run waits for the previous run in the same chat to stop.
pub(crate) const PREVIOUS_RUN_STOP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

const EVENT_BUS_CAPACITY: usize = 256;

/// Boxed future type for object-safe async `EngineClient` implementations.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// In-process pure-Rust engine backed by `StorageHandle`, `LocalSecretVault`, `PowerCoordinator`, and pure `rustls` HTTP.
pub struct InProcessEngine {
    data_dir: PathBuf,
    storage: Arc<StorageHandle>,
    vault: Arc<LocalSecretVault>,
    http: http_clients::SwappableHttpPool,
    /// Update feeds and artifacts (`http_clients::ota_client`); never carries credentials.
    ota_http: http_clients::SwappableHttpPool,
    /// Hardened transport for every model-directed fetch (never the provider client).
    web: ssrf::PublicWebTransport,
    /// Loopback-or-public MCP HTTP transport (redirects refused, per-call timeout).
    mcp_http: mcp::McpHttpTransport,
    /// Live single-flight pricing registry (no hardcoded model rates).
    pricing: Arc<registry::PricingRegistry>,
    /// Per-`(provider_id, model_id)` runtime set of models that rejected reasoning fields with 400.
    reasoning_unsupported: Arc<Mutex<std::collections::HashSet<(String, String)>>>,
    /// Per-thread backoff wakers (`Retry now` and cancel wake a waiting run instantly).
    wakers: Arc<Mutex<HashMap<String, Arc<Notify>>>>,
    /// One backoff per provider shared by every run.
    provider_backoff: Arc<provider_backoff::ProviderBackoff>,
    /// Run-scoped stale-read guard for workspace edits.
    read_ledger: Arc<tools::ReadLedger>,
    /// Single tool dispatch gate (one-use permits, synchronous revocation).
    broker: Arc<approval::ToolApprovalBroker>,
    /// Live tool-approval waiters keyed by `call_id`.
    pending_approvals: agent_tools::PendingApprovalMap,
    /// Thread-scoped auto-approved tool names granted via `ApproveForThread`.
    thread_auto_approvals: agent_tools::ThreadAutoApprovals,
    unpriced_allowed: engine_runs::UnpricedAllowances,
    power: Arc<PowerCoordinator>,
    events_tx: broadcast::Sender<EngineEvent>,
    active_runs: Arc<AtomicU32>,
    /// Set once a desktop installer took over; the daemon then exits as the app leaves.
    update_handed_over: Arc<AtomicBool>,
    cancellations: Arc<Mutex<HashMap<String, Arc<AtomicBool>>>>,
    /// Per-chat completion signal of the latest run; a new run waits on it.
    run_done: Arc<Mutex<HashMap<String, tokio::sync::watch::Receiver<bool>>>>,
    /// The last signature-verified OTA manifest; `stage_update` acts only on this, never on
    /// fields round-tripped through the UI.
    verified_update: Arc<Mutex<Option<ota::VerifiedManifest>>>,
    /// Every spawned run; shutdown cancels and drains them before closing storage.
    run_tasks: Arc<Mutex<tokio::task::JoinSet<()>>>,
    /// Release key override (tests only); unset uses `ota::OFFICIAL_RELEASE_PUBKEY_B64`.
    ota_release_key: std::sync::OnceLock<String>,
    /// Package kind override (tests only, so a check reads the same asset on every host);
    /// unset uses `OtaTarget::current`.
    ota_target: std::sync::OnceLock<Option<ota_manifest::OtaTarget>>,
    /// Active bidirectional Live Voice WebSocket sessions.
    live_voice: Arc<voice::LiveVoiceManager>,
    /// Native host-bridge coordinator and ephemeral screenshot buffer (`computer_use`).
    host_actions: Arc<computer_use::HostActionBroker>,
    /// Event-driven background shell and async subagent task coordinator.
    bg_tasks: Arc<BackgroundTaskManager>,
    /// Per-child stop token registry for resumable dual-actor subagents.
    subagent_registry: agent::subagent::SubagentRuntimeRegistry,
    /// Adaptive host-RAM scheduler and build/test semaphore for worker subagents.
    subagent_scheduler: agent::subagent::AdaptiveScheduler,
    /// Parent-scoped negative-cache registry for workspace environment probes.
    workspace_env: agent::subagent::WorkspaceEnvRegistry,
    /// Signaled whenever `settings.ui_prefs` or `settings.tray_labels` changes in `kv_meta`.
    tray_config_changed: Arc<Notify>,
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
        Self::open_with_http(data_dir, power_backend, vault_key, None, false)
    }

    /// Opens the engine over a test provider client (`http_clients::provider_client_resolving`).
    #[cfg(test)]
    pub(crate) fn open_for_test(
        data_dir: impl AsRef<Path>,
        http: reqwest::Client,
    ) -> BistreResult<Arc<Self>> {
        let engine = Self::open_with_http(
            data_dir,
            Arc::new(NoopPowerGuardBackend),
            Some(VaultKey::generate()?),
            Some(http),
            true,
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
        preseeded_http: Option<reqwest::Client>,
        fast_test_sync: bool,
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
        let vault = Arc::new(LocalSecretVault::open(&dir, vault_key)?);
        let power = PowerCoordinator::new(power_backend);
        let web = ssrf::PublicWebTransport::new();
        let pricing = engine::engine_queries::run_boot_housekeeping(
            &dir,
            &storage,
            &vault,
            &power,
            &web,
            preseeded_http.as_ref(),
        )?;
        let (events_tx, _) = broadcast::channel(EVENT_BUS_CAPACITY);
        engine::engine_queries::recover_interrupted_on_boot(&storage, &events_tx);
        let bg_tasks = Arc::new(BackgroundTaskManager::new(
            dir.clone(),
            Arc::clone(&storage),
            events_tx.clone(),
        ));
        let http_pool = engine::engine_queries::init_http_lock(preseeded_http);
        let ota_pool =
            http_clients::SwappableHttpPool::with_optional_client(None, http_clients::ota_client);
        let mcp_http = mcp::McpHttpTransport::with_public(web.clone());
        record_slow_cold_start("engine_open", started.elapsed().as_millis());
        Ok(Arc::new(Self {
            data_dir: dir,
            storage,
            vault,
            http: http_pool,
            ota_http: ota_pool,
            web,
            mcp_http,
            pricing,
            reasoning_unsupported: Arc::new(Mutex::new(std::collections::HashSet::new())),
            wakers: Arc::new(Mutex::new(HashMap::new())),
            provider_backoff: Arc::new(provider_backoff::ProviderBackoff::default()),
            read_ledger: Arc::new(tools::ReadLedger::default()),
            broker: Arc::new(approval::ToolApprovalBroker::new()),
            pending_approvals: Arc::new(Mutex::new(HashMap::new())),
            thread_auto_approvals: Arc::new(Mutex::new(agent_tools::ApprovalMemory::default())),
            unpriced_allowed: Arc::new(Mutex::new(std::collections::HashSet::new())),
            power,
            events_tx,
            active_runs: Arc::new(AtomicU32::new(0)),
            update_handed_over: Arc::new(AtomicBool::new(false)),
            cancellations: Arc::new(Mutex::new(HashMap::new())),
            run_done: Arc::new(Mutex::new(HashMap::new())),
            verified_update: Arc::new(Mutex::new(None)),
            run_tasks: Arc::new(Mutex::new(tokio::task::JoinSet::new())),
            ota_release_key: std::sync::OnceLock::new(),
            ota_target: std::sync::OnceLock::new(),
            live_voice: Arc::new(voice::LiveVoiceManager::new()),
            host_actions: Arc::new(computer_use::HostActionBroker::new()),
            bg_tasks,
            subagent_registry: agent::subagent::SubagentRuntimeRegistry::default(),
            subagent_scheduler: agent::subagent::AdaptiveScheduler::new(data_dir.as_ref()),
            workspace_env: agent::subagent::WorkspaceEnvRegistry::default(),
            tray_config_changed: Arc::new(Notify::new()),
        }))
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

    /// Returns the number of active runs plus enabled scheduled jobs (active-scoped daemon lifecycle check).
    pub fn active_work_count(&self) -> u32 {
        let running = self.active_runs.load(Ordering::SeqCst);
        let enabled_crons = match self.storage.count_enabled_cron_jobs() {
            Ok(n) => n,
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "failed to count enabled cron jobs");
                0
            }
        };
        running.saturating_add(enabled_crons)
    }

    /// Returns direct access to the canonical `StorageHandle` for daemon/service hooks.
    pub fn storage(&self) -> Arc<StorageHandle> {
        Arc::clone(&self.storage)
    }

    /// Wakes a run waiting in backoff for `thread_id`.
    fn wake_run(&self, thread_id: &str) -> bool {
        lock_or_recover(&self.wakers, "wakers")
            .get(thread_id)
            .cloned()
            .is_some_and(|wake| {
                wake.notify_one();
                true
            })
    }

    pub(crate) fn vault_key(provider_id: &str) -> String {
        format!("provider_api_key:{provider_id}")
    }

    fn load_mcp_bearer(&self, server_id: &str) -> Option<String> {
        let raw = match self.vault.get(&mcp::bearer_vault_key(server_id)) {
            Ok(v) => v,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    server_id,
                    "mcp bearer lookup failed"
                );
                return None;
            }
        };
        let bytes = raw?;
        let Ok(s) = String::from_utf8(bytes.to_vec()) else {
            return None;
        };
        (!s.trim().is_empty()).then_some(s)
    }

    /// Loads every stored key for a provider (one vault entry, newline separated).
    fn load_key_ring(&self, provider_id: &str) -> BistreResult<KeyRing> {
        let raw = self.vault.get(&Self::vault_key(provider_id))?;
        match raw {
            Some(bytes) => {
                let s = Zeroizing::new(
                    String::from_utf8(bytes.to_vec())
                        .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?,
                );
                Ok(KeyRing::from_vault_text(&s))
            }
            None => Ok(KeyRing::default()),
        }
    }

    fn hydrate_provider(&self, mut profile: ProviderProfile) -> ProviderProfile {
        let has_key = match self.vault.contains(&Self::vault_key(&profile.id)) {
            Ok(v) => v,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    provider_id = %profile.id,
                    "vault contains lookup failed"
                );
                false
            }
        };
        profile.has_api_key = has_key;
        if !has_key {
            profile.key_hint.clear();
        }
        profile
    }

    fn enforce_wallet_shield(
        &self,
        settings: &AppSettings,
        provider: &ProviderProfile,
    ) -> BistreResult<()> {
        if net::is_loopback_url(&provider.base_url) {
            return Ok(());
        }
        let Some(ceiling) = settings.wallet_daily_ceiling_micros else {
            // Explicit Unlimited mode (`None`) imposes no daily cap.
            return Ok(());
        };
        let spent_today = self
            .storage
            .sum_wallet_spend_since_micros(utc_day_start_unix_ms())?;
        if spent_today >= ceiling {
            return Err(BistreError::new(DiagnosticKey::WalletCeilingExceeded));
        }
        Ok(())
    }

    fn resolve_execution_target(
        &self,
        settings: &AppSettings,
        thread: &ThreadSummary,
        assistant: Option<&AssistantRecord>,
    ) -> BistreResult<(ProviderProfile, KeyRing, String, GenerationParams)> {
        fn non_empty(s: &str) -> Option<&str> {
            let t = s.trim();
            (!t.is_empty()).then_some(t)
        }
        let profiles: Vec<ProviderProfile> = self
            .storage
            .list_providers()?
            .into_iter()
            .map(|p| self.hydrate_provider(p))
            .collect();

        let default_models = provider_prefs::load_default_models(&self.storage);
        // A provider pinned by the chat or its assistant is used or the request fails:
        // falling back could send the chat to another, possibly paid, vendor.
        let pinned_provider_id = thread
            .provider_id_override
            .as_deref()
            .and_then(non_empty)
            .or_else(|| assistant.and_then(|a| non_empty(&a.default_provider_id)));
        if let Some(pid) = pinned_provider_id {
            let usable = profiles
                .iter()
                .find(|p| p.id == pid && p.is_enabled && (!p.requires_api_key() || p.has_api_key));
            if usable.is_none() {
                return Err(BistreError::new(DiagnosticKey::ProviderPinnedUnavailable));
            }
        }
        // Settings > Default models is the default for a chat that
        // names no provider or model itself; the picker's last pick only fills in when it is
        // unset (the picker sets the open chat's own model).
        let requested_provider_id = pinned_provider_id
            .or_else(|| non_empty(&default_models.global_provider_id))
            .or_else(|| non_empty(&settings.active_provider_id));

        let preferred = requested_provider_id.and_then(|pid| {
            profiles
                .iter()
                .find(|p| p.id == pid && p.is_enabled)
                .cloned()
        });

        let selected = preferred
            .or_else(|| {
                profiles
                    .iter()
                    .find(|p| p.is_enabled && (!p.requires_api_key() || p.has_api_key))
                    .cloned()
            })
            .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderNotConfigured))?;

        let api_key = self.load_key_ring(&selected.id)?;
        if selected.requires_api_key() && api_key.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
        }

        let matches_selected = |prov: &str| prov.is_empty() || prov == selected.id;
        let model = thread
            .model_id_override
            .as_deref()
            .and_then(non_empty)
            .or_else(|| assistant.and_then(|a| non_empty(&a.default_model_id)))
            .or_else(|| {
                matches_selected(&default_models.global_provider_id)
                    .then(|| non_empty(&default_models.global_model_id))
                    .flatten()
            })
            .or_else(|| {
                matches_selected(&settings.active_provider_id)
                    .then(|| non_empty(&settings.active_model_id))
                    .flatten()
            })
            .unwrap_or(selected.default_model.trim())
            .to_owned();

        if model.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
        }

        let prov_adv = provider_prefs::load_provider_advanced(&self.storage, &selected.id);
        let wired_dialect = prov_adv.speaking(&selected).dialect;
        let scope = registry::CatalogScope::of(&selected);
        let reasoning_effort = self.resolve_reasoning_effort(
            &scope,
            &selected.id,
            &model,
            &settings.reasoning_effort,
            &prov_adv.default_thinking_effort,
        );
        let gen_params = GenerationParams {
            temperature_milli: thread
                .temperature_milli
                .or_else(|| assistant.and_then(|a| a.temperature_milli)),
            max_output_tokens: thread
                .max_output_tokens
                .or_else(|| assistant.and_then(|a| a.max_output_tokens))
                .or_else(|| prov_adv.max_output_tokens(&model))
                .or_else(|| self.anthropic_output_limit(&scope, wired_dialect, &model)),
            top_p_milli: thread
                .top_p_milli
                .or_else(|| assistant.and_then(|a| a.top_p_milli)),
            reasoning_effort,
        };

        Ok((selected, api_key, model, gen_params))
    }

    /// Resolves the request's thinking effort: explicit global/composer choice wins over the
    /// provider's default effort without catalog clamping. Under `Adaptive`, models known not
    /// to support reasoning are suppressed to `Off`.
    fn resolve_reasoning_effort(
        &self,
        scope: &registry::CatalogScope,
        provider_id: &str,
        model: &str,
        global_effort: &str,
        provider_default: &ReasoningEffort,
    ) -> ReasoningEffort {
        let rates = self.pricing.snapshot().lookup(scope, model);
        let catalog_says_no = rates.and_then(|r| r.reasoning) == Some(false);
        let runtime_says_no = lock_or_recover(&self.reasoning_unsupported, "reasoning_unsupported")
            .contains(&(provider_id.to_owned(), model.to_owned()));
        let wanted = match ReasoningEffort::parse(global_effort) {
            ReasoningEffort::Adaptive => provider_default.clone(),
            explicit => explicit,
        };
        if matches!(wanted, ReasoningEffort::Adaptive) && (catalog_says_no || runtime_says_no) {
            return ReasoningEffort::Off;
        }
        wanted
    }

    /// Anthropic requires `max_tokens`; it is the model's own limit from the registry,
    /// never a fixed number (the request body keeps a fallback when the model is unknown).
    fn anthropic_output_limit(
        &self,
        scope: &registry::CatalogScope,
        dialect: ProviderDialect,
        model: &str,
    ) -> Option<u32> {
        (dialect == ProviderDialect::Anthropic)
            .then(|| {
                self.pricing
                    .snapshot()
                    .lookup(scope, model)
                    .and_then(|r| r.max_output_tokens)
            })
            .flatten()
    }

    /// Cancels a run still going in `thread_id` and waits, at most
    /// [`PREVIOUS_RUN_STOP_TIMEOUT`], until it has finished and committed, so a new run (send,
    /// edit, regenerate) never overlaps it or commits after it.
    pub(crate) async fn stop_previous_run(&self, thread_id: &str) {
        let done = lock_or_recover(&self.run_done, "run_done")
            .get(thread_id)
            .cloned();
        let Some(mut done) = done else { return };
        if *done.borrow() {
            return;
        }
        self.bg_tasks.kill_thread_tasks(thread_id);
        if let Some(flag) = lock_or_recover(&self.cancellations, "cancellations").get(thread_id) {
            providers::trigger_cancel(flag);
        }
        self.wake_run(thread_id);
        // Finished, or its task is gone (the sender dropped): either way it is over.
        if tokio::time::timeout(PREVIOUS_RUN_STOP_TIMEOUT, done.wait_for(|d| *d))
            .await
            .is_err()
        {
            tracing::warn!(
                thread_id,
                "previous run did not stop in time; starting the new run anyway"
            );
        }
    }

    fn register_run_handles(
        &self,
        thread_id: &str,
        title: &str,
        durable_run: AgentRunRecord,
        stream_node_id: &str,
    ) -> (
        tokio::sync::watch::Sender<bool>,
        Arc<AtomicBool>,
        Arc<Notify>,
        power::PowerRunLease,
    ) {
        let (done_tx, done_rx) = tokio::sync::watch::channel(false);
        lock_or_recover(&self.run_done, "run_done").insert(thread_id.to_owned(), done_rx);
        let cancel_flag = Arc::new(AtomicBool::new(false));
        if let Some(prev) = lock_or_recover(&self.cancellations, "cancellations")
            .insert(thread_id.to_owned(), Arc::clone(&cancel_flag))
        {
            providers::trigger_cancel(&prev);
        }
        let wake = Arc::new(Notify::new());
        if let Some(prev_wake) =
            lock_or_recover(&self.wakers, "wakers").insert(thread_id.to_owned(), Arc::clone(&wake))
        {
            prev_wake.notify_one();
        }
        self.active_runs.fetch_add(1, Ordering::SeqCst);
        let power_lease = self.power.acquire_run_lease(format!("Bistre run {title}"));
        let started_ev = EngineEvent::RunStarted {
            thread_id: thread_id.to_owned(),
            node_id: stream_node_id.to_owned(),
        };
        emit_logged(
            &self.storage,
            &self.events_tx,
            Some(thread_id.to_owned()),
            started_ev,
        );
        let run_ev = EngineEvent::RunStateChanged { run: durable_run };
        emit_logged(
            &self.storage,
            &self.events_tx,
            Some(thread_id.to_owned()),
            run_ev,
        );
        emit(
            &self.events_tx,
            EngineEvent::PowerStatusChanged {
                status: self.power.status(),
            },
        );
        (done_tx, cancel_flag, wake, power_lease)
    }

    fn spawn_prepared_stream(
        &self,
        turn: engine::engine_queries::PreparedTurn,
        parent_user_node_id: String,
        origin: agent::RunApprovalPolicy,
        continuation_seed: Option<continuation::ContinuationSeed>,
    ) -> BistreResult<String> {
        let durable_run = self.storage.create_agent_run(CreateAgentRunParams {
            thread_id: turn.thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(parent_user_node_id.clone()),
            mode: turn.thread.mode,
            max_steps: engine_runs::UNLIMITED_RUN_STEPS,
            unattended_policy: origin.policy,
            worktree_path: origin.sandbox.map(|p| p.display().to_string()),
        })?;
        self.spawn_durable_run_worker(turn, durable_run, parent_user_node_id, continuation_seed)
    }

    fn spawn_durable_run_worker(
        &self,
        turn: engine::engine_queries::PreparedTurn,
        durable_run: AgentRunRecord,
        parent_user_node_id: String,
        continuation_seed: Option<continuation::ContinuationSeed>,
    ) -> BistreResult<String> {
        let engine::engine_queries::PreparedTurn {
            thread,
            provider,
            api_key,
            model,
            system_prompt,
            gen_params,
            stateless_default,
        } = turn;
        let pending_id = Uuid::now_v7().to_string();
        let run_id = durable_run.id.clone();
        let max_steps = durable_run.max_steps;
        let (done_tx, cancel_flag, wake, power_lease) =
            self.register_run_handles(&thread.id, &thread.title, durable_run, &pending_id);

        let services = self.stream_services(&wake)?;
        let (storage, power, wakers) = (
            Arc::clone(&self.storage),
            Arc::clone(&self.power),
            Arc::clone(&self.wakers),
        );
        let (events_tx, active_runs, cancellations) = (
            self.events_tx.clone(),
            Arc::clone(&self.active_runs),
            Arc::clone(&self.cancellations),
        );
        let (thread_id, stream_node_id) = (thread.id, pending_id.clone());

        let mut tasks = lock_or_recover(&self.run_tasks, "run_tasks");
        // Reap finished runs so the set stays bounded by the number of live runs.
        while tasks.try_join_next().is_some() {}
        tasks.spawn(async move {
            let lease_guard = power_lease;
            let final_node_id = Box::pin(execute_durable_stream_loop(
                &storage,
                &services,
                &events_tx,
                &cancel_flag,
                &thread_id,
                &run_id,
                parent_user_node_id,
                stream_node_id,
                &provider,
                &api_key,
                &model,
                &system_prompt,
                gen_params,
                stateless_default,
                max_steps,
                continuation_seed,
            ))
            .await;
            lock_or_recover(&services.thread_auto_approvals, "approval_memory").end_run(&run_id);
            lock_or_recover(&services.unpriced_allowed, "unpriced_allowed").remove(&thread_id);
            services.host_actions.clear_run(&run_id);
            remove_if_same_arc(&cancellations, "cancellations", &thread_id, &cancel_flag);
            remove_if_same_arc(&wakers, "wakers", &thread_id, &wake);
            active_runs.fetch_sub(1, Ordering::SeqCst);
            drop(lease_guard);
            emit(
                &events_tx,
                EngineEvent::PowerStatusChanged {
                    status: power.status(),
                },
            );
            let fin = EngineEvent::RunFinished {
                thread_id: thread_id.clone(),
                node_id: final_node_id.0,
                cancelled: final_node_id.1,
            };
            emit_logged(&storage, &events_tx, Some(thread_id), fin);
            // Signal completion only after all cleanup and RunFinished are committed.
            done_tx.send_replace(true);
        });

        Ok(pending_id)
    }

    pub(crate) fn resume_auto_resumed_run(&self, run_id: &str, thread_id: &str) {
        if lock_or_recover(&self.cancellations, "cancellations").contains_key(thread_id) {
            return;
        }
        if tokio::runtime::Handle::try_current().is_err() {
            self.fail_unspawnable_auto_resume(
                run_id,
                thread_id,
                &BistreError::new(DiagnosticKey::RunInterrupted),
            );
            return;
        }
        let prepared =
            (|| -> BistreResult<(engine::engine_queries::PreparedTurn, AgentRunRecord, String)> {
                let durable_run = self
                    .storage
                    .get_agent_run(run_id)?
                    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
                let turn = self.prepare_thread_turn(thread_id)?;
                let parent_node_id = match durable_run.root_node_id.clone() {
                    Some(id) => id,
                    None => self
                        .storage
                        .list_nodes(thread_id)?
                        .last()
                        .map(|n| n.id.clone())
                        .ok_or_else(|| {
                            BistreError::with_detail(
                                DiagnosticKey::StorageNotFound,
                                "missing_root_node_for_auto_resume",
                            )
                        })?,
                };
                Ok((turn, durable_run, parent_node_id))
            })();
        match prepared {
            Ok((turn, durable_run, parent_node_id)) => {
                if let Err(err) =
                    self.spawn_durable_run_worker(turn, durable_run, parent_node_id, None)
                {
                    self.fail_unspawnable_auto_resume(run_id, thread_id, &err);
                }
            }
            Err(err) => {
                let storage = Arc::clone(&self.storage);
                let events_tx = self.events_tx.clone();
                let rid = run_id.to_owned();
                let tid = thread_id.to_owned();
                let mut tasks = lock_or_recover(&self.run_tasks, "run_tasks");
                while tasks.try_join_next().is_some() {}
                tasks.spawn(async move {
                    if let Err(tx_err) = run_machine::transitions::transition_agent_run_and_emit(
                        &storage,
                        &events_tx,
                        Some(tid),
                        &rid,
                        AgentRunUpdate {
                            status: Some(bistre_protocol::RunStatus::Failed),
                            error_key: Some(Some(err.key.as_key().to_owned())),
                            ..AgentRunUpdate::default()
                        },
                        true,
                    ) {
                        tracing::warn!(
                            run_id = %rid,
                            key = tx_err.key.as_key(),
                            "failed to transition unspawnable auto-resumed run to Failed"
                        );
                    }
                });
            }
        }
    }

    fn fail_unspawnable_auto_resume(&self, run_id: &str, thread_id: &str, err: &BistreError) {
        if let Err(tx_err) = run_machine::transitions::transition_agent_run_and_emit(
            &self.storage,
            &self.events_tx,
            Some(thread_id.to_owned()),
            run_id,
            AgentRunUpdate {
                status: Some(bistre_protocol::RunStatus::Failed),
                error_key: Some(Some(err.key.as_key().to_owned())),
                ..AgentRunUpdate::default()
            },
            true,
        ) {
            tracing::warn!(
                run_id,
                key = tx_err.key.as_key(),
                "failed to transition unspawnable auto-resumed run to Failed"
            );
        }
    }

    pub(crate) fn stage_verified_update(
        &self,
        expected_version: String,
        allow_reinstall: bool,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let verified = lock_or_recover(&self.verified_update, "verified_update")
                .clone()
                .filter(|m| m.latest_version() == expected_version)
                .ok_or_else(|| {
                    BistreError::with_detail(
                        DiagnosticKey::OtaIntegrityFailed,
                        "ota_manifest_unverified",
                    )
                })?;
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
        })
    }
}

fn remove_if_same_arc<T>(
    map: &Mutex<HashMap<String, Arc<T>>>,
    label: &'static str,
    key: &str,
    expected: &Arc<T>,
) {
    let mut guard = lock_or_recover(map, label);
    if guard.get(key).is_some_and(|cur| Arc::ptr_eq(cur, expected)) {
        guard.remove(key);
    }
}
