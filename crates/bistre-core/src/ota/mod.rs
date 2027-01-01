//! Thin `bistre-core` adapter over the standalone `bistre-ota` crate.
//!
//! Wires `HttpClient` to [`bistre_ota::OtaHttpTransport`] and `process_util` to
//! [`bistre_ota::OtaProcessHost`] while keeping all manifest, verification, staging,
//! and installer logic in `crates/bistre-ota`.

use std::ffi::OsStr;
use std::path::{Path, PathBuf};
#[cfg(feature = "desktop-host")]
use std::time::Duration;

use bistre_ota::{OtaByteStream, OtaHttpTransport, OtaProcessHost};
use bistre_protocol::url_parse::Url;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_runtime::BoxFuture;
use bistre_runtime::errors::err_ota_check;

use bistre_platform::http_clients::{
    HttpClient, HttpResponse, read_body_capped, validate_ota_initial_url,
};
use bistre_platform::http_types::ACCEPT;

pub(crate) use bistre_ota::*;

struct CoreOtaStream(HttpResponse);

impl OtaByteStream for CoreOtaStream {
    fn content_length(&self) -> Option<u64> {
        self.0.content_length()
    }

    fn next_chunk(&mut self) -> BoxFuture<'_, Result<Option<Vec<u8>>, ()>> {
        Box::pin(async move {
            match self.0.chunk().await {
                Ok(Some(bytes)) => Ok(Some(bytes.to_vec())),
                Ok(None) => Ok(None),
                Err(_) => Err(()),
            }
        })
    }
}

pub(crate) struct CoreOtaHttp(pub(crate) HttpClient);

impl OtaHttpTransport for CoreOtaHttp {
    fn validate_initial_url(&self, url: &Url) -> BistreResult<()> {
        validate_ota_initial_url(url).map_err(err_ota_check)
    }

    fn fetch_bytes<'a>(
        &'a self,
        url: &'a str,
        accept: Option<&'a str>,
        max_bytes: usize,
        connect_detail: &'static str,
        read_detail: &'static str,
        non_success_is_sig_invalid: bool,
    ) -> BoxFuture<'a, BistreResult<Vec<u8>>> {
        Box::pin(async move {
            let mut req = self.0.get(url);
            if let Some(accept_val) = accept {
                req = req.header(ACCEPT, accept_val);
            }
            let resp = req
                .send()
                .await
                .map_err(|_| err_ota_check(connect_detail))?;
            if !resp.status().is_success() {
                return Err(if non_success_is_sig_invalid {
                    BistreError::new(DiagnosticKey::CryptoSignatureInvalid)
                } else {
                    err_ota_check(format!("http_{}", resp.status().as_u16()))
                });
            }
            read_body_capped(
                resp,
                max_bytes,
                err_ota_check(read_detail),
                err_ota_check("body_too_large"),
            )
            .await
        })
    }

    fn open_download<'a>(
        &'a self,
        url: &'a str,
    ) -> BoxFuture<'a, BistreResult<Box<dyn OtaByteStream>>> {
        Box::pin(async move {
            let resp = self
                .0
                .get(url)
                .send()
                .await
                .map_err(|_| err_ota_check("download"))?;
            if !resp.status().is_success() {
                return Err(err_ota_check(format!(
                    "download_http_{}",
                    resp.status().as_u16()
                )));
            }
            Ok(Box::new(CoreOtaStream(resp)) as Box<dyn OtaByteStream>)
        })
    }
}

/// Process launcher adapter delegating `bistre-ota` install helpers to `bistre_platform::process_util`.
pub(crate) struct CoreOtaProcessHost;

impl OtaProcessHost for CoreOtaProcessHost {
    #[cfg(feature = "desktop-host")]
    fn spawn_detached(&self, exe: &Path, args: &[&OsStr]) -> std::io::Result<()> {
        bistre_platform::process_util::spawn_detached(exe, args)
    }

    #[cfg(not(feature = "desktop-host"))]
    fn spawn_detached(&self, _exe: &Path, _args: &[&OsStr]) -> std::io::Result<()> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "detached process spawn unavailable on non-desktop hosts",
        ))
    }

    #[cfg(feature = "desktop-host")]
    fn resolve_trusted_system_exe(&self, name: &str) -> Option<PathBuf> {
        bistre_platform::process_util::resolve_trusted_system_exe(name)
    }

    #[cfg(not(feature = "desktop-host"))]
    fn resolve_trusted_system_exe(&self, _name: &str) -> Option<PathBuf> {
        None
    }

    #[cfg(feature = "desktop-host")]
    fn find_on_path(&self, name: &str) -> Option<PathBuf> {
        bistre_platform::process_util::find_on_path(name)
    }

    #[cfg(not(feature = "desktop-host"))]
    fn find_on_path(&self, _name: &str) -> Option<PathBuf> {
        None
    }

    #[cfg(feature = "desktop-host")]
    fn probe_dnf_version(&self) -> Option<String> {
        let mut cmd = bistre_platform::process_util::no_window_command("dnf");
        cmd.arg("--version");
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return None;
        };
        let out = match handle.block_on(bistre_platform::process_util::run_bounded(
            cmd,
            Duration::from_secs(5),
        )) {
            Ok(out) => out,
            Err(err) => {
                tracing::debug!(error = %err, "dnf --version probe failed");
                return None;
            }
        };
        Some(String::from_utf8_lossy(&out.stdout).into_owned())
    }

    #[cfg(not(feature = "desktop-host"))]
    fn probe_dnf_version(&self) -> Option<String> {
        None
    }
}

#[cfg(test)]
pub(super) fn require_secure_url<'a>(raw: &'a str, detail: &'static str) -> BistreResult<&'a str> {
    let url = raw.trim();
    let parsed = Url::parse(url).map_err(|_| err_ota_check(detail))?;
    validate_ota_initial_url(&parsed).map_err(|_| err_ota_check(detail))?;
    Ok(url)
}

#[cfg(test)]
#[path = "ota_tests.rs"]
pub(crate) mod tests;
