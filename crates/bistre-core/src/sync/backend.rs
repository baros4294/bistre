//! `SyncBackend` port and shared URL/path normalization for remote snapshot sync.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RemoteSyncManifest, is_loopback_url,
};
use reqwest::StatusCode;

use crate::BoxFuture;
use crate::http_clients::read_body_capped;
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

/// Maps a non-success HTTP status code from a remote sync backend to a typed `BistreError`.
pub(crate) fn map_sync_http_status(status: StatusCode, op: &str) -> BistreError {
    if status == StatusCode::UNAUTHORIZED || status == StatusCode::FORBIDDEN {
        return BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, format!("{op}_auth"));
    }
    BistreError::with_detail(
        DiagnosticKey::SyncFailed,
        format!("{op}_http_{}", status.as_u16()),
    )
}

/// Appends non-empty slash-separated path segments from `joined` onto a cloned base URL.
pub(crate) fn append_path_segments(
    base: &reqwest::Url,
    joined: &str,
) -> BistreResult<reqwest::Url> {
    let mut url = base.clone();
    {
        let mut segs = url.path_segments_mut().map_err(|()| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_endpoint_invalid")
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

/// Handles a remote sync `GET` response: maps `404` to `Ok(None)`, maps other non-success
/// statuses via [`map_sync_http_status`], and reads the body with a hard size cap.
pub(crate) async fn read_sync_get_response(
    resp: reqwest::Response,
    max_bytes: usize,
    status_op: &str,
    read_err_detail: &str,
) -> BistreResult<Option<Vec<u8>>> {
    let status = resp.status();
    if status == StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !status.is_success() {
        return Err(map_sync_http_status(status, status_op));
    }
    let body = read_body_capped(
        resp,
        max_bytes,
        BistreError::with_detail(DiagnosticKey::SyncFailed, read_err_detail),
        BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_snapshot_too_large"),
    )
    .await?;
    Ok(Some(body))
}

/// Verifies a remote sync `PUT` response status, delegating non-success codes to [`map_sync_http_status`].
pub(crate) fn check_sync_put_response(status: StatusCode, op: &str) -> BistreResult<()> {
    if status.is_success() {
        return Ok(());
    }
    Err(map_sync_http_status(status, op))
}
