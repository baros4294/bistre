//! DNS resolver abstraction for SSRF public-IP pinning and test host overrides.

use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;

use bistre_protocol::url_parse::Url;

use super::client::HttpError;

pub type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// Resolved socket addresses returned by a [`DnsResolver`].
pub type DnsAddrs = Box<dyn Iterator<Item = SocketAddr> + Send>;

/// Boxed future returned by [`DnsResolver::resolve`].
pub type DnsResolving = Pin<Box<dyn Future<Output = Result<DnsAddrs, BoxError>> + Send>>;

/// Custom DNS resolver abstraction used for SSRF public-IP pinning and test host overrides.
pub trait DnsResolver: Send + Sync {
    fn resolve(&self, host: &str) -> DnsResolving;
}

/// Resolves and pins non-literal hostnames through `resolver` when no proxy is configured.
pub(super) async fn resolve_pinned_addrs(
    resolver: Option<&Arc<dyn DnsResolver>>,
    url: &Url,
    has_proxy: bool,
) -> Result<Option<Vec<SocketAddr>>, HttpError> {
    if has_proxy {
        return Ok(None);
    }
    let Some(resolver) = resolver else {
        return Ok(None);
    };
    let Some(raw_host) = url.host_str() else {
        return Err(HttpError::msg("missing_host"));
    };
    let clean = raw_host.trim_matches(['[', ']']);
    if clean.parse::<IpAddr>().is_ok() {
        return Ok(None);
    }
    let addrs: Vec<SocketAddr> = resolver
        .resolve(clean)
        .await
        .map_err(|e| HttpError::msg(e.to_string()))?
        .collect();
    if addrs.is_empty() {
        return Err(HttpError::msg("dns_no_addresses"));
    }
    Ok(Some(addrs))
}

#[cfg(any(test, feature = "test-support"))]
pub(super) struct SystemDnsResolver;

#[cfg(any(test, feature = "test-support"))]
impl DnsResolver for SystemDnsResolver {
    fn resolve(&self, host: &str) -> DnsResolving {
        let host = host.to_owned();
        Box::pin(async move {
            let addrs: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0))
                .await
                .map_err(|e| Box::new(e) as BoxError)?
                .collect();
            Ok(Box::new(addrs.into_iter()) as DnsAddrs)
        })
    }
}

#[cfg(any(test, feature = "test-support"))]
pub(super) struct OverrideDnsResolver {
    pub(super) host: String,
    pub(super) addr: SocketAddr,
}

#[cfg(any(test, feature = "test-support"))]
impl DnsResolver for OverrideDnsResolver {
    fn resolve(&self, host: &str) -> DnsResolving {
        if host.eq_ignore_ascii_case(&self.host) {
            let addr = self.addr;
            return Box::pin(async move { Ok(Box::new(std::iter::once(addr)) as DnsAddrs) });
        }
        SystemDnsResolver.resolve(host)
    }
}
