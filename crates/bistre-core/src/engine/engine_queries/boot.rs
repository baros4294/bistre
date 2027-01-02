//! Boot housekeeping coordination, deferred background integrity checks, and allocator reclaim.

use std::path::{Path, PathBuf};
#[cfg(test)]
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock};

use bistre_protocol::BistreResult;
use bistre_storage::StorageHandle;

use crate::CORE_VERSION;
use crate::ota_install;
use crate::{InProcessEngine, http_clients, media_jobs, providers, turn_context};
use bistre_platform::power::{PowerCoordinator, PowerLeasePolicy};

/// Idle delay before running the deferred read-only integrity check after a clean boot.
const DEFERRED_INTEGRITY_IDLE_DELAY: std::time::Duration = std::time::Duration::from_millis(200);

static ALLOCATOR_RECLAIM_HOOK: OnceLock<fn()> = OnceLock::new();

#[cfg(test)]
pub(super) static RECLAIM_CALL_COUNT_FOR_TEST: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

struct BootHousekeepingWork {
    dir: PathBuf,
    engine: std::sync::Weak<InProcessEngine>,
    storage: std::sync::Weak<StorageHandle>,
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
    let Some(storage) = work.storage.upgrade() else {
        return;
    };
    if storage.is_shutting_down() {
        return;
    }
    run_boot_housekeeping(
        &work.dir,
        &work.engine,
        &storage,
        &work.power,
        work.preseeded_http.as_ref(),
    );
}

/// Coordinates deferred boot housekeeping so `InProcessEngine::open` returns immediately
/// while guaranteeing stale video job cut-off and power policy hydration finish before
/// any agent run or media job begins.
pub(crate) struct BootHousekeepingGate {
    work: Arc<Mutex<Option<BootHousekeepingWork>>>,
    task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    done_tx: Arc<tokio::sync::watch::Sender<bool>>,
    done_rx: tokio::sync::watch::Receiver<bool>,
}

impl Drop for BootHousekeepingGate {
    fn drop(&mut self) {
        let _dropped = bistre_protocol::lock_or_recover(&self.work, "boot_housekeeping").take();
        if let Some(handle) =
            bistre_protocol::lock_or_recover(&self.task, "boot_housekeeping_task").take()
        {
            handle.abort();
        }
        let _prev = self.done_tx.send_replace(true);
    }
}

impl BootHousekeepingGate {
    pub(crate) fn new() -> Self {
        let (done_tx, done_rx) = tokio::sync::watch::channel(false);
        Self {
            work: Arc::new(Mutex::new(None)),
            task: Mutex::new(None),
            done_tx: Arc::new(done_tx),
            done_rx,
        }
    }

    pub(crate) fn start(
        &self,
        dir: PathBuf,
        engine: std::sync::Weak<InProcessEngine>,
        storage: std::sync::Weak<StorageHandle>,
        power: Arc<PowerCoordinator>,
        preseeded_http: Option<http_clients::HttpClient>,
    ) {
        *bistre_protocol::lock_or_recover(&self.work, "boot_housekeeping") =
            Some(BootHousekeepingWork {
                dir,
                engine,
                storage,
                power,
                preseeded_http,
            });
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let work_ref = Arc::clone(&self.work);
        let done_ref = Arc::clone(&self.done_tx);
        let join_handle = crate::task_spawn::spawn_on_erased(&handle, async move {
            // Defer background housekeeping past the cold-boot snapshot window so
            // startup stays on 1 SQLite reader; `wait()` still runs work eagerly.
            tokio::time::sleep(std::time::Duration::from_millis(180)).await;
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
        *bistre_protocol::lock_or_recover(&self.task, "boot_housekeeping_task") = Some(join_handle);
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
    dir: &Path,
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

pub(super) fn run_background_integrity_reclaim(
    storage: &StorageHandle,
) -> BistreResult<bistre_storage::BackgroundIntegrityOutcome> {
    let _reclaim = PostIntegrityReclaim(storage);
    storage.verify_integrity_background()
}

/// Broadcasts reconciled run transitions and diagnostics from an atomic cold-boot sweep,
/// returning `(run_id, thread_id)` pairs that must resume or wait asynchronously.
pub(crate) fn broadcast_cold_boot_batch(
    events_tx: &tokio::sync::broadcast::Sender<crate::BroadcastEvent>,
    batch: bistre_storage::InterruptedRecoveryBatch,
) -> Vec<(String, String)> {
    for run in batch.recovered_runs {
        crate::events::emit(
            events_tx,
            bistre_protocol::EngineEvent::RunStateChanged { run },
        );
    }
    for (key, detail) in batch.diagnostics {
        crate::events::emit_diag(events_tx, key, detail);
    }
    batch
        .actions
        .into_iter()
        .filter_map(|action| match action {
            bistre_protocol::run_machine::RecoveryAction::AutoResume { run_id, thread_id }
            | bistre_protocol::run_machine::RecoveryAction::WaitUntil {
                run_id, thread_id, ..
            } => Some((run_id, thread_id)),
            bistre_protocol::run_machine::RecoveryAction::BlockedByWalletShield { .. }
            | bistre_protocol::run_machine::RecoveryAction::IndeterminateHalt { .. } => None,
        })
        .collect()
}

/// Runs unified atomic cold-boot reconciliation synchronously inside `InProcessEngine::open`
/// so `boot_snapshot` always reads reconciled states, schedules returned `AutoResume` and
/// `WaitUntil` workers asynchronously on the engine runtime, and queues deferred background
/// storage integrity verification on clean-booted databases.
pub(crate) fn reconcile_cold_boot_on_open(engine: &Arc<InProcessEngine>) {
    let now_ms = engine.engine_now_unix_ms();
    match engine.storage.reconcile_cold_boot_atomic(now_ms) {
        Ok(batch) => {
            let resumable = broadcast_cold_boot_batch(&engine.events_tx, batch);
            if !resumable.is_empty()
                && let Ok(handle) = tokio::runtime::Handle::try_current()
            {
                let weak_engine = Arc::downgrade(engine);
                crate::task_spawn::spawn_on_erased(&handle, async move {
                    let Some(eng) = weak_engine.upgrade() else {
                        return;
                    };
                    if eng.storage.is_shutting_down() {
                        return;
                    }
                    for (run_id, thread_id) in resumable {
                        if eng.storage.is_shutting_down() {
                            break;
                        }
                        eng.resume_auto_resumed_run_async(&run_id, &thread_id).await;
                    }
                });
            }
        }
        Err(err) => {
            crate::events::warn_err(&err, "atomic cold-boot recovery failed");
        }
    }
    if engine.storage.boot_integrity_skipped() {
        spawn_deferred_integrity_check(Arc::downgrade(&engine.storage), engine.events_tx.clone());
    }
}

fn spawn_deferred_integrity_check(
    weak_storage: std::sync::Weak<StorageHandle>,
    events_tx: tokio::sync::broadcast::Sender<crate::BroadcastEvent>,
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
            run_background_integrity_reclaim(&storage)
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
