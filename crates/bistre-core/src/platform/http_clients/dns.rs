//! DNS resolver abstraction and `tower_service::Service` adapter for `hyper` connectors.

use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use hyper_util::client::legacy::connect::dns::Name as DnsName;
use tower_service::Service;

pub(super) type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// Resolved socket addresses returned by a [`DnsResolver`].
pub(crate) type DnsAddrs = Box<dyn Iterator<Item = SocketAddr> + Send>;

/// Boxed future returned by [`DnsResolver::resolve`].
pub(crate) type DnsResolving = Pin<Box<dyn Future<Output = Result<DnsAddrs, BoxError>> + Send>>;

/// Custom DNS resolver abstraction used for SSRF public-IP pinning and test host overrides.
pub(crate) trait DnsResolver: Send + Sync {
    fn resolve(&self, name: DnsName) -> DnsResolving;
}

#[derive(Clone)]
pub(super) struct DynDnsService(pub(super) Arc<dyn DnsResolver>);

impl Service<DnsName> for DynDnsService {
    type Response = DnsAddrs;
    type Error = BoxError;
    type Future = DnsResolving;

    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        Poll::Ready(Ok(()))
    }

    fn call(&mut self, name: DnsName) -> Self::Future {
        self.0.resolve(name)
    }
}

pub(super) struct SystemDnsResolver;

impl DnsResolver for SystemDnsResolver {
    fn resolve(&self, name: DnsName) -> DnsResolving {
        let host = name.as_str().to_owned();
        Box::pin(async move {
            let addrs: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0))
                .await
                .map_err(|e| Box::new(e) as BoxError)?
                .collect();
            Ok(Box::new(addrs.into_iter()) as DnsAddrs)
        })
    }
}

#[cfg(test)]
pub(super) struct OverrideDnsResolver {
    pub(super) host: String,
    pub(super) addr: SocketAddr,
}

#[cfg(test)]
impl DnsResolver for OverrideDnsResolver {
    fn resolve(&self, name: DnsName) -> DnsResolving {
        if name.as_str().eq_ignore_ascii_case(&self.host) {
            let addr = self.addr;
            return Box::pin(async move { Ok(Box::new(std::iter::once(addr)) as DnsAddrs) });
        }
        SystemDnsResolver.resolve(name)
    }
}
