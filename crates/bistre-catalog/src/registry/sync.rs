//! Single-flight async pricing registry sync, off-worker parsing, lazy reload, and idle eviction.

use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::Instant,
};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use tokio::sync::watch;

use super::{
    CatalogScope, MAX_CATALOG_BYTES, ModelRates, OPENROUTER_CATALOG_URL, REGISTRY_FAILURE_COOLDOWN,
    REGISTRY_IDLE_EVICT, REGISTRY_MODEL_WAIT, REGISTRY_REFRESH_WAIT, REGISTRY_TTL, RateTable,
    cache_store::{
        RegistryInner, SyncClock, SyncState, instant_from_fetched_ms, load_cache_from_disk,
        persist_cache, read_cache_header,
    },
    parse_openrouter_catalog,
};
use crate::CatalogFetcher;

/// Process-wide single-flight pricing registry with lazy reload and idle heap eviction.
#[derive(Debug)]
pub struct PricingRegistry {
    inner: Arc<RegistryInner>,
}

impl Default for PricingRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl PricingRegistry {
    pub fn new() -> Self {
        let (table_tx, _) = watch::channel(Arc::new(RateTable::default()));
        let (sync_tx, _) = watch::channel(SyncState::default());
        Self {
            inner: Arc::new(RegistryInner {
                table_tx,
                sync_tx,
                syncing: AtomicBool::new(false),
                loaded: AtomicBool::new(false),
                persisted: AtomicBool::new(false),
                access_gen: AtomicU64::new(0),
                evict_scheduled: AtomicBool::new(false),
                clock: Mutex::new(SyncClock::default()),
                load_lock: Mutex::new(()),
                cache_path: None,
                sync_task: Mutex::new(None),
                evict_task: Mutex::new(None),
                idle_evict_after: REGISTRY_IDLE_EVICT,
            }),
        }
    }

    /// A registry backed by an on-disk cache: reads only the 16-byte header at startup to
    /// check freshness and defers decoding the full table until first lookup.
    pub fn with_cache(path: PathBuf) -> Self {
        let (table_tx, _) = watch::channel(Arc::new(RateTable::default()));
        let (sync_tx, _) = watch::channel(SyncState::default());
        let mut clock = SyncClock::default();
        let mut persisted = false;
        if let Some(fetched_at_ms) = read_cache_header(&path) {
            clock.last_success = instant_from_fetched_ms(fetched_at_ms);
            persisted = true;
        }
        Self {
            inner: Arc::new(RegistryInner {
                table_tx,
                sync_tx,
                syncing: AtomicBool::new(false),
                loaded: AtomicBool::new(false),
                persisted: AtomicBool::new(persisted),
                access_gen: AtomicU64::new(0),
                evict_scheduled: AtomicBool::new(false),
                clock: Mutex::new(clock),
                load_lock: Mutex::new(()),
                cache_path: Some(path),
                sync_task: Mutex::new(None),
                evict_task: Mutex::new(None),
                idle_evict_after: REGISTRY_IDLE_EVICT,
            }),
        }
    }

    /// Evicts the in-memory rate table when it is backed by a persisted on-disk cache and
    /// no sync is in flight. Returns `true` if resident memory was released.
    #[doc(hidden)]
    pub fn evict_resident(&self) -> bool {
        self.inner.evict_resident_if_allowed(None)
    }

    #[doc(hidden)]
    pub fn is_resident(&self) -> bool {
        self.inner.loaded.load(Ordering::Acquire)
    }

    #[doc(hidden)]
    pub fn save_cache(&self) {
        let Some(path) = self.inner.cache_path.as_deref() else {
            return;
        };
        let table = self.snapshot();
        if persist_cache(path, &table) {
            self.inner.persisted.store(true, Ordering::Release);
            self.inner.schedule_idle_eviction();
        }
    }

    async fn save_cache_async(&self) -> bool {
        let Some(path) = self.inner.cache_path.clone() else {
            return false;
        };
        let table = self.snapshot();
        // Dropping `OffWorkerFuture` on `stop_sync` abort detaches the blocking task so
        // `atomic_write_bytes` completes cleanly without cutting the write in half.
        match bistre_runtime::blocking::blocking(move || Ok(persist_cache(&path, &table))).await {
            Ok(saved) => saved,
            Err(err) => {
                tracing::warn!(%err, "price cache write task failed");
                false
            }
        }
    }

    /// Current snapshot (never blocks when resident; lazily reloads from disk after eviction).
    pub fn snapshot(&self) -> Arc<RateTable> {
        self.inner.touch_access();
        if let Some(snap) = self.inner.loaded_snapshot_if_resident() {
            return snap;
        }
        self.inner.ensure_loaded_snapshot()
    }

