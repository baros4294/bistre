//! Lightweight backend query methods on [`InProcessEngine`]:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - `A-076` lightweight thread projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//!
//! Exposed on `InProcessEngine` without breaking existing `EngineClient` / IPC wire signatures
//! ahead of `2E-Finalizer-Build`.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Instant;

use bistre_protocol::{
    AppSettings, AssistantRecord, BackgroundTaskRecord, BistreError, BistreResult, BootSnapshot,
    DiagnosticKey, GenerationParams, NodeRecord, ProviderProfile, SearchHit, SearchNodesFilter,
    ThreadSummary,
};
use bistre_storage::StorageHandle;
pub use bistre_storage::{CheckpointMetadata, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry};
use tokio::sync::Notify;

use crate::credentials::KeyRing;
use crate::engine::engine_impl::MAX_REPLY_GUIDANCE_CHARS;
use crate::engine_runs::StreamServices;
use crate::off_worker::{blocking, off_worker};
use crate::power::{PowerCoordinator, PowerLeasePolicy};
use crate::{
    BoxFuture, CORE_VERSION, InProcessEngine, diag_log, http_clients, media_jobs, ota_install,
    providers, registry, ssrf, turn_context,
};

pub(crate) fn find_assistant(
    storage: &StorageHandle,
    assistant_id: &str,
) -> BistreResult<Option<AssistantRecord>> {
    Ok(storage
        .list_assistants()?
        .into_iter()
        .find(|a| a.id == assistant_id))
}

pub(crate) fn get_thread_and_assistant(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<(ThreadSummary, Option<AssistantRecord>)> {
    let thread = storage
        .get_thread(thread_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    Ok((
        thread.clone(),
        find_assistant(storage, &thread.assistant_id)?,
    ))
}
/// power policy hydration, finished OTA cleanup, startup drain of `pending_remote_deletions`,
/// and conditional pricing sync).
pub(crate) fn run_boot_housekeeping(
    dir: &Path,
    storage: &Arc<StorageHandle>,
    vault: &Arc<bistre_crypto::LocalSecretVault>,
    power: &PowerCoordinator,
    web: &ssrf::PublicWebTransport,
    preseeded_http: Option<&reqwest::Client>,
) -> BistreResult<Arc<registry::PricingRegistry>> {
    storage.release_all_wallet_reservations()?;
    if let Err(err) = media_jobs::book_cut_off(storage, turn_context::utc_now_unix_ms()) {
        tracing::warn!(key = err.key.as_key(), "cut-off video jobs not booked");
    }
    let settings = match storage.load_settings() {
        Ok(settings) => Some(settings),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable at engine start"
            );
            None
        }
    };
    if let Some(settings) = &settings {
        power.update_policy(PowerLeasePolicy {
            keep_awake_while_running: settings.keep_awake_while_running,
            windows_keep_awake_on_battery: settings.windows_keep_awake_on_battery,
        });
    }
    if let Err(err) = ota_install::clear_finished_updates(dir, CORE_VERSION) {
        tracing::warn!(
            key = err.key.as_key(),
            detail = err.detail_code.as_deref().unwrap_or(""),
            "finished update files not cleared"
        );
    }
    crate::remote_cleanup::spawn_startup_drain(
        Arc::clone(storage),
        Arc::clone(vault),
        preseeded_http.cloned(),
    );
    let pricing = Arc::new(registry::PricingRegistry::with_cache(
        dir.join("pricing_cache.json"),
    ));
    let has_provider = storage
        .list_providers()
        .is_ok_and(|list| list.iter().any(|p| p.has_api_key));
    if has_provider && settings.as_ref().is_some_and(|s| s.pricing_auto_refresh) {
        pricing.ensure_fresh(web);
    }
    Ok(pricing)
}

/// Initializes the lazily populated provider HTTP client pool, pre-seeding a test client if given.
pub(crate) fn init_http_lock(
    preseeded: Option<reqwest::Client>,
) -> http_clients::SwappableHttpPool {
    http_clients::SwappableHttpPool::with_optional_client(preseeded, providers::build_http_client)
}

/// Runs interrupted-run recovery during engine open, logging any non-fatal failure,
/// and forwards deferred storage integrity faults onto the engine event bus.
pub(crate) fn recover_interrupted_on_boot(
    storage: &StorageHandle,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
) {
    let fault_tx = events_tx.clone();
    storage.set_integrity_fault_listener(Arc::new(move |err| {
        crate::engine::events::emit(
            &fault_tx,
            bistre_protocol::EngineEvent::DiagnosticRaised {
                key: err.key,
                detail_code: err.detail_code.clone(),
            },
        );
    }));
    if let Err(err) = crate::durability::recover_interrupted_runs(storage, events_tx) {
        tracing::warn!(
            key = err.key.as_key(),
            "boot recovery of interrupted agent runs failed"
        );
    }
}

