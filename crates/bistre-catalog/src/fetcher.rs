//! Narrow async transport trait decoupling `bistre-catalog` from `bistre-core`'s HTTP stack.

use bistre_protocol::BistreResult;
use bistre_runtime::BoxFuture;

/// Fetches raw catalog JSON bytes from a public catalog endpoint with an upper byte bound.
pub trait CatalogFetcher: Send + Sync + 'static {
    /// Performs a credential-free GET of `url`, failing closed if the response is non-2xx
    /// or exceeds `max_bytes`.
    fn fetch_catalog_bytes(
        &self,
        url: &'static str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Vec<u8>>>;
}
