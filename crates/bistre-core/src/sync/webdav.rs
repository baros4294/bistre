//! `WebDAV` HTTP adapter implementing [`SyncBackend`] over `reqwest`.

use base64::Engine as _;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::header::{AUTHORIZATION, CONTENT_TYPE, HeaderValue};
use reqwest::{Method, StatusCode};
use zeroize::Zeroizing;

use crate::BoxFuture;
use crate::http_clients::{read_body_capped, sync_client};
use crate::sync::backend::{
    SyncBackend, join_remote_key, normalize_remote_prefix, validate_sync_endpoint,
};

/// `WebDAV` snapshot sync adapter using HTTP Basic authentication.
#[derive(Clone)]
pub(crate) struct WebDavBackend {
    client: reqwest::Client,
    base_url: reqwest::Url,
    prefix: String,
    auth_header: Option<Zeroizing<String>>,
}

impl std::fmt::Debug for WebDavBackend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WebDavBackend")
            .field("base_url", &self.base_url.as_str())
            .field("prefix", &self.prefix)
            .field("has_auth", &self.auth_header.is_some())
            .finish_non_exhaustive()
    }
}

impl WebDavBackend {
    pub(crate) fn new(
        endpoint: &str,
        remote_prefix: &str,
        username: &str,
        password: Option<&str>,
    ) -> BistreResult<Self> {
        let base_url = validate_sync_endpoint(endpoint)?;
        let prefix = normalize_remote_prefix(remote_prefix)?;
        let client = sync_client()?;
        let auth_header = build_basic_auth(username, password);
        Ok(Self {
            client,
            base_url,
            prefix,
            auth_header,
        })
    }

    fn object_url(&self, rel_key: &str) -> BistreResult<reqwest::Url> {
        let joined = join_remote_key(&self.prefix, rel_key)?;
        append_path_segments(&self.base_url, &joined)
    }

    fn collection_url(&self, rel_dir: &str) -> BistreResult<reqwest::Url> {
        let mut url = if rel_dir.is_empty() {
            self.base_url.clone()
        } else {
            append_path_segments(&self.base_url, rel_dir)?
        };
        if !url.path().ends_with('/') {
            let with_slash = format!("{}/", url.path());
            url.set_path(&with_slash);
        }
        Ok(url)
    }

    fn apply_auth(
        &self,
        builder: reqwest::RequestBuilder,
    ) -> BistreResult<reqwest::RequestBuilder> {
        if let Some(auth) = &self.auth_header {
            let val = HeaderValue::from_str(auth.as_str()).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_auth_header_invalid")
            })?;
            Ok(builder.header(AUTHORIZATION, val))
        } else {
            Ok(builder)
        }
    }

    async fn ensure_parent_collections(&self, rel_key: &str) -> BistreResult<()> {
        let joined = join_remote_key(&self.prefix, rel_key)?;
        let segments: Vec<&str> = joined.split('/').collect();
        if segments.len() <= 1 {
            return Ok(());
        }
        let mkcol = Method::from_bytes(b"MKCOL")
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "webdav_mkcol"))?;
        let mut current = String::new();
        for seg in segments.iter().take(segments.len().saturating_sub(1)) {
            if !current.is_empty() {
                current.push('/');
            }
            current.push_str(seg);
            let url = self.collection_url(&current)?;
            let req = self.apply_auth(self.client.request(mkcol.clone(), url))?;
            let resp = req.send().await.map_err(|_| {
                BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_mkcol_network")
            })?;
            let status = resp.status();
            // 201 Created, 405 Method Not Allowed (already exists), 301/409/200 are acceptable.
            if !status.is_success()
                && status != StatusCode::METHOD_NOT_ALLOWED
                && status != StatusCode::CONFLICT
            {
                return Err(map_webdav_status(status, "webdav_mkcol"));
            }
        }
        Ok(())
    }
}

impl SyncBackend for WebDavBackend {
    fn test_connection(&self) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            let propfind = Method::from_bytes(b"PROPFIND").map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "webdav_propfind")
            })?;
            let url = self.collection_url(&self.prefix)?;
            let req = self.apply_auth(self.client.request(propfind, url).header("Depth", "0"))?;
            let resp = req.send().await.map_err(|_| {
                BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_connect_failed")
            })?;
            let status = resp.status();
            if status.is_success() || status == StatusCode::NOT_FOUND {
                return Ok(());
            }
            // Some minimal WebDAV servers respond 405 to PROPFIND on root; fall back to OPTIONS.
            if status == StatusCode::METHOD_NOT_ALLOWED {
                let opt_url = self.collection_url("")?;
                let opt_req = self.apply_auth(self.client.request(Method::OPTIONS, opt_url))?;
                let opt_resp = opt_req.send().await.map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_connect_failed")
                })?;
                if opt_resp.status().is_success() {
                    return Ok(());
                }
                return Err(map_webdav_status(opt_resp.status(), "webdav_options"));
            }
            Err(map_webdav_status(status, "webdav_test"))
        })
    }

    fn get_object(
        &self,
        rel_key: &str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Option<Vec<u8>>>> {
        let rel_key = rel_key.to_owned();
        Box::pin(async move {
            let url = self.object_url(&rel_key)?;
            let req = self.apply_auth(self.client.get(url))?;
            let resp = req.send().await.map_err(|_| {
                BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_get_network")
            })?;
            let status = resp.status();
            if status == StatusCode::NOT_FOUND {
                return Ok(None);
            }
            if !status.is_success() {
                return Err(map_webdav_status(status, "webdav_get"));
            }
            let body = read_body_capped(
                resp,
                max_bytes,
                BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_get_read"),
                BistreError::with_detail(DiagnosticKey::SyncFailed, "sync_snapshot_too_large"),
            )
            .await?;
            Ok(Some(body))
        })
    }

    fn put_object(
        &self,
        rel_key: &str,
        bytes: Vec<u8>,
        content_type: &'static str,
    ) -> BoxFuture<'_, BistreResult<()>> {
        let rel_key = rel_key.to_owned();
        Box::pin(async move {
            self.ensure_parent_collections(&rel_key).await?;
            let url = self.object_url(&rel_key)?;
            let req = self.apply_auth(
                self.client
                    .put(url)
                    .header(CONTENT_TYPE, content_type)
                    .body(bytes),
            )?;
            let resp = req.send().await.map_err(|_| {
                BistreError::with_detail(DiagnosticKey::SyncFailed, "webdav_put_network")
            })?;
            if !resp.status().is_success() {
                return Err(map_webdav_status(resp.status(), "webdav_put"));
            }
            Ok(())
        })
    }
}

fn build_basic_auth(username: &str, password: Option<&str>) -> Option<Zeroizing<String>> {
    let user = username.trim();
    let pass = password.unwrap_or_default();
    if user.is_empty() && pass.is_empty() {
        return None;
    }
    let raw = Zeroizing::new(format!("{user}:{pass}"));
    let encoded = base64::engine::general_purpose::STANDARD.encode(raw.as_bytes());
    Some(Zeroizing::new(format!("Basic {encoded}")))
}

fn append_path_segments(base: &reqwest::Url, joined: &str) -> BistreResult<reqwest::Url> {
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

fn map_webdav_status(status: StatusCode, op: &str) -> BistreError {
    if status == StatusCode::UNAUTHORIZED || status == StatusCode::FORBIDDEN {
        return BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, format!("{op}_auth"));
    }
    BistreError::with_detail(
        DiagnosticKey::SyncFailed,
        format!("{op}_http_{}", status.as_u16()),
    )
}
