//! Thin `bistre-core` adapter over `bistre-catalog`, wiring `PublicWebTransport`
//! to [`bistre_catalog::CatalogFetcher`].

use bistre_catalog::CatalogFetcher;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_runtime::BoxFuture;

use bistre_platform::ssrf::PublicWebTransport;

pub(crate) use bistre_catalog::registry::*;

#[derive(Clone, Debug)]
pub(crate) struct CoreCatalogFetcher(pub(crate) PublicWebTransport);

impl CatalogFetcher for CoreCatalogFetcher {
    fn fetch_catalog_bytes(
        &self,
        url: &'static str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Vec<u8>>> {
        Box::pin(async move {
            match self.0.get(url, max_bytes).await {
                Ok(fetched) if !fetched.truncated && (200..300).contains(&fetched.status) => {
                    Ok(fetched.body)
                }
                Ok(_) => Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "catalog_fetch",
                )),
                Err(err) => Err(err),
            }
        })
    }
}