    /// Ensures the persisted rate table is loaded off the async worker thread before `snapshot()`.
    pub async fn ensure_loaded_async(&self) {
        if self.inner.loaded.load(Ordering::Acquire)
            || !self.inner.persisted.load(Ordering::Acquire)
        {
            return;
        }
        let inner = Arc::clone(&self.inner);
        if let Err(err) = bistre_runtime::blocking::blocking(move || {
            inner.ensure_loaded_locked();
            Ok(())
        })
        .await
        {
            tracing::warn!(%err, "price cache reload task failed");
        }
        if self.inner.loaded.load(Ordering::Acquire) && self.inner.persisted.load(Ordering::Acquire)
        {
            self.inner.schedule_idle_eviction();
        }
    }

    /// Publishes a merged snapshot (used by tests).
    #[doc(hidden)]
    pub fn publish(&self, entries: Vec<super::CatalogEntry>) {
        let mut next = (*self.snapshot()).clone();
        next.merge_gaps(entries);
        let _guard = lock_or_recover(&self.inner.load_lock, "load_lock");
        self.inner.table_tx.send_replace(Arc::new(next));
        self.inner.loaded.store(true, Ordering::Release);
        self.inner.persisted.store(false, Ordering::Release);
        self.inner.touch_access();
    }

    #[doc(hidden)]
    pub fn sync_due(&self) -> bool {
        let clock = lock_or_recover(&self.inner.clock, "clock");
        let fresh = clock
            .last_success
            .is_some_and(|t| t.elapsed() < REGISTRY_TTL);
        let cooling = clock
            .last_empty
            .is_some_and(|t| t.elapsed() < REGISTRY_FAILURE_COOLDOWN);
        !fresh && !cooling
    }

    /// Starts one detached background sync when stale (single-flight; returns immediately).
    pub fn ensure_fresh<F: CatalogFetcher + Clone>(self: &Arc<Self>, fetcher: &F) {
        if self.sync_due() {
            self.start_sync(Arc::new(fetcher.clone()));
        }
    }

    /// Starts a single-flight refresh (or joins an in-flight one) and waits until it completes.
    pub async fn refresh_wait<F: CatalogFetcher + Clone>(
        self: &Arc<Self>,
        fetcher: &F,
    ) -> BistreResult<()> {
        let rx = self.inner.sync_tx.subscribe();
        self.start_sync(Arc::new(fetcher.clone()));
        self.wait_for_sync(rx).await
    }

