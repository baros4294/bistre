//! Boot housekeeping coordination, deferred background integrity checks, and allocator reclaim.

#[cfg(feature = "desktop-host")]
use std::path::{Path, PathBuf};
#[cfg(test)]
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock};

use bistre_protocol::BistreResult;
use bistre_storage::StorageHandle;

#[cfg(feature = "desktop-host")]
use crate::CORE_VERSION;
#[cfg(feature = "desktop-host")]
use crate::ota_install;
use crate::power::{PowerCoordinator, PowerLeasePolicy};
use crate::{InProcessEngine, http_clients, media_jobs, providers, turn_context};

/// Idle delay before running the deferred read-only integrity check after a clean boot.
const DEFERRED_INTEGRITY_IDLE_DELAY: std::time::Duration = std::time::Duration::from_millis(200);

static ALLOCATOR_RECLAIM_HOOK: OnceLock<fn()> = OnceLock::new();

#[cfg(test)]
pub(super) static RECLAIM_CALL_COUNT_FOR_TEST: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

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
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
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

pub(super) fn run_background_integrity_with_reclaim(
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
