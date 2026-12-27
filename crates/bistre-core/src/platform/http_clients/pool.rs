//! Generation-tracked HTTP keepalive pool eviction for OS sleep/wake recovery.

use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex};

use bistre_protocol::{BistreResult, lock_or_recover};

#[cfg(test)]
use crate::tool_spill::err_internal;

use super::client::HttpClient;
use super::provider_client;

/// Monotonic generation bumped on OS wake / network restoration so idle TCP/HTTP pools drop.
static HTTP_POOL_GENERATION: AtomicU64 = AtomicU64::new(0);

/// Process-wide swappable provider pool cleared immediately on OS sleep/wake (`D5-4`).
static SHARED_PROVIDER_POOL: LazyLock<SwappableHttpPool> =
    LazyLock::new(|| SwappableHttpPool::with_optional_client(None, provider_client));

pub(crate) fn http_pool_generation() -> u64 {
    HTTP_POOL_GENERATION.load(Ordering::Acquire)
}

/// Evicts idle HTTP keepalive pools by bumping the global pool generation and dropping the
/// cached default provider client so post-wake requests open fresh sockets (`D5-4`).
pub(crate) fn evict_idle_http_pools() -> u64 {
    let next = HTTP_POOL_GENERATION
        .fetch_add(1, Ordering::AcqRel)
        .wrapping_add(1);
    SHARED_PROVIDER_POOL.evict();
    next
}

/// Generation-tracked lazy HTTP client holder that rebuilds its [`HttpClient`] whenever
/// [`evict_idle_http_pools`] advances the generation. Pre-seeded clients stay pinned.
pub(crate) struct SwappableHttpPool {
    builder: fn() -> BistreResult<HttpClient>,
    pinned: bool,
    pub(super) slot: Mutex<Option<(u64, HttpClient)>>,
    #[cfg(test)]
    fail_get: std::sync::atomic::AtomicBool,
}

impl fmt::Debug for SwappableHttpPool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SwappableHttpPool")
            .field("pinned", &self.pinned)
            .finish_non_exhaustive()
    }
}

impl SwappableHttpPool {
    /// Creates a lazy pool; when `preseeded` is `Some`, that client stays pinned across wakes.
    pub(crate) fn with_optional_client(
        preseeded: Option<HttpClient>,
        builder: fn() -> BistreResult<HttpClient>,
    ) -> Self {
        let pinned = preseeded.is_some();
        let initial = preseeded.map(|c| (http_pool_generation(), c));
        Self {
            builder,
            pinned,
            slot: Mutex::new(initial),
            #[cfg(test)]
            fail_get: std::sync::atomic::AtomicBool::new(false),
        }
    }

    #[cfg(test)]
    pub(crate) fn set_fail_get_for_test(&self, fail: bool) {
        self.fail_get.store(fail, Ordering::SeqCst);
    }

    /// Returns a live [`HttpClient`] for the current wake generation, rebuilding on demand.
    pub(crate) fn get(&self) -> BistreResult<HttpClient> {
        #[cfg(test)]
        if self.fail_get.load(Ordering::SeqCst) {
            return Err(err_internal("simulated_http_init_failure"));
        }
        let current_gen = http_pool_generation();
        {
            let guard = lock_or_recover(&self.slot, "http_pool");
            if let Some((cached_gen, client)) = guard.as_ref()
                && (self.pinned || *cached_gen == current_gen)
            {
                return Ok(client.clone());
            }
        }
        let fresh = (self.builder)()?;
        let mut guard = lock_or_recover(&self.slot, "http_pool");
        if let Some((cached_gen, existing)) = guard.as_ref()
            && (self.pinned || *cached_gen == current_gen)
        {
            return Ok(existing.clone());
        }
        *guard = Some((current_gen, fresh.clone()));
        Ok(fresh)
    }

    /// Drops any cached unpinned client so idle sockets close immediately.
    pub(crate) fn evict(&self) {
        if self.pinned {
            return;
        }
        let dropped = lock_or_recover(&self.slot, "http_pool").take();
        drop(dropped);
    }
}

/// Returns the shared generation-tracked provider client, freshly rebuilt after OS wake.
pub(crate) fn shared_provider_client() -> BistreResult<HttpClient> {
    SHARED_PROVIDER_POOL.get()
}
