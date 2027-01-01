//! OTA URL validation, redirect policy enforcement, and hardened OTA client builder.

#[cfg(feature = "desktop-host")]
use std::sync::Arc;
#[cfg(feature = "desktop-host")]
use std::time::Duration;

#[cfg(feature = "desktop-host")]
use bistre_protocol::BistreResult;

use bistre_protocol::url_parse::Url;
#[cfg(feature = "desktop-host")]
use bistre_runtime::errors::err_internal;

#[cfg(feature = "desktop-host")]
use super::USER_AGENT;
#[cfg(feature = "desktop-host")]
use super::client::{ClientBuildSpec, ClientPolicy, HttpClient, RedirectPolicy, build_http_client};

/// Most redirects an OTA feed or artifact request follows.
pub(crate) const MAX_OTA_REDIRECTS: usize = 6;

/// Validates an initial OTA feed or artifact URL before issuing a request.
/// Accepts public `https://` URLs and loopback `http://` test feeds; refuses RFC1918,
/// link-local, loopback `https://`, embedded credentials, and non-HTTP(S) schemes.
#[cfg(feature = "desktop-host")]
pub fn validate_ota_initial_url(url: &Url) -> Result<(), &'static str> {
    if !url.username().is_empty() || url.password().is_some() {
        return Err("ota_embedded_credentials");
    }
    match url.scheme() {
        "https" => {
            if crate::ssrf::validate_public_url_host(url).is_ok() {
                Ok(())
            } else {
                Err("ota_non_public_host")
            }
        }
        "http" => {
            if crate::net::is_loopback_url(url.as_str()) {
                Ok(())
            } else {
                Err("ota_insecure_http")
            }
        }
        _ => Err("ota_invalid_scheme"),
    }
}

/// Validates one OTA redirect hop from `origin` to `target`.
pub(crate) fn validate_ota_redirect(
    origin: &Url,
    target: &Url,
    hop_count: usize,
) -> Result<(), &'static str> {
    if hop_count >= MAX_OTA_REDIRECTS {
        return Err("too many OTA redirects");
    }
    if !target.username().is_empty() || target.password().is_some() {
        return Err("ota redirect credentials refused");
    }
    if origin.scheme() == "https" {
        if target.scheme() != "https" {
            return Err("ota https downgrade refused");
        }
        if crate::ssrf::validate_public_url_host(target).is_err() {
            return Err("ota non-public redirect refused");
        }
        return Ok(());
    }
    if origin.scheme() == "http" && crate::net::is_loopback_url(origin.as_str()) {
        if target.scheme() == "https" && crate::ssrf::validate_public_url_host(target).is_ok() {
            return Ok(());
        }
        if target.scheme() == "http" && crate::net::is_loopback_url(target.as_str()) {
            return Ok(());
        }
    }
    Err("insecure OTA redirect")
}

/// Builds the hardened OTA client: credential-free, no proxy, public-only DNS resolver,
/// and strict redirect validation rejecting downgrades, loopback, and RFC1918 targets.
#[cfg(feature = "desktop-host")]
pub fn ota_client() -> BistreResult<HttpClient> {
    build_http_client(ClientBuildSpec {
        resolver: Some(Arc::new(crate::ssrf::PublicOnlyDnsResolver::ota())),
        policy: ClientPolicy {
            user_agent: Some(USER_AGENT),
            redirect_policy: RedirectPolicy::Ota,
            use_env_proxy: false,
            #[cfg(windows)]
            require_public_ip: true,
            read_timeout: Some(Duration::from_mins(1)),
            total_timeout: None,
        },
        connect_timeout: Duration::from_secs(15),
        #[cfg(target_os = "linux")]
        tcp_keepalive: None,
        #[cfg(target_os = "linux")]
        pool_idle_timeout: Some(Duration::from_mins(1)),
    })
    .map_err(|_| err_internal("ota_client_init"))
}
