//! Lightweight backend query methods on [`InProcessEngine`]:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - lightweight thread projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//!
//! Exposed on `InProcessEngine` without breaking existing `EngineClient` / IPC wire signatures.

#[cfg(feature = "desktop-host")]
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock};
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
#[cfg(feature = "desktop-host")]
use crate::ota_install;
use crate::power::{PowerCoordinator, PowerLeasePolicy};
use crate::{
    BoxFuture, CORE_VERSION, InProcessEngine, computer_use, diag_log, http_clients, mcp,
    media_jobs, providers, registry, ssrf, turn_context, voice,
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

pub(crate) fn load_thread_context(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<(ThreadSummary, Option<AssistantRecord>)> {
    let thread = storage
        .get_thread(thread_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let assistant = find_assistant(storage, &thread.assistant_id)?;
    Ok((thread, assistant))
}
struct BootHousekeepingWork {
    #[cfg(feature = "desktop-host")]
    dir: PathBuf,
    engine: std::sync::Weak<InProcessEngine>,
    storage: Arc<StorageHandle>,
    power: Arc<PowerCoordinator>,
    preseeded_http: Option<http_clients::HttpClient>,
}

struct DoneOnDrop(Arc<tokio::sync::watch::Sender<bool>>);

impl Drop for DoneOnDrop {
    fn drop(&mut self) {
        let _prev = self.0.send_replace(true);
    }
}

fn execute_boot_housekeeping_work(work: &BootHousekeepingWork) {
    if work.storage.is_shutting_down() {
        return;
    }
    run_boot_housekeeping(
        #[cfg(feature = "desktop-host")]
        &work.dir,
        &work.engine,
        &work.storage,
        &work.power,
        work.preseeded_http.as_ref(),
    );
}

/// Coordinates deferred boot housekeeping so `InProcessEngine::open` returns immediately
/// while guaranteeing stale video job cut-off and power policy hydration finish before
/// any agent run or media job begins.
pub(crate) struct BootHousekeepingGate {
    work: Arc<Mutex<Option<BootHousekeepingWork>>>,
    done_tx: Arc<tokio::sync::watch::Sender<bool>>,
    done_rx: tokio::sync::watch::Receiver<bool>,
}

impl BootHousekeepingGate {
    pub(crate) fn new() -> Self {
        let (done_tx, done_rx) = tokio::sync::watch::channel(false);
        Self {
            work: Arc::new(Mutex::new(None)),
            done_tx: Arc::new(done_tx),
            done_rx,
        }
    }

    pub(crate) fn start(
        &self,
        #[cfg(feature = "desktop-host")] dir: PathBuf,
        engine: std::sync::Weak<InProcessEngine>,
        storage: Arc<StorageHandle>,
        power: Arc<PowerCoordinator>,
        preseeded_http: Option<http_clients::HttpClient>,
    ) {
        *bistre_protocol::lock_or_recover(&self.work, "boot_housekeeping") =
            Some(BootHousekeepingWork {
                #[cfg(feature = "desktop-host")]
                dir,
                engine,
                storage,
                power,
                preseeded_http,
            });
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            let work_ref = Arc::clone(&self.work);
            let done_ref = Arc::clone(&self.done_tx);
            crate::task_spawn::spawn_on_erased(&handle, async move {
                let Some(task_work) =
                    bistre_protocol::lock_or_recover(&work_ref, "boot_housekeeping").take()
                else {
                    return;
                };
                if let Err(join_err) = crate::task_spawn::spawn_blocking_erased(move || {
                    let _done = DoneOnDrop(done_ref);
                    execute_boot_housekeeping_work(&task_work);
                })
                .await
                {
                    tracing::warn!(error = %join_err, "deferred boot housekeeping task panicked");
                }
            });
        }
    }

    pub(crate) async fn wait(&self) {
        if *self.done_rx.borrow() {
            return;
        }
        let unclaimed = bistre_protocol::lock_or_recover(&self.work, "boot_housekeeping").take();
        if let Some(task_work) = unclaimed {
            let done_ref = Arc::clone(&self.done_tx);
            if let Err(join_err) = crate::task_spawn::spawn_blocking_erased(move || {
                let _done = DoneOnDrop(done_ref);
                execute_boot_housekeeping_work(&task_work);
            })
            .await
            {
                tracing::warn!(error = %join_err, "on-demand boot housekeeping task panicked");
            }
            return;
        }
        let mut rx = self.done_rx.clone();
        if let Err(err) = rx.wait_for(|&done| done).await {
            tracing::debug!(error = %err, "boot housekeeping readiness channel closed");
        }
    }

    #[cfg(test)]
    pub(crate) fn is_done(&self) -> bool {
        *self.done_rx.borrow()
    }
}

/// Runs deferred boot-time housekeeping (stale video job cut-off, power policy hydration,
/// finished OTA cleanup, and startup drain of `pending_remote_deletions`).
pub(crate) fn run_boot_housekeeping(
    #[cfg(feature = "desktop-host")] dir: &Path,
    engine: &std::sync::Weak<InProcessEngine>,
    storage: &Arc<StorageHandle>,
    power: &PowerCoordinator,
    preseeded_http: Option<&http_clients::HttpClient>,
) {
    crate::events::note_write(
        "cut_off_video_jobs",
        media_jobs::book_cut_off(storage, turn_context::utc_now_unix_ms()),
    );
    if let Some(settings) = crate::events::ok_or_warn(
        storage.load_settings(),
        "settings unreadable at engine start",
    ) {
        power.update_policy(PowerLeasePolicy {
            keep_awake_while_running: settings.keep_awake_while_running,
            windows_keep_awake_on_battery: settings.windows_keep_awake_on_battery,
        });
    }
    #[cfg(feature = "desktop-host")]
    crate::events::note_write(
        "clear_finished_updates",
        ota_install::clear_finished_updates(dir, CORE_VERSION),
    );
    crate::remote_cleanup::spawn_startup_drain(
        std::sync::Weak::clone(engine),
        Arc::clone(storage),
        preseeded_http.cloned(),
    );
}

/// Initializes the lazily populated provider HTTP client pool, pre-seeding a test client if given.
pub(crate) fn init_http_lock(
    preseeded: Option<http_clients::HttpClient>,
) -> http_clients::SwappableHttpPool {
    http_clients::SwappableHttpPool::with_optional_client(preseeded, providers::build_http_client)
}

/// Idle delay before running the deferred read-only integrity check after a clean boot.
const DEFERRED_INTEGRITY_IDLE_DELAY: std::time::Duration = std::time::Duration::from_millis(200);

static ALLOCATOR_RECLAIM_HOOK: OnceLock<fn()> = OnceLock::new();

#[cfg(test)]
static RECLAIM_CALL_COUNT_FOR_TEST: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

/// Registers the process-level SQLite + OS allocator memory reclaim callback (called by
/// `bistre-ffi` in `in-process-engine` builds to run `sqlite3_release_memory` + `mallopt`).
pub fn register_allocator_reclaim_hook(hook: fn()) {
    let _registered = ALLOCATOR_RECLAIM_HOOK.set(hook);
}

/// Releases SQLite page caches (when registered by `bistre-ffi`) and purges freed OS allocator
/// arenas (`mallopt(M_PURGE)` on Android, `malloc_trim(0)` on glibc Linux).
pub(crate) fn reclaim_allocator_memory() {
    #[cfg(test)]
    RECLAIM_CALL_COUNT_FOR_TEST.fetch_add(1, Ordering::SeqCst);
    if let Some(hook) = ALLOCATOR_RECLAIM_HOOK.get() {
        hook();
    } else {
        bistre_crypto::purge_os_allocator();
    }
}

struct PostIntegrityReclaim<'a>(&'a StorageHandle);

impl Drop for PostIntegrityReclaim<'_> {
    fn drop(&mut self) {
        if let Err(err) = self.0.reclaim_idle_memory() {
            tracing::debug!(error = %err, "post-integrity idle memory reclaim skipped");
        }
        reclaim_allocator_memory();
    }
}

