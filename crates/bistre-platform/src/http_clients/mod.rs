//! The only place that builds OS-native HTTP clients (`clippy.toml` bans direct builders elsewhere).
//!
//! Four policies exist, each built lazily per engine:
//! - **provider**: the shared provider client (OS trust store, keepalive, no socket read timeout;
//!   streaming enforces [`StreamIdleTracker`] and control-plane calls set explicit request timeouts),
//!   wrapped in a generation-tracked [`SwappableHttpPool`] so OS sleep/wake evicts stale sockets.
//!   It follows **no** redirects: a cross-host redirect would carry `x-api-key` /
//!   `x-goog-api-key` and, for 307/308, the request body.
//! - **OTA**: update feeds and artifacts; credential-free, no proxy, public-only DNS
//!   resolution, and at most [`MAX_OTA_REDIRECTS`] redirects rejecting HTTPS->HTTP downgrades,
//!   loopback, and RFC1918 / non-public targets.
//! - **loopback**: local MCP servers and local-server discovery (no proxy, no redirects).
//! - **public web**: model-directed fetches through `PublicWebTransport` (public-IP pinning).

#[cfg(target_os = "android")]
mod android_jni_bridge;
#[cfg(target_os = "android")]
mod android_tls;
mod client;
#[cfg(target_os = "linux")]
mod curl_consts;
#[cfg(target_os = "linux")]
mod curl_easy;
#[cfg(target_os = "linux")]
mod curl_ffi;
#[cfg(target_os = "linux")]
mod curl_tls;
mod dns;
#[cfg(any(target_os = "android", test))]
pub(crate) mod jni_raw;
#[cfg(any(target_os = "android", test))]
mod jni_raw_types;
mod ota;
mod pool;
mod response;
#[cfg(target_os = "android")]
mod transport_android;
#[cfg(target_os = "linux")]
mod transport_linux;
#[cfg(windows)]
mod transport_windows;
#[cfg(windows)]
mod winhttp_async;
#[cfg(any(windows, test))]
mod winhttp_async_state;
#[cfg(windows)]
mod winhttp_ffi;
#[cfg(any(windows, test))]
mod winhttp_ws;
#[cfg(windows)]
mod winhttp_ws_async;
#[cfg(any(windows, test))]
mod winhttp_ws_state;

#[cfg(test)]
mod tests;

#[cfg(any(test, feature = "test-support"))]
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::BistreResult;

use bistre_runtime::errors::err_internal;

#[cfg(target_os = "android")]
pub use android_jni_bridge::{
    android_jstring_to_string, register_android_class_loader, register_android_jvm,
};
#[cfg(target_os = "android")]
pub use android_tls::{AndroidTlsChannels, connect_tls_channels};
pub use client::{HttpClient, HttpError, HttpRequestBuilder};
#[cfg(target_os = "linux")]
pub use curl_tls::{PlatformTlsStream, connect_tls_stream};
pub use dns::{BoxError, DnsAddrs, DnsResolver, DnsResolving};
#[cfg(feature = "desktop-host")]
pub use ota::{ota_client, validate_ota_initial_url};
#[cfg(test)]
pub(crate) use pool::http_pool_generation;
pub use pool::{SwappableHttpPool, evict_idle_http_pools, shared_provider_client};
pub use response::{HttpResponse, read_body_capped};
#[cfg(windows)]
pub use winhttp_ws::{WinHttpWsSession, WsFrameEvent, connect_winhttp_ws};

use client::{ClientBuildSpec, ClientPolicy, RedirectPolicy, build_http_client};
#[cfg(any(test, feature = "test-support"))]
use dns::OverrideDnsResolver;

pub(super) const USER_AGENT: &str = concat!("Bistre/", env!("CARGO_PKG_VERSION"));

fn provider_spec(resolver: Option<Arc<dyn DnsResolver>>) -> ClientBuildSpec {
    ClientBuildSpec {
        resolver,
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: true,
            #[cfg(windows)]
            require_public_ip: false,
            read_timeout: None,
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(15),
        #[cfg(target_os = "linux")]
        tcp_keepalive: Some(Duration::from_secs(15)),
        #[cfg(target_os = "linux")]
        pool_idle_timeout: Some(Duration::from_mins(1)),
    }
}

/// Builds a fresh provider client. Streaming timeouts are enforced solely by `StreamIdleTracker`;
/// non-streaming control-plane calls apply explicit per-request timeouts.
pub fn provider_client() -> BistreResult<HttpClient> {
    build_http_client(provider_spec(None)).map_err(|_| err_internal("http_client_init"))
}

/// The provider client for tests, resolving `host` to a loopback mock server so a request is
/// treated as a paid, non-local provider.
#[cfg(any(test, feature = "test-support"))]
pub fn provider_client_resolving(host: &str, addr: SocketAddr) -> BistreResult<HttpClient> {
    let resolver = Arc::new(OverrideDnsResolver {
        host: host.to_owned(),
        addr,
    });
    build_http_client(provider_spec(Some(resolver))).map_err(|_| err_internal("http_client_init"))
}

/// Builds a loopback-only client: no proxy, redirects refused, `timeout` per request.
pub fn loopback_client(connect: Duration, timeout: Duration) -> BistreResult<HttpClient> {
    build_http_client(ClientBuildSpec {
        resolver: None,
        policy: ClientPolicy {
            user_agent: None,
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            #[cfg(windows)]
            require_public_ip: false,
            read_timeout: None,
            total_timeout: Some(timeout),
        },
        connect_timeout: connect,
        #[cfg(target_os = "linux")]
        tcp_keepalive: None,
        #[cfg(target_os = "linux")]
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
    .map_err(|_| err_internal("loopback_client_init"))
}

/// Builds the public-web client: 30 s per read and 60 s per request.
pub fn public_web_client(resolver: Arc<dyn DnsResolver>) -> Result<HttpClient, HttpError> {
    build_http_client(ClientBuildSpec {
        resolver: Some(resolver),
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            #[cfg(windows)]
            require_public_ip: true,
            read_timeout: Some(Duration::from_secs(30)),
            total_timeout: Some(Duration::from_mins(1)),
        },
        connect_timeout: Duration::from_secs(10),
        #[cfg(target_os = "linux")]
        tcp_keepalive: None,
        #[cfg(target_os = "linux")]
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
}

/// Builds the public-web client for streams that may stay silent: no read timeout, so each
/// request sets its own total timeout.
pub fn public_stream_client(resolver: Arc<dyn DnsResolver>) -> Result<HttpClient, HttpError> {
    build_http_client(ClientBuildSpec {
        resolver: Some(resolver),
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::None,
            use_env_proxy: false,
            #[cfg(windows)]
            require_public_ip: true,
            read_timeout: None,
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(10),
        #[cfg(target_os = "linux")]
        tcp_keepalive: None,
        #[cfg(target_os = "linux")]
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
}
