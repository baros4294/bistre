//! `SyncBackend` port and shared URL/path normalization for remote snapshot sync.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RemoteSyncManifest, is_loopback_url,
};

use crate::BoxFuture;
use crate::sync::MANIFEST_OBJECT_NAME;

/// Port implemented by remote object/file sync adapters (`WebDAV`, S3-compatible).
pub(crate) trait SyncBackend: Send + Sync {
    /// Verifies connectivity and credentials against the configured remote target.
    fn test_connection(&self) -> BoxFuture<'_, BistreResult<()>>;

    /// Reads an object under the configured prefix, returning `Ok(None)` when absent (`404`).
    fn get_object(
        &self,
        rel_key: &str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>>;

    /// Writes `bytes` to `rel_key` under the configured prefix.
    fn put_object(
        &self,
        rel_key: &str,
        bytes: Vec<u8>,
        content_type: &'static str,
    ) -> BoxFuture<'_, BistreResult<()>>;

    /// Reads and parses `manifest.json` from the remote backend, or `Ok(None)` if not yet synced.
    fn get_manifest(&self) -> BoxFuture<'_, BistreResult<Option<RemoteSyncManifest>>> {
        Box::pin(async move {
            let Some(raw) = self
                .get_object(MANIFEST_OBJECT_NAME, crate::sync::MAX_MANIFEST_BYTES)
                .await?
            else {
                return Ok(None);
            };
            let manifest: RemoteSyncManifest = serde_json::from_slice(&raw).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_manifest_invalid")
            })?;
            Ok(Some(manifest))
        })
    }

    /// Serializes and uploads `manifest.json` to the remote backend.
    fn put_manifest(&self, manifest: &RemoteSyncManifest) -> BoxFuture<'_, BistreResult<()>> {
        let encoded = serde_json::to_vec_pretty(manifest);
        Box::pin(async move {
            let body = encoded.map_err(|_| {
                BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_manifest_encode")
            })?;
            self.put_object(MANIFEST_OBJECT_NAME, body, "application/json")
                .await
        })
    }
}

/// Validates a remote sync endpoint URL: rejects embedded credentials and requires `https://`
/// except for explicit loopback hosts (`127.0.0.1`, `localhost`, `[::1]`).
pub(crate) fn validate_sync_endpoint(raw: &str) -> BistreResult<reqwest::Url> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "sync_endpoint_empty",
        ));
    }
    let parsed = reqwest::Url::parse(trimmed).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_endpoint_invalid")
    })?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "sync_endpoint_embedded_creds",
        ));
    }
    match parsed.scheme() {
        "https" => {}
        "http" if is_loopback_url(trimmed) => {}
        _ => {
            return Err(BistreError::with_detail(
                DiagnosticKey::NetworkDestinationBlocked,
                "sync_endpoint_https_required",
            ));
        }
    }
    if parsed.host_str().is_none() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "sync_endpoint_invalid",
        ));
    }
    Ok(parsed)
}

/// Normalizes a relative remote prefix (e.g. `"/bistre/sync/"` -> `"bistre/sync"`), rejecting
/// traversal segments (`..`) or control characters.
pub(crate) fn normalize_remote_prefix(raw: &str) -> BistreResult<String> {
    let trimmed = raw.trim().replace('\\', "/");
    let mut parts = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.chars().any(char::is_control) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "sync_prefix_invalid",
            ));
        }
        parts.push(seg);
    }
    Ok(parts.join("/"))
}

/// Joins an optional normalized prefix and a validated relative key (`manifest.json`, `snapshots/...`).
pub(crate) fn join_remote_key(prefix: &str, rel_key: &str) -> BistreResult<String> {
    let clean_rel = normalize_remote_prefix(rel_key)?;
    if clean_rel.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "sync_key_empty",
        ));
    }
    if prefix.is_empty() {
        Ok(clean_rel)
    } else {
        Ok(format!("{prefix}/{clean_rel}"))
    }
}