fn run_background_integrity_with_reclaim(
    storage: &StorageHandle,
) -> BistreResult<bistre_storage::BackgroundIntegrityOutcome> {
    let _reclaim = PostIntegrityReclaim(storage);
    storage.verify_integrity_background()
}

/// Runs interrupted-run recovery during engine open, logging any non-fatal failure,
/// and schedules deferred background storage verification on clean-booted databases.
pub(crate) fn recover_interrupted_on_boot(
    storage: &Arc<StorageHandle>,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
) {
    match crate::durability::recover_interrupted_runs(storage, events_tx) {
        Ok(report) => {
            let now_ms = turn_context::utc_now_unix_ms();
            if let Err(err) = crate::engine::run_machine::recovery::consume_boot_recovery_report(
                storage, events_tx, report, now_ms,
            ) {
                crate::events::warn_err(&err, "consuming boot recovery report failed");
            }
        }
        Err(err) => {
            crate::events::warn_err(&err, "boot recovery of interrupted agent runs failed");
        }
    }
    if storage.boot_integrity_skipped() {
        spawn_deferred_integrity_check(Arc::downgrade(storage), events_tx.clone());
    }
}

fn spawn_deferred_integrity_check(
    weak_storage: std::sync::Weak<StorageHandle>,
    events_tx: tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    crate::task_spawn::spawn_on_erased(&handle, async move {
        tokio::time::sleep(DEFERRED_INTEGRITY_IDLE_DELAY).await;
        let Some(storage) = weak_storage.upgrade() else {
            return;
        };
        if storage.is_shutting_down() {
            return;
        }
        match crate::task_spawn::spawn_blocking_erased(move || {
            run_background_integrity_with_reclaim(&storage)
        })
        .await
        {
            Ok(Ok(bistre_storage::BackgroundIntegrityOutcome::Verified)) => {
                tracing::debug!("deferred background storage integrity check passed");
            }
            Ok(Ok(bistre_storage::BackgroundIntegrityOutcome::Cancelled)) => {
                tracing::debug!("deferred background storage integrity check yielded for quiesce");
            }
            Ok(Err(err)) => {
                crate::events::warn_err(&err, "deferred background storage integrity check failed");
                crate::events::emit_diag(&events_tx, err.key, err.detail_code);
            }
            Err(join_err) => {
                tracing::warn!(error = %join_err, "deferred storage integrity task panicked");
            }
        }
    });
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

impl crate::engine::execution_target::ExecutionTargetDeps {
    /// Loads settings, thread, assistant, provider target, wallet shield check, and system prompt.
    /// Optional `(provider_id, model_id)` overrides apply to this run only without mutating `ThreadSummary`.
    pub(crate) fn prepare_thread_turn(
        &self,
        thread_id: &str,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<PreparedTurn> {
        let settings = self.storage.load_settings()?;
        let (thread, assistant) = load_thread_context(&self.storage, thread_id)?;
        let (provider, api_key, model, gen_params) =
            self.resolve_execution_target(&settings, &thread, assistant.as_ref(), overrides)?;
        enforce_wallet_shield(&self.storage, &settings, &provider)?;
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
}

fn enforce_wallet_shield(
    storage: &StorageHandle,
    settings: &AppSettings,
    provider: &ProviderProfile,
) -> BistreResult<()> {
    if crate::net::is_loopback_url(&provider.base_url) {
        return Ok(());
    }
    if let Some(ceiling) = settings.wallet_daily_ceiling_micros
        && storage.sum_wallet_spend_since_micros(crate::utc_day_start_unix_ms())? >= ceiling
    {
        return Err(BistreError::new(DiagnosticKey::WalletCeilingExceeded));
    }
    Ok(())
}

impl InProcessEngine {
    /// Loads settings, thread, assistant, provider target, wallet shield check, and system prompt.
    /// Optional `(provider_id, model_id)` overrides apply to this run only without mutating `ThreadSummary`.
    #[cfg(test)]
    pub(crate) fn prepare_thread_turn(
        &self,
        thread_id: &str,
        overrides: (Option<&str>, Option<&str>),
    ) -> BistreResult<PreparedTurn> {
        self.execution_target_deps()
            .prepare_thread_turn(thread_id, overrides)
    }

    /// Lazily builds the primary provider HTTP client on first use and evicts across OS wakes.
    pub(crate) fn http_client(&self) -> BistreResult<http_clients::HttpClient> {
        self.http.get()
    }

    /// Lazily builds the credential-free OTA HTTP client on first use and evicts across OS wakes.
    #[cfg(feature = "desktop-host")]
    pub(crate) fn ota_http_client(&self) -> BistreResult<http_clients::HttpClient> {
        self.ota_http.get()
    }

    /// Lazily initializes the SSRF-hardened public web transport on first use.
    pub(crate) fn web(&self) -> &ssrf::PublicWebTransport {
        self.web.get_or_init(ssrf::PublicWebTransport::new)
    }

    /// Lazily initializes the MCP HTTP transport on first use.
    pub(crate) fn mcp_http(&self) -> &mcp::McpHttpTransport {
        self.mcp_http
            .get_or_init(|| mcp::McpHttpTransport::with_public(self.web().clone()))
    }

    /// Lazily initializes the live pricing registry on first use from its on-disk cache.
    pub(crate) fn pricing(&self) -> &Arc<registry::PricingRegistry> {
        self.pricing.get_or_init(|| {
            Arc::new(registry::PricingRegistry::with_cache(
                self.data_dir.join("pricing_cache.json"),
            ))
        })
    }

    /// Lazily initializes the Live Voice session manager on first use.
    pub(crate) fn live_voice(&self) -> &Arc<voice::LiveVoiceManager> {
        self.live_voice
            .get_or_init(|| Arc::new(voice::LiveVoiceManager::new()))
    }

    /// Lazily initializes the host-action broker on first use.
    pub(crate) fn host_actions(&self) -> &Arc<computer_use::HostActionBroker> {
        self.host_actions
            .get_or_init(|| Arc::new(computer_use::HostActionBroker::new()))
    }

    /// The shared services one run's task needs, bound to that run's `wake` signal.
    pub(crate) fn stream_services(&self, wake: &Arc<Notify>) -> BistreResult<StreamServices> {
        Ok(StreamServices {
            http: self.http_client()?,
            web: self.web().clone(),
            mcp_http: self.mcp_http().clone(),
            vault: self.vault(),
            pricing: Arc::clone(self.pricing()),
            wake: Arc::clone(wake),
            data_dir: self.data_dir.clone(),
            reasoning_unsupported: Arc::clone(&self.reasoning_unsupported),
            provider_backoff: Arc::clone(&self.provider_backoff),
            #[cfg(feature = "desktop-host")]
            read_ledger: Arc::clone(&self.read_ledger),
            broker: Arc::clone(&self.broker),
            pending_approvals: Arc::clone(&self.pending_approvals),
            thread_auto_approvals: Arc::clone(&self.thread_auto_approvals),
            power: Arc::clone(&self.power),
            unpriced_allowed: false,
            host_actions: Arc::clone(self.host_actions()),
            #[cfg(feature = "desktop-host")]
            bg_tasks: Arc::clone(self.bg_tasks()),
            exact_token_cache: self.exact_token_cache.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            clock: self.replay.clock.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            stream_transport: self.replay.transport.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            tool_transport: self.replay.tool_transport.clone(),
            #[cfg(any(test, feature = "replay-harness"))]
            replay_recorder: self.replay.recorder.clone(),
        })
    }

    crate::engine::engine_impl::async_methods! {
        self.regenerate_reply_guided(thread_id: String, user_node_id: String, guidance: String, provider_id: Option<String>, model_id: Option<String>) -> String => { let guidance = guidance.trim().to_owned(); if guidance.chars().count() > MAX_REPLY_GUIDANCE_CHARS { return Err(crate::tool_spill::err_invalid("guidance_length")); } self.await_boot_housekeeping().await; let deps = self.execution_target_deps(); let (tid, uid) = (thread_id.clone(), user_node_id.clone()); let mut turn = blocking(move || { let turn = deps.prepare_thread_turn(&tid, (provider_id.as_deref(), model_id.as_deref()))?; if deps.storage.get_node(&tid, &uid)?.is_none() { return Err(BistreError::new(DiagnosticKey::StorageNotFound)); } Ok(turn) }).await?;
            if !guidance.is_empty() { turn.system_prompt.push_str("\n\n[Direction for this reply]\n"); turn.system_prompt.push_str(&guidance); } self.stop_previous_run(&thread_id).await?; self.spawn_prepared_stream_async(turn, user_node_id, crate::agent::RunApprovalPolicy::INTERACTIVE).await };
        self.boot_snapshot(node_window_limit: usize) -> BootSnapshot => { let started = Instant::now(); let mut snap = off_worker(&self.storage, move |s| s.load_boot_snapshot(node_window_limit)).await?; diag_log::record_slow_query("boot_snapshot", started.elapsed().as_millis()); CORE_VERSION.clone_into(&mut snap.health.core_version); snap.health.active_runs = self.active_runs.load(Ordering::Relaxed); (snap.health.vault_state, snap.health.vault_detail) = self.vault_state_detail(); snap.providers = snap.providers.into_iter().map(|p| self.hydrate_provider(p)).collect(); Ok(snap) };
        self.reclaim_idle_memory() -> () => { off_worker(&self.storage, StorageHandle::reclaim_idle_memory).await?; reclaim_allocator_memory(); Ok(()) };
        self.list_checkpoints_metadata(thread_id: String, limit: u32) -> Vec<CheckpointMetadata> => off_worker(&self.storage, move |s| s.list_checkpoints_metadata(&thread_id, limit)).await;
        self.get_checkpoint_blob(checkpoint_id: String) -> Option<Vec<u8>> => off_worker(&self.storage, move |s| s.get_checkpoint_blob(&checkpoint_id)).await;
        self.list_unread_done_summary() -> Vec<UnreadDoneEntry> => off_worker(&self.storage, StorageHandle::list_unread_done_summary).await;
        self.list_thread_summary(thread_id: String) -> ThreadNodeSummary => off_worker(&self.storage, move |s| s.list_thread_summary(&thread_id)).await;
        self.list_pinned_nodes(thread_id: String) -> Vec<NodeRecord> => off_worker(&self.storage, move |s| s.list_pinned_nodes(&thread_id)).await;
        self.list_tree_outline(thread_id: String) -> Vec<TreeOutlineNode> => off_worker(&self.storage, move |s| s.list_tree_outline(&thread_id)).await;
        self.list_nodes_window_around(thread_id: String, anchor_node_id: String, before: u32, after: u32) -> Vec<NodeRecord> => off_worker(&self.storage, move |s| s.list_nodes_window_around(&thread_id, &anchor_node_id, before, after)).await;
        self.get_background_task_output(task_id: String) -> Option<BackgroundTaskRecord> => {
            #[cfg(feature = "desktop-host")]
            {
                let bg_tasks = Arc::clone(self.bg_tasks());
                blocking(move || bg_tasks.read_task_output(&task_id)).await
            }
            #[cfg(not(feature = "desktop-host"))]
            {
                off_worker(&self.storage, move |s| s.get_background_task(&task_id)).await
            }
        };
        self.export_wallet_ledger(since_unix_ms: i64, format: String) -> String => off_worker(&self.storage, move |s| s.export_wallet_ledger(since_unix_ms, &format)).await;
        self.search_nodes_filtered(query: String, thread_id: Option<String>, limit: u32, filter: SearchNodesFilter) -> Vec<SearchHit> => off_worker(&self.storage, move |s| s.search_nodes_filtered(&query, thread_id.as_deref(), limit, &filter)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn background_integrity_reclaims_memory_on_success_and_error() -> BistreResult<()> {
        let dir =
            tempfile::tempdir().map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
        let db_path = dir.path().join("reclaim_check.sqlite");
        {
            let storage = StorageHandle::open(&db_path)?;
            let before_ok = RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst);
            let outcome = run_background_integrity_with_reclaim(&storage)?;
            assert_eq!(
                outcome,
                bistre_storage::BackgroundIntegrityOutcome::Verified
            );
            assert!(RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst) > before_ok);
            storage.shutdown()?;
        }

        // Inject a latent foreign-key violation while keeping the clean-shutdown sentinel
        // synchronized so reopening succeeds and background integrity hits the error path on all OSes.
        bistre_storage::durability::inject_orphan_node_for_test(&db_path)?;
        let corrupt_storage = StorageHandle::open(&db_path)?;
        assert!(corrupt_storage.boot_integrity_skipped());
        let before_err = RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst);
        let err_outcome = run_background_integrity_with_reclaim(&corrupt_storage);
        assert!(err_outcome.is_err());
        assert!(RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst) > before_err);

        corrupt_storage.shutdown()?;
        Ok(())
    }
}