    #[doc(hidden)]
    pub async fn wait_for_sync(&self, mut rx: watch::Receiver<SyncState>) -> BistreResult<()> {
        let wait = async {
            loop {
                let state = rx.borrow_and_update().clone();
                if !state.in_flight {
                    return match state.last_error {
                        Some(err) => Err(err),
                        None => Ok(()),
                    };
                }
                if rx.changed().await.is_err() {
                    return Ok(());
                }
            }
        };
        tokio::time::timeout(REGISTRY_REFRESH_WAIT, wait)
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "catalog_timeout")
            })?
    }

    #[doc(hidden)]
    pub fn begin_sync_for_test(&self) -> watch::Receiver<SyncState> {
        self.inner.syncing.store(true, Ordering::Release);
        self.inner.sync_tx.send_replace(SyncState {
            in_flight: true,
            last_error: None,
        });
        self.inner.sync_tx.subscribe()
    }

    #[doc(hidden)]
    pub async fn complete_sync_with_body(&self, body: Option<Vec<u8>>) {
        let result = body.ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "catalog_fetch")
        });
        self.complete_sync_with_result(result).await;
    }

    async fn parse_merge_sync_body(&self, body: Vec<u8>) -> BistreResult<Option<Arc<RateTable>>> {
        let existing = self.inner.loaded_snapshot_if_resident();
        let cache_path = self.inner.cache_path.clone();
        let persisted = self.inner.persisted.load(Ordering::Acquire);
        bistre_runtime::blocking::blocking(move || {
            let entries = parse_openrouter_catalog(&body);
            if entries.is_empty() {
                return Ok(None);
            }
            let mut fresh = RateTable::default();
            fresh.merge_gaps(entries);
            if let Some(base) = existing {
                fresh.merge_fallback_from(&base);
            } else if persisted
                && let Some(path) = cache_path.as_deref()
                && let Some(prev) = load_cache_from_disk(path)
            {
                let base = RateTable {
                    rates: prev.rates,
                    extras: prev.extras,
                    namespaces: prev.namespaces,
                };
                fresh.merge_fallback_from(&base);
            }
            Ok(Some(Arc::new(fresh)))
        })
        .await
    }

    #[doc(hidden)]
    pub async fn complete_sync_with_result(&self, result: BistreResult<Vec<u8>>) {
        let mut any = false;
        let mut last_error = None;
        match result {
            Ok(body) => match self.parse_merge_sync_body(body).await {
                Ok(Some(updated)) => {
                    any = true;
                    let _guard = lock_or_recover(&self.inner.load_lock, "load_lock");
                    self.inner.table_tx.send_replace(updated);
                    self.inner.loaded.store(true, Ordering::Release);
                    self.inner.touch_access();
                }
                Ok(None) => {
                    last_error = Some(BistreError::with_detail(
                        DiagnosticKey::ProviderRequestFailed,
                        "catalog_empty",
                    ));
                }
                Err(err) => {
                    tracing::warn!(%err, "price catalog parse task failed");
                    last_error = Some(err);
                }
            },
            Err(err) => {
                last_error = Some(err);
            }
        }
        {
            let mut clock = lock_or_recover(&self.inner.clock, "clock");
            if any {
                clock.last_success = Some(Instant::now());
            } else {
                clock.last_empty = Some(Instant::now());
            }
        }
        if any {
            let saved = self.save_cache_async().await;
            self.inner.persisted.store(saved, Ordering::Release);
            if saved {
                self.inner.schedule_idle_eviction();
            }
        }
        self.inner.syncing.store(false, Ordering::Release);
        self.inner.sync_tx.send_replace(SyncState {
            in_flight: false,
            last_error,
        });
        // Wake any `rates_for` waiters so unknown models return immediately instead of
        // sitting until `REGISTRY_MODEL_WAIT` expires.
        self.inner.table_tx.send_modify(|_| {});
    }

    fn start_sync(self: &Arc<Self>, fetcher: Arc<dyn CatalogFetcher>) {
        // Outside a Tokio runtime there is nothing to run the download on.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            tracing::warn!("price refresh skipped: no async runtime");
            return;
        };
        // Hold `sync_task` across CAS + spawn + store so `stop_sync()` can never race
        // between `syncing = true` and `Some(task)` and miss cancelling the spawned task.
        let mut task_guard = lock_or_recover(&self.inner.sync_task, "sync_task");
        if self
            .inner
            .syncing
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        self.inner.sync_tx.send_replace(SyncState {
            in_flight: true,
            last_error: None,
        });
        let registry = Arc::clone(self);
        let task = bistre_runtime::task_spawn::spawn_on_erased(&runtime, async move {
            let result = fetcher
                .fetch_catalog_bytes(OPENROUTER_CATALOG_URL, MAX_CATALOG_BYTES)
                .await;
            registry.complete_sync_with_result(result).await;
        });
        *task_guard = Some(task);
    }

    /// Stops a running refresh and any idle-eviction timer. Cache writes run on the blocking
    /// pool so aborting the sync task never cuts an atomic write in half.
    pub async fn stop_sync(&self) {
        let task = lock_or_recover(&self.inner.sync_task, "sync_task").take();
        if let Some(task) = task {
            task.abort();
            if let Err(err) = task.await
                && !err.is_cancelled()
            {
                tracing::warn!(%err, "price refresh ended with a panic");
            }
        }
        let evict = lock_or_recover(&self.inner.evict_task, "evict_task").take();
        self.inner.evict_scheduled.store(false, Ordering::Release);
        if let Some(evict) = evict {
            evict.abort();
            if let Err(err) = evict.await
                && !err.is_cancelled()
            {
                tracing::warn!(%err, "price idle eviction ended with a panic");
            }
        }
        self.inner.syncing.store(false, Ordering::Release);
        self.inner.sync_tx.send_replace(SyncState {
            in_flight: false,
            last_error: None,
        });
        self.inner.table_tx.send_modify(|_| {});
    }

    /// Rate for `model` as `scope`'s provider serves it, waiting up to
    /// [`REGISTRY_MODEL_WAIT`] for an in-flight sync to publish it.
    pub async fn rates_for(&self, scope: &CatalogScope, model: &str) -> Option<ModelRates> {
        self.inner.touch_access();
        self.ensure_loaded_async().await;
        let mut rx = self.inner.table_tx.subscribe();
        if let Some(r) = rx.borrow().lookup(scope, model) {
            return Some(r);
        }
        if !self.inner.syncing.load(Ordering::Acquire) {
            return rx.borrow().lookup(scope, model);
        }
        let wait = async {
            loop {
                if let Some(r) = rx.borrow_and_update().lookup(scope, model) {
                    return Some(r);
                }
                if !self.inner.syncing.load(Ordering::Acquire) {
                    return rx.borrow().lookup(scope, model);
                }
                if rx.changed().await.is_err() {
                    return rx.borrow().lookup(scope, model);
                }
            }
        };
        let Ok(rates) = tokio::time::timeout(REGISTRY_MODEL_WAIT, wait).await else {
            return None;
        };
        rates
    }
}
