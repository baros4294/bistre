//! Encrypted cross-device snapshot sync over `WebDAV` and S3-compatible object storage.
//!
//! All encryption (Argon2id + XChaCha20-Poly1305), archive packaging, HTTP transport, and
//! conflict detection live in pure Rust; credentials and optional cached sync passphrases are
//! stored exclusively in `LocalSecretVault`.

pub(crate) mod archive;
pub(crate) mod backend;
pub(crate) mod engine_ops;
pub(crate) mod s3;
pub(crate) mod s3_sigv4;
pub(crate) mod service;
pub(crate) mod webdav;

#[cfg(test)]
mod tests;

/// Remote manifest object filename placed under the configured prefix.
pub(crate) const MANIFEST_OBJECT_NAME: &str = "manifest.json";
/// Current sync manifest and archive format version.
pub(crate) const SYNC_FORMAT_VERSION: u32 = 1;
/// Maximum remote manifest JSON size accepted (`256 KiB`).
pub(crate) const MAX_MANIFEST_BYTES: usize = 256 * 1024;
/// Maximum encrypted snapshot blob downloaded or uploaded (`256 MiB`).
pub(crate) const MAX_SNAPSHOT_BYTES: usize = 256 * 1024 * 1024;

pub(super) fn sync_failed(detail: impl Into<String>) -> bistre_protocol::BistreError {
    bistre_protocol::BistreError::with_detail(bistre_protocol::DiagnosticKey::SyncFailed, detail)
}

pub(super) fn map_sync_http_status(
    status: reqwest::StatusCode,
    op: &str,
) -> bistre_protocol::BistreError {
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        return bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::ProviderAuthFailed,
            format!("{op}_auth"),
        );
    }
    sync_failed(format!("{op}_http_{}", status.as_u16()))
}

pub(super) fn append_path_segments(
    base: &reqwest::Url,
    joined: &str,
) -> bistre_protocol::BistreResult<reqwest::Url> {
    let mut url = base.clone();
    {
        let mut segs = url.path_segments_mut().map_err(|()| {
            bistre_protocol::BistreError::with_detail(
                bistre_protocol::DiagnosticKey::InvalidInput,
                "sync_endpoint_invalid",
            )
        })?;
        segs.pop_if_empty();
        for seg in joined.split('/') {
            if !seg.is_empty() {
                segs.push(seg);
            }
        }
    }
    Ok(url)
}
