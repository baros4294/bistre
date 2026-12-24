//! `SyncBackend` port and shared URL/path normalization for remote snapshot sync.

use bistre_protocol::{BistreError, BistreResult, RemoteSyncManifest, is_loopback_url};
pub(crate) use bistre_protocol::{
    PutOutcome, PutPrecondition, RemoteObject, join_remote_key, normalize_remote_prefix,
};
use reqwest::StatusCode;

use crate::sync::archive::sync_err;
use crate::tool_spill::err_invalid;
use crate::{BoxFuture, http_clients::read_body_capped, sync::MANIFEST_OBJECT_NAME};

/// Parsed remote manifest alongside its optional HTTP `ETag` validator.
pub(crate) type RemoteManifestEntry = (RemoteSyncManifest, Option<String>);

/// Port implemented by remote object/file sync adapters (`WebDAV`, S3-compatible).
pub(crate) trait SyncBackend: Send + Sync {
    /// Verifies connectivity and credentials against the configured remote target.
    fn test_connection(&self) -> BoxFuture<'_, BistreResult<()>>;

    /// Reads an object under the configured prefix, returning `Ok(None)` when absent (`404`).
    fn get_object(
        &self,
        rel_key: &str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Option<RemoteObject>>>;

    /// Writes `bytes` to `rel_key` under the configured prefix with an optional CAS precondition.
    fn put_object(
        &self,
        rel_key: &str,
        bytes: Vec<u8>,
        content_type: &'static str,
        precondition: PutPrecondition,
    ) -> BoxFuture<'_, BistreResult<PutOutcome>>;

    /// Reads and parses `manifest.json` from the remote backend, or `Ok(None)` if not yet synced.
    fn get_manifest(&self) -> BoxFuture<'_, BistreResult<Option<RemoteManifestEntry>>> {
        Box::pin(async move {
            let Some(obj) = self
                .get_object(MANIFEST_OBJECT_NAME, crate::sync::MAX_MANIFEST_BYTES)
                .await?
            else {
                return Ok(None);
            };
            let manifest = serde_json::from_slice(&obj.bytes)
                .map_err(|_| sync_err("sync_manifest_invalid"))?;
            Ok(Some((manifest, obj.etag)))
        })
    }

    /// Serializes and uploads `manifest.json` to the remote backend with a CAS precondition.
    fn put_manifest(
        &self,
        manifest: &RemoteSyncManifest,
        precondition: PutPrecondition,
    ) -> BoxFuture<'_, BistreResult<PutOutcome>> {
        let encoded = serde_json::to_vec_pretty(manifest);
        Box::pin(async move {
            let body = encoded.map_err(|_| sync_err("sync_manifest_encode"))?;
            self.put_object(MANIFEST_OBJECT_NAME, body, "application/json", precondition)
                .await
        })
    }
}

/// Validates a remote sync endpoint URL: rejects embedded credentials and requires `https://`
/// except for explicit loopback hosts (`127.0.0.1`, `localhost`, `[::1]`).
pub(crate) fn validate_sync_endpoint(raw: &str) -> BistreResult<reqwest::Url> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(err_invalid("sync_endpoint_empty"));
    }
    let parsed = reqwest::Url::parse(trimmed).map_err(|_| err_invalid("sync_endpoint_invalid"))?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(err_invalid("sync_endpoint_embedded_creds"));
    }
    match parsed.scheme() {
        "https" => {}
        "http" if is_loopback_url(trimmed) => {}
        _ => {
            return Err(crate::tool_spill::err_blocked(
                "sync_endpoint_https_required",
            ));
        }
    }
    if parsed.host_str().is_none() {
        return Err(err_invalid("sync_endpoint_invalid"));
    }
    Ok(parsed)
}

/// Maps a non-success HTTP status code from a remote sync backend to a typed `BistreError`.
pub(crate) fn map_sync_http_status(status: StatusCode, op: &str) -> BistreError {
    if status == StatusCode::UNAUTHORIZED || status == StatusCode::FORBIDDEN {
        return crate::tool_spill::err_auth(format!("{op}_auth"));
    }
    crate::tool_spill::err_sync(format!("{op}_http_{}", status.as_u16()))
}

/// Appends non-empty slash-separated path segments from `joined` onto a cloned base URL.
pub(crate) fn append_path_segments(
    base: &reqwest::Url,
    joined: &str,
) -> BistreResult<reqwest::Url> {
    let mut url = base.clone();
    {
        let mut segs = url
            .path_segments_mut()
            .map_err(|()| err_invalid("sync_endpoint_invalid"))?;
        segs.pop_if_empty();
        segs.extend(joined.split('/').filter(|seg| !seg.is_empty()));
    }
    Ok(url)
}

/// Handles a remote sync `GET` response: maps `404` to `Ok(None)`, maps other non-success
/// statuses via [`map_sync_http_status`], extracts `ETag`, and reads the body with a hard size cap.
pub(crate) async fn read_sync_get_response(
    resp: reqwest::Response,
    max_bytes: usize,
    status_op: &str,
    read_err_detail: &'static str,
) -> BistreResult<Option<RemoteObject>> {
    let status = resp.status();
    if status == StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !status.is_success() {
        return Err(map_sync_http_status(status, status_op));
    }
    let etag = resp
        .headers()
        .get(reqwest::header::ETAG)
        .and_then(|v| match v.to_str() {
            Ok(raw) => Some(raw.trim())
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
            Err(_) => None,
        });
    let bytes = read_body_capped(
        resp,
        max_bytes,
        sync_err(read_err_detail),
        sync_err("sync_snapshot_too_large"),
    )
    .await?;
    Ok(Some(RemoteObject { bytes, etag }))
}

/// Evaluates a remote sync `PUT` response status, recognizing `412 Precondition Failed`
/// (and S3 `409 Conflict` when `allow_s3_conflict` is true) on conditional writes.
pub(crate) fn check_sync_conditional_put_response(
    status: StatusCode,
    op: &str,
    precondition: &PutPrecondition,
    allow_s3_conflict: bool,
) -> BistreResult<PutOutcome> {
    if status.is_success() {
        return Ok(PutOutcome::Written);
    }
    let is_conditional = !matches!(precondition, PutPrecondition::Unconditional);
    if is_conditional
        && (status == StatusCode::PRECONDITION_FAILED
            || (allow_s3_conflict && status == StatusCode::CONFLICT))
    {
        return Ok(PutOutcome::PreconditionFailed);
    }
    Err(map_sync_http_status(status, op))
}

/// Verifies an unconditional remote sync response status, delegating non-success codes to
/// [`map_sync_http_status`].
pub(crate) fn check_sync_put_response(status: StatusCode, op: &str) -> BistreResult<()> {
    check_sync_conditional_put_response(status, op, &PutPrecondition::Unconditional, false)?;
    Ok(())
}
