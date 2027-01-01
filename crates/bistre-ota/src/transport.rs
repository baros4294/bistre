//! Narrow transport and host process traits decoupling `bistre-ota` from `bistre-core`.

use std::ffi::OsStr;
use std::path::{Path, PathBuf};

use bistre_protocol::BistreResult;
use bistre_protocol::url_parse::Url;
use bistre_runtime::BoxFuture;

/// Streaming byte response for OTA payload downloads.
pub trait OtaByteStream: Send {
    /// Declared `Content-Length` header if present.
    fn content_length(&self) -> Option<u64>;

    /// Reads the next chunk of bytes, returning `Ok(None)` on EOF.
    fn next_chunk(&mut self) -> BoxFuture<'_, Result<Option<Vec<u8>>, ()>>;
}

/// Hardened HTTP transport for OTA manifest, signature, and artifact fetches.
pub trait OtaHttpTransport: Send + Sync {
    /// Validates the initial feed or download URL (public HTTPS or loopback test HTTP).
    fn validate_initial_url(&self, url: &Url) -> BistreResult<()>;

    /// Performs a bounded GET returning up to `max_bytes`.
    fn fetch_bytes<'a>(
        &'a self,
        url: &'a str,
        accept: Option<&'a str>,
        max_bytes: usize,
        connect_detail: &'static str,
        read_detail: &'static str,
        non_success_is_sig_invalid: bool,
    ) -> BoxFuture<'a, BistreResult<Vec<u8>>>;

    /// Opens a streaming GET response for an OTA payload artifact.
    fn open_download<'a>(
        &'a self,
        url: &'a str,
    ) -> BoxFuture<'a, BistreResult<Box<dyn OtaByteStream>>>;
}

/// Narrow OS process launcher interface used by [`crate::ota_install`].
pub trait OtaProcessHost: Send + Sync {
    /// Spawns `exe` detached from the current process group/console.
    fn spawn_detached(&self, exe: &Path, args: &[&OsStr]) -> std::io::Result<()>;

    /// Resolves a trusted system binary (such as `sh`) from fixed system paths.
    fn resolve_trusted_system_exe(&self, name: &str) -> Option<PathBuf>;

    /// Searches `PATH` for an executable `name`.
    fn find_on_path(&self, name: &str) -> Option<PathBuf>;

    /// Probes `dnf --version` stdout when detecting DNF4 vs DNF5 on Linux.
    fn probe_dnf_version(&self) -> Option<String>;
}

pub use bistre_protocol::StagedInstall;
