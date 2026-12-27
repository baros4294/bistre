//! The only place that builds `hyper` HTTP clients (`clippy.toml` bans the builders elsewhere).
//!
//! Four policies exist, each built lazily per engine:
//! - **provider**: the shared provider client (OS verifier, keepalive, no socket read timeout;
//!   streaming enforces [`StreamIdleTracker`] and control-plane calls set explicit request timeouts),
//!   wrapped in a generation-tracked [`SwappableHttpPool`] so OS sleep/wake evicts stale sockets.
//!   It follows **no** redirects: a cross-host redirect would carry `x-api-key` /
//!   `x-goog-api-key` and, for 307/308, the request body.
//! - **OTA**: update feeds and artifacts; credential-free, no proxy, public-only DNS
//!   resolution, and at most [`MAX_OTA_REDIRECTS`] redirects rejecting HTTPS->HTTP downgrades,
//!   loopback, and RFC1918 / non-public targets.
//! - **loopback**: local MCP servers and local-server discovery (no proxy, no redirects).
//! - **public web**: model-directed fetches through `PublicWebTransport` (public-IP pinning).

mod client;
mod dns;
mod ota;
mod pool;
mod response;

#[cfg(test)]
mod tests;

#[cfg(test)]
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::BistreResult;

use crate::tool_spill::err_internal;

pub(crate) use client::{HttpClient, HttpError, HttpRequestBuilder};
pub(crate) use dns::{DnsAddrs, DnsResolver, DnsResolving};
#[cfg(feature = "desktop-host")]
pub(crate) use ota::{ota_client, validate_ota_initial_url};
#[cfg(test)]
pub(crate) use pool::http_pool_generation;
pub(crate) use pool::{SwappableHttpPool, evict_idle_http_pools, shared_provider_client};
pub(crate) use response::{HttpResponse, read_body_capped};

use client::{ClientBuildSpec, ClientPolicy, RedirectPolicy, build_hyper_client};
#[cfg(test)]
use dns::OverrideDnsResolver;
use dns::SystemDnsResolver;

pub(super) const USER_AGENT: &str = concat!("Bistre/", env!("CARGO_PKG_VERSION"));

fn provider_spec(resolver: Arc<dyn DnsResolver>) -> ClientBuildSpec {
    ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: true,
            read_timeout: None,
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(15),
        tcp_keepalive: Some(Duration::from_secs(15)),
        pool_idle_timeout: Some(Duration::from_mins(1)),
    }
}

/// Builds a fresh provider client. Streaming timeouts are enforced solely by `StreamIdleTracker`;
/// non-streaming control-plane calls apply explicit per-request timeouts.
pub(crate) fn provider_client() -> BistreResult<HttpClient> {
    build_hyper_client(provider_spec(Arc::new(SystemDnsResolver)))
        .map_err(|_| err_internal("http_client_init"))
}

/// The provider client for tests, resolving `host` to a loopback mock server so a request is
/// treated as a paid, non-local provider.
#[cfg(test)]
pub(crate) fn provider_client_resolving(host: &str, addr: SocketAddr) -> BistreResult<HttpClient> {
    let resolver = Arc::new(OverrideDnsResolver {
        host: host.to_owned(),
        addr,
    });
    build_hyper_client(provider_spec(resolver)).map_err(|_| err_internal("http_client_init"))
}

/// Builds a loopback-only client: no proxy, redirects refused, `timeout` per request.
pub(crate) fn loopback_client(connect: Duration, timeout: Duration) -> BistreResult<HttpClient> {
    build_hyper_client(ClientBuildSpec {
        resolver: Arc::new(SystemDnsResolver),
        policy: ClientPolicy {
            user_agent: None,
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            read_timeout: None,
            total_timeout: Some(timeout),
        },
        connect_timeout: connect,
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
    .map_err(|_| err_internal("loopback_client_init"))
}

/// Builds the public-web client: 30 s per read and 60 s per request.
pub(crate) fn public_web_client(resolver: Arc<dyn DnsResolver>) -> Result<HttpClient, HttpError> {
    build_hyper_client(ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            read_timeout: Some(Duration::from_secs(30)),
            total_timeout: Some(Duration::from_mins(1)),
        },
        connect_timeout: Duration::from_secs(10),
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
}

/// Builds the public-web client for streams that may stay silent: no read timeout, so each
/// request sets its own total timeout.
pub(crate) fn public_stream_client(
    resolver: Arc<dyn DnsResolver>,
) -> Result<HttpClient, HttpError> {
    build_hyper_client(ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            read_timeout: None,
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(10),
        tcp_keepalive: None,
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
}
