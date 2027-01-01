//! Thin `bistre-core` adapter over `bistre-catalog`, wiring `PublicWebTransport`
//! to [`bistre_catalog::CatalogFetcher`].

use bistre_catalog::CatalogFetcher;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_runtime::BoxFuture;

use crate::ssrf::PublicWebTransport;

pub(crate) use bistre_catalog::registry::*;

impl CatalogFetcher for PublicWebTransport {
    fn fetch_catalog_bytes(
        &self,
        url: &'static str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Vec<u8>>> {
        Box::pin(async move {
            match self.get(url, max_bytes).await {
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