/// Resolved execution parameters shared by send, regenerate, and continue turn entrypoints.
pub(crate) struct PreparedTurn {
    pub(crate) thread: ThreadSummary,
    pub(crate) provider: ProviderProfile,
    pub(crate) api_key: KeyRing,
    pub(crate) model: String,
    pub(crate) system_prompt: String,
    pub(crate) gen_params: GenerationParams,
    pub(crate) stateless_default: bool,
}

impl InProcessEngine {
    /// Loads settings, thread, assistant, provider target, wallet shield check, and system prompt.
    /// Optional `(provider_id, model_id)` overrides apply to this run only without mutating `ThreadSummary`.
    pub(crate) fn prepare_thread_turn(
        &self,
        thread_id: &str,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<PreparedTurn> {
        let settings = self.storage.load_settings()?;
        let (thread, assistant) = get_thread_and_assistant(&self.storage, thread_id)?;
        let (provider, api_key, model, gen_params) =
            self.resolve_execution_target(&settings, &thread, assistant.as_ref(), overrides)?;
        self.enforce_wallet_shield(&settings, &provider)?;
        let base_prompt = thread
            .system_prompt_override
            .clone()
            .unwrap_or_else(|| assistant.map_or_else(String::new, |a| a.system_prompt));
        let system_prompt = crate::engine_runs::with_user_name(
            base_prompt,
            &settings.user_display_name,
            thread.mode,
        );
        Ok(PreparedTurn {
            thread,
            provider,
            api_key,
            model,
            system_prompt,
            gen_params,
            stateless_default: settings.provider_stateless_default,
        })
    }

    fn enforce_wallet_shield(
        &self,
        settings: &AppSettings,
        provider: &ProviderProfile,
    ) -> BistreResult<()> {
        if crate::net::is_loopback_url(&provider.base_url) {
            return Ok(());
        }
        let Some(ceiling) = settings.wallet_daily_ceiling_micros else {
            return Ok(());
        };
        if self
            .storage
            .sum_wallet_spend_since_micros(crate::utc_day_start_unix_ms())?
            >= ceiling
        {
            return Err(BistreError::new(DiagnosticKey::WalletCeilingExceeded));
        }
        Ok(())
    }

    /// Regenerate whose reply follows `guidance` (at most `MAX_REPLY_GUIDANCE_CHARS`), with
    /// optional single-run `provider_id` / `model_id` overrides that leave `ThreadSummary` untouched.
    pub fn regenerate_reply_guided(
        &self,
        thread_id: String,
        user_node_id: String,
        guidance: String,
        provider_id: Option<String>,
        model_id: Option<String>,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let guidance = guidance.trim();
            if guidance.chars().count() > MAX_REPLY_GUIDANCE_CHARS {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "guidance_length",
                ));
            }
            let mut turn = self
                .prepare_thread_turn(&thread_id, (provider_id.as_deref(), model_id.as_deref()))?;
            if self.storage.get_node(&thread_id, &user_node_id)?.is_none() {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            if !guidance.is_empty() {
                turn.system_prompt
                    .push_str("\n\n[Direction for this reply]\n");
                turn.system_prompt.push_str(guidance);
            }
            self.stop_previous_run(&thread_id).await;
            self.spawn_prepared_stream(
                turn,
                user_node_id,
                crate::agent::RunApprovalPolicy::INTERACTIVE,
                None,
            )
        })
    }

    /// Lazily builds the primary provider HTTP client on first use and evicts across OS wakes.
    pub(crate) fn http_client(&self) -> BistreResult<reqwest::Client> {
        self.http.get()
    }

    /// Lazily builds the credential-free OTA HTTP client on first use and evicts across OS wakes.
    pub(crate) fn ota_http_client(&self) -> BistreResult<reqwest::Client> {
        self.ota_http.get()
    }

    /// The shared services one run's task needs, bound to that run's `wake` signal.
    pub(crate) fn stream_services(&self, wake: &Arc<Notify>) -> BistreResult<StreamServices> {
        Ok(StreamServices {
            http: self.http_client()?,
            web: self.web.clone(),
            mcp_http: self.mcp_http.clone(),
            vault: Arc::clone(&self.vault),
            pricing: Arc::clone(&self.pricing),
            wake: Arc::clone(wake),
            data_dir: self.data_dir.clone(),
            reasoning_unsupported: Arc::clone(&self.reasoning_unsupported),
            provider_backoff: Arc::clone(&self.provider_backoff),
            read_ledger: Arc::clone(&self.read_ledger),
            broker: Arc::clone(&self.broker),
            pending_approvals: Arc::clone(&self.pending_approvals),
            thread_auto_approvals: Arc::clone(&self.thread_auto_approvals),
            power: Arc::clone(&self.power),
            unpriced_allowed: Arc::clone(&self.unpriced_allowed),
            host_actions: Arc::clone(&self.host_actions),
            bg_tasks: Arc::clone(&self.bg_tasks),
            subagent_registry: self.subagent_registry.clone(),
            subagent_scheduler: self.subagent_scheduler.clone(),
            workspace_env: self.workspace_env.clone(),
        })
    }

    /// Loads health, settings, catalog, thread list, active thread window, metadata, and
    /// consistent event cursor in one SQLite read snapshot.
    pub fn boot_snapshot(
        &self,
        node_window_limit: usize,
    ) -> BoxFuture<'_, BistreResult<BootSnapshot>> {
        Box::pin(async move {
            let started = Instant::now();
            let mut snap = off_worker(&self.storage, move |s| {
                s.load_boot_snapshot(node_window_limit)
            })
            .await?;
            diag_log::record_slow_query("boot_snapshot", started.elapsed().as_millis());
            CORE_VERSION.clone_into(&mut snap.health.core_version);
            snap.health.active_runs = self.active_runs.load(Ordering::Relaxed);
            snap.providers = snap
                .providers
                .into_iter()
                .map(|p| self.hydrate_provider(p))
                .collect();
            Ok(snap)
        })
    }

    /// Lists checkpoint metadata for `thread_id` without reading `pre_image_blob` bytes.
    pub fn list_checkpoints_metadata(
        &self,
        thread_id: String,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<CheckpointMetadata>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_checkpoints_metadata(&thread_id, limit)
        }))
    }

    /// Fetches the raw pre-image bytes for one workspace checkpoint on demand.
    pub fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.get_checkpoint_blob(&checkpoint_id)
        }))
    }

    /// Returns every thread with a finished non-cancelled run newer than its last-viewed revision.
    pub fn list_unread_done_summary(&self) -> BoxFuture<'_, BistreResult<Vec<UnreadDoneEntry>>> {
        Box::pin(off_worker(
            &self.storage,
            StorageHandle::list_unread_done_summary,
        ))
    }

    /// Returns lightweight thread counts, token usage, and settled spend (`A-076`).
    pub fn list_thread_summary(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<ThreadNodeSummary>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_thread_summary(&thread_id)
        }))
    }

    /// Returns only the pinned nodes of `thread_id` in chronological order (`A-076`).
    pub fn list_pinned_nodes(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<NodeRecord>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_pinned_nodes(&thread_id)
        }))
    }

    /// Returns the compact tree outline (without full bodies or metadata) for `thread_id` (`A-076`).
    pub fn list_tree_outline(
        &self,
        thread_id: String,
    ) -> BoxFuture<'_, BistreResult<Vec<TreeOutlineNode>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_tree_outline(&thread_id)
        }))
    }

    /// Returns a chronological window of nodes centered around `anchor_node_id` (`A-076`).
    pub fn list_nodes_window_around(
        &self,
        thread_id: String,
        anchor_node_id: String,
        before: u32,
        after: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<NodeRecord>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.list_nodes_window_around(&thread_id, &anchor_node_id, before, after)
        }))
    }

    /// Reads one background task's latest metadata and captured output tail/log.
    pub fn get_background_task_output(
        &self,
        task_id: String,
    ) -> BoxFuture<'_, BistreResult<Option<BackgroundTaskRecord>>> {
        let bg_tasks = Arc::clone(&self.bg_tasks);
        Box::pin(blocking(move || bg_tasks.read_task_output(&task_id)))
    }

    /// Exports settled wallet ledger rows since `since_unix_ms` in CSV or JSON format.
    pub fn export_wallet_ledger(
        &self,
        since_unix_ms: i64,
        format: String,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.export_wallet_ledger(since_unix_ms, &format)
        }))
    }

    /// Full-text searches canonical nodes with optional project, role, and date filters.
    pub fn search_nodes_filtered(
        &self,
        query: String,
        thread_id: Option<String>,
        limit: u32,
        filter: SearchNodesFilter,
    ) -> BoxFuture<'_, BistreResult<Vec<SearchHit>>> {
        Box::pin(off_worker(&self.storage, move |s| {
            s.search_nodes_filtered(&query, thread_id.as_deref(), limit, &filter)
        }))
    }
}
