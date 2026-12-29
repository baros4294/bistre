//! On-disk price cache I/O, lazy reload, and idle resident-heap eviction.

use std::{
    collections::{BTreeSet, HashMap},
    io::Read as _,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use bistre_protocol::lock_or_recover;
use tokio::sync::watch;

use super::{MAX_CATALOG_BYTES, ModelExtras, ModelRates, PRICE_CACHE_FORMAT, RateTable};
use crate::catalog::registry_cache_codec::{
    CACHE_HEADER_BYTES, decode_price_cache, decode_price_cache_header, encode_rate_table,
};

#[derive(Debug, Default)]
pub(super) struct SyncClock {
    pub(super) last_success: Option<Instant>,
    pub(super) last_empty: Option<Instant>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct SyncState {
    pub(super) in_flight: bool,
    pub(super) last_error: Option<bistre_protocol::BistreError>,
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

#[derive(Debug)]
pub(super) struct RegistryInner {
    pub(super) table_tx: watch::Sender<Arc<RateTable>>,
    pub(super) sync_tx: watch::Sender<SyncState>,
    pub(super) syncing: AtomicBool,
    /// True while the full decoded `RateTable` is resident in `table_tx`.
    pub(super) loaded: AtomicBool,
    /// True when the current table state is durably persisted at `cache_path`.
    pub(super) persisted: AtomicBool,
    /// Monotonic counter incremented on every lookup/snapshot to detect idle windows.
    pub(super) access_gen: AtomicU64,
    /// True while an idle-eviction timer task is armed.
    pub(super) evict_scheduled: AtomicBool,
    pub(super) clock: Mutex<SyncClock>,
    /// Serializes lazy reload and idle eviction transitions.
    pub(super) load_lock: Mutex<()>,
    /// Where the merged table is cached between launches (`None` in tests).
    pub(super) cache_path: Option<PathBuf>,
    /// The running refresh, stopped and awaited by [`super::PricingRegistry::stop_sync`].
    pub(super) sync_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    /// The idle-eviction timer, stopped by [`super::PricingRegistry::stop_sync`].
    pub(super) evict_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(super) idle_evict_after: Duration,
}

pub(super) fn read_cache_header(path: &Path) -> Option<i64> {
    let mut file = match std::fs::File::open(path) {
        Ok(f) => f,
        Err(err) => {
            tracing::debug!(%err, "no price cache yet");
            return None;
        }
    };
    let mut header = [0u8; CACHE_HEADER_BYTES];
    if let Err(err) = file.read_exact(&mut header) {
        tracing::debug!(%err, "price cache header unreadable; rebuilt on sync");
        return None;
    }
    let ts = decode_price_cache_header(&header);
    if ts.is_none() {
        tracing::debug!("price cache header mismatch; rebuilt on sync");
    }
    ts
}

pub(super) fn load_cache_from_disk(path: &Path) -> Option<PriceCache> {
    let bytes = match bistre_protocol::read_bounded_bytes(path, MAX_CATALOG_BYTES) {
        Ok(b) => b,
        Err(err) => {
            tracing::debug!(%err, "price cache read failed");
            return None;
        }
    };
    let cache = decode_price_cache(&bytes);
    if cache.is_none() {
        tracing::debug!("price cache unreadable; rebuilt on sync");
    }
    cache.filter(|c| c.format == PRICE_CACHE_FORMAT)
}

pub(super) fn instant_from_fetched_ms(fetched_at_ms: i64) -> Option<Instant> {
    let age = u64::try_from(crate::turn_context::utc_now_unix_ms().saturating_sub(fetched_at_ms))
        .unwrap_or(0);
    Instant::now().checked_sub(Duration::from_millis(age))
}

pub(super) fn persist_cache(path: &Path, table: &RateTable) -> bool {
    let fetched_at_ms = crate::turn_context::utc_now_unix_ms();
    let written = encode_rate_table(PRICE_CACHE_FORMAT, fetched_at_ms, table)
        .and_then(|bytes| bistre_protocol::atomic_write_bytes(path, &bytes));
    match written {
        Ok(()) => true,
        Err(err) => {
            tracing::warn!(
                error = %err,
                "price cache write failed; prices refresh again next start"
            );
            false
        }
    }
}

impl RegistryInner {
    pub(super) fn touch_access(&self) -> u64 {
        self.access_gen
            .fetch_add(1, Ordering::AcqRel)
            .wrapping_add(1)
    }

    pub(super) fn loaded_snapshot_if_resident(&self) -> Option<Arc<RateTable>> {
        if !self.loaded.load(Ordering::Acquire) {
            return None;
        }
        let snap = Arc::clone(&self.table_tx.borrow());
        self.loaded.load(Ordering::Acquire).then_some(snap)
    }

    fn reload_while_locked(&self) {
        if self.loaded.load(Ordering::Acquire) || !self.persisted.load(Ordering::Acquire) {
            return;
        }
        if let Some(path) = self.cache_path.as_deref()
            && let Some(cache) = load_cache_from_disk(path)
        {
            let last_success = instant_from_fetched_ms(cache.fetched_at_ms);
            self.table_tx.send_replace(Arc::new(RateTable {
                rates: cache.rates,
                extras: cache.extras,
                namespaces: cache.namespaces,
            }));
            self.loaded.store(true, Ordering::Release);
            lock_or_recover(&self.clock, "clock").last_success = last_success;
            self.touch_access();
        } else {
            self.persisted.store(false, Ordering::Release);
            lock_or_recover(&self.clock, "clock").last_success = None;
        }
    }

    pub(super) fn ensure_loaded_locked(&self) {
        let _guard = lock_or_recover(&self.load_lock, "load_lock");
        self.reload_while_locked();
    }

    pub(super) fn ensure_loaded_snapshot(self: &Arc<Self>) -> Arc<RateTable> {
        let snap = {
            let _guard = lock_or_recover(&self.load_lock, "load_lock");
            self.reload_while_locked();
            Arc::clone(&self.table_tx.borrow())
        };
        if self.loaded.load(Ordering::Acquire) && self.persisted.load(Ordering::Acquire) {
            self.schedule_idle_eviction();
        }
        snap
    }

    pub(super) fn evict_resident_if_allowed(&self, expected_gen: Option<u64>) -> bool {
        let _guard = lock_or_recover(&self.load_lock, "load_lock");
        if !self.loaded.load(Ordering::Acquire)
            || !self.persisted.load(Ordering::Acquire)
            || self.syncing.load(Ordering::Acquire)
        {
            return false;
        }
        if let Some(expected) = expected_gen
            && self.access_gen.load(Ordering::Acquire) != expected
        {
            return false;
        }
        self.loaded.store(false, Ordering::Release);
        self.table_tx.send_replace(Arc::new(RateTable::default()));
        true
    }

    pub(super) fn schedule_idle_eviction(self: &Arc<Self>) {
        if !self.persisted.load(Ordering::Acquire) || !self.loaded.load(Ordering::Acquire) {
            return;
        }
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return;
        };
        if self
            .evict_scheduled
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        let inner = Arc::clone(self);
        let task = crate::task_spawn::spawn_on_erased(&runtime, async move {
            loop {
                let gen_before = inner.access_gen.load(Ordering::Acquire);
                tokio::time::sleep(inner.idle_evict_after).await;
                if !inner.loaded.load(Ordering::Acquire) || !inner.persisted.load(Ordering::Acquire)
                {
                    break;
                }
                if inner.access_gen.load(Ordering::Acquire) != gen_before
                    || inner.syncing.load(Ordering::Acquire)
                {
                    continue;
                }
                if inner.evict_resident_if_allowed(Some(gen_before)) {
                    break;
                }
            }
            inner.evict_scheduled.store(false, Ordering::Release);
        });
        *lock_or_recover(&self.evict_task, "evict_task") = Some(task);
    }
}
