//! Single-flight async pricing registry sync, off-worker parsing, and atomic cache persistence.

use std::{
    collections::{BTreeSet, HashMap},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use tokio::sync::watch;

use super::{
    CatalogScope, MAX_CATALOG_BYTES, ModelExtras, ModelRates, OPENROUTER_CATALOG_URL,
    PRICE_CACHE_FORMAT, REGISTRY_FAILURE_COOLDOWN, REGISTRY_MODEL_WAIT, REGISTRY_REFRESH_WAIT,
    REGISTRY_TTL, RateTable, parse_openrouter_catalog,
};
use crate::catalog::registry_cache_codec::{decode_price_cache, encode_price_cache};
use crate::ssrf::PublicWebTransport;

#[derive(Debug, Default)]
struct SyncClock {
    last_success: Option<Instant>,
    last_empty: Option<Instant>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct SyncState {
    in_flight: bool,
    last_error: Option<BistreError>,
}

/// Process-wide single-flight pricing registry.
#[derive(Debug)]
pub(crate) struct PricingRegistry {
    table_tx: watch::Sender<Arc<RateTable>>,
    sync_tx: watch::Sender<SyncState>,
    syncing: AtomicBool,
    clock: Mutex<SyncClock>,
    /// Where the merged table is cached between launches (`None` in tests).
    cache_path: Option<PathBuf>,
    /// The running refresh, stopped and awaited by [`Self::stop_sync`].
    sync_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

#[derive(Debug)]
pub(in crate::catalog) struct PriceCache {
    pub(in crate::catalog) format: u32,
    pub(in crate::catalog) fetched_at_ms: i64,
    /// Keyed as in [`RateTable::merge_gaps`].
    pub(in crate::catalog) rates: HashMap<String, ModelRates>,
    pub(in crate::catalog) extras: HashMap<String, ModelExtras>,
    pub(in crate::catalog) namespaces: BTreeSet<String>,
}

fn persist_cache(path: &Path, table: &RateTable) {
    let cache = PriceCache {
        format: PRICE_CACHE_FORMAT,
        fetched_at_ms: crate::turn_context::utc_now_unix_ms(),
        rates: table.rates.clone(),
        extras: table.extras.clone(),
        namespaces: table.namespaces.clone(),
    };
    let written = encode_price_cache(&cache)
        .and_then(|bytes| bistre_protocol::atomic_write_bytes(path, &bytes));
    if let Err(err) = written {
        tracing::warn!(
            error = %err,
            "price cache write failed; prices refresh again next start"
        );
    }
}

impl Default for PricingRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl PricingRegistry {
    pub(crate) fn new() -> Self {
        let (table_tx, _) = watch::channel(Arc::new(RateTable::default()));
        let (sync_tx, _) = watch::channel(SyncState::default());
        Self {
            table_tx,
            sync_tx,
            syncing: AtomicBool::new(false),
            clock: Mutex::new(SyncClock::default()),
            cache_path: None,
            sync_task: Mutex::new(None),
        }
    }

    /// A registry backed by an on-disk cache: a fresh cache (same format, under 24 h old)
    /// is loaded immediately and counts as the last successful sync.
    pub(crate) fn with_cache(path: PathBuf) -> Self {
        let mut registry = Self::new();
        let cache = bistre_protocol::read_bounded_bytes(&path, MAX_CATALOG_BYTES)
            .map_err(|err| tracing::debug!(%err, "no price cache yet"))
            .and_then(|bytes| {
                decode_price_cache(&bytes).ok_or_else(|| {
                    tracing::debug!("price cache unreadable; rebuilt on sync");
                })
            });
        if let Ok(cache) = cache
            && cache.format == PRICE_CACHE_FORMAT
        {
            let age = u64::try_from(
                crate::turn_context::utc_now_unix_ms().saturating_sub(cache.fetched_at_ms),
            )
            .unwrap_or(0);
            let (rates, extras, namespaces) = (cache.rates, cache.extras, cache.namespaces);
            registry.table_tx.send_replace(Arc::new(RateTable {
                rates,
                extras,
                namespaces,
            }));
            lock_or_recover(&registry.clock, "clock").last_success =
                Instant::now().checked_sub(Duration::from_millis(age));
        }
        registry.cache_path = Some(path);
        registry
    }

    #[cfg(test)]
    pub(super) fn save_cache(&self) {
        let Some(path) = &self.cache_path else { return };
        let table = self.snapshot();
        persist_cache(path, &table);
    }

    async fn save_cache_async(&self) {
        let Some(path) = self.cache_path.clone() else {
            return;
        };
        let table = self.snapshot();
        // Dropping `OffWorkerFuture` on `stop_sync` abort detaches the blocking task so
        // `atomic_write_bytes` completes cleanly without cutting the write in half.
        if let Err(err) = crate::off_worker::blocking(move || {
            persist_cache(&path, &table);
            Ok(())
        })
        .await
        {
            tracing::warn!(%err, "price cache write task failed");
        }
    }

    /// Current snapshot (never blocks).
    pub(crate) fn snapshot(&self) -> Arc<RateTable> {
        Arc::clone(&self.table_tx.borrow())
    }

    /// Publishes a merged snapshot (used by the sync task and tests).
    #[cfg(test)]
    pub(crate) fn publish(&self, entries: Vec<super::CatalogEntry>) {
        let mut next = (*self.snapshot()).clone();
        next.merge_gaps(entries);
        self.table_tx.send_replace(Arc::new(next));
    }

    pub(super) fn sync_due(&self) -> bool {
        let clock = lock_or_recover(&self.clock, "clock");
        let fresh = clock
            .last_success
            .is_some_and(|t| t.elapsed() < REGISTRY_TTL);
        let cooling = clock
            .last_empty
            .is_some_and(|t| t.elapsed() < REGISTRY_FAILURE_COOLDOWN);
        !fresh && !cooling
    }

    /// Starts one detached background sync when stale (single-flight; returns immediately).
    pub(crate) fn ensure_fresh(self: &Arc<Self>, web: &PublicWebTransport) {
        if self.sync_due() {
            self.start_sync(web);
        }
    }

    /// Starts a single-flight refresh (or joins an in-flight one) and waits until it completes.
    pub(crate) async fn refresh_and_wait(
        self: &Arc<Self>,
        web: &PublicWebTransport,
    ) -> BistreResult<()> {
        let rx = self.sync_tx.subscribe();
        self.start_sync(web);
        self.wait_for_sync(rx).await
    }

    pub(super) async fn wait_for_sync(
        &self,
        mut rx: watch::Receiver<SyncState>,
    ) -> BistreResult<()> {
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

    #[cfg(test)]
    pub(super) fn begin_sync_for_test(&self) -> watch::Receiver<SyncState> {
        self.syncing.store(true, Ordering::Release);
        self.sync_tx.send_replace(SyncState {
            in_flight: true,
            last_error: None,
        });
        self.sync_tx.subscribe()
    }

    #[cfg(test)]
    pub(super) async fn complete_sync_with_body(&self, body: Option<Vec<u8>>) {
        let result = body.ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "catalog_fetch")
        });
        self.complete_sync_with_result(result).await;
    }

    pub(super) async fn complete_sync_with_result(&self, result: BistreResult<Vec<u8>>) {
        let mut any = false;
        let mut last_error = None;
        match result {
            Ok(body) => {
                let base = self.snapshot();
                let updated = match crate::off_worker::blocking(move || {
                    let entries = parse_openrouter_catalog(&body);
                    if entries.is_empty() {
                        return Ok(None);
                    }
                    let mut fresh = RateTable::default();
                    fresh.merge_gaps(entries);
                    Ok(Some(Arc::new(base.refreshed_from(&fresh))))
                })
                .await
                {
                    Ok(table) => table,
                    Err(err) => {
                        tracing::warn!(%err, "price catalog parse task failed");
                        last_error = Some(err);
                        None
                    }
                };
                if let Some(updated) = updated {
                    any = true;
                    self.table_tx.send_replace(updated);
                } else if last_error.is_none() {
                    last_error = Some(BistreError::with_detail(
                        DiagnosticKey::ProviderRequestFailed,
                        "catalog_empty",
                    ));
                }
            }
            Err(err) => {
                last_error = Some(err);
            }
        }
        {
            let mut clock = lock_or_recover(&self.clock, "clock");
            if any {
                clock.last_success = Some(Instant::now());
            } else {
                clock.last_empty = Some(Instant::now());
            }
        }
        if any {
            self.save_cache_async().await;
        }
        self.syncing.store(false, Ordering::Release);
        self.sync_tx.send_replace(SyncState {
            in_flight: false,
            last_error,
        });
        // Wake any `rates_for` waiters so unknown models return immediately instead of
        // sitting until `REGISTRY_MODEL_WAIT` expires.
        self.table_tx.send_modify(|_| {});
    }

    fn start_sync(self: &Arc<Self>, web: &PublicWebTransport) {
        // Outside a Tokio runtime there is nothing to run the download on.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            tracing::warn!("price refresh skipped: no async runtime");
            return;
        };
        if self
            .syncing
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        self.sync_tx.send_replace(SyncState {
            in_flight: true,
            last_error: None,
        });
        let registry = Arc::clone(self);
        let web = web.clone();
        let task = crate::task_spawn::spawn_on_erased(&runtime, async move {
            let result = match web.get(OPENROUTER_CATALOG_URL, MAX_CATALOG_BYTES).await {
                Ok(fetched) if !fetched.truncated && (200..300).contains(&fetched.status) => {
                    Ok(fetched.body)
                }
                Ok(_) => Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "catalog_fetch",
                )),
                Err(err) => Err(err),
            };
            registry.complete_sync_with_result(result).await;
        });
        *lock_or_recover(&self.sync_task, "sync_task") = Some(task);
    }

    /// Stops a running refresh and waits until it has ended. Cache writes run on the blocking
    /// pool so aborting the sync task never cuts an atomic write in half.
    pub(crate) async fn stop_sync(&self) {
        let task = lock_or_recover(&self.sync_task, "sync_task").take();
        if let Some(task) = task {
            task.abort();
            if let Err(err) = task.await
                && !err.is_cancelled()
            {
                tracing::warn!(%err, "price refresh ended with a panic");
            }
        }
        self.syncing.store(false, Ordering::Release);
        self.sync_tx.send_replace(SyncState {
            in_flight: false,
            last_error: None,
        });
        self.table_tx.send_modify(|_| {});
    }

    /// Rate for `model` as `scope`'s provider serves it, waiting up to
    /// [`REGISTRY_MODEL_WAIT`] for an in-flight sync to publish it.
    pub(crate) async fn rates_for(&self, scope: &CatalogScope, model: &str) -> Option<ModelRates> {
        let mut rx = self.table_tx.subscribe();
        if let Some(r) = rx.borrow().lookup(scope, model) {
            return Some(r);
        }
        if !self.syncing.load(Ordering::Acquire) {
            return rx.borrow().lookup(scope, model);
        }
        let wait = async {
            loop {
                if let Some(r) = rx.borrow_and_update().lookup(scope, model) {
                    return Some(r);
                }
                if !self.syncing.load(Ordering::Acquire) {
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
