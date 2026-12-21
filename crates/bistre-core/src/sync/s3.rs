//! S3-compatible HTTP adapter implementing [`SyncBackend`] using AWS Signature V4.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::StatusCode;
use reqwest::header::CONTENT_TYPE;
use zeroize::Zeroizing;

use crate::BoxFuture;
use crate::http_clients::{read_body_capped, sync_client};
use crate::sync::backend::{
    SyncBackend, join_remote_key, normalize_remote_prefix, validate_sync_endpoint,
};
use crate::sync::s3_sigv4::sign_s3_headers;

/// Path-style S3-compatible object storage adapter (AWS S3, `MinIO`, Cloudflare R2, Backblaze B2).
#[derive(Clone)]
pub(crate) struct S3Backend {
    client: reqwest::Client,
    endpoint: reqwest::Url,
    bucket: String,
    region: String,
    prefix: String,
    access_key: String,
    secret_key: Zeroizing<String>,
}

impl std::fmt::Debug for S3Backend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("S3Backend")
            .field("endpoint", &self.endpoint.as_str())
            .field("bucket", &self.bucket)
            .field("region", &self.region)
            .field("prefix", &self.prefix)
            .finish_non_exhaustive()
    }
}

impl S3Backend {
    pub(crate) fn new(
        endpoint: &str,
        bucket: &str,
        region: &str,
        remote_prefix: &str,
        access_key: &str,
        secret_key: &str,
    ) -> BistreResult<Self> {
        let endpoint = validate_sync_endpoint(endpoint)?;
        let clean_bucket = bucket.trim();
        if clean_bucket.is_empty()
            || clean_bucket.contains('/')
            || clean_bucket.contains("..")
            || clean_bucket.chars().any(char::is_control)
        {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "sync_s3_bucket_invalid",
            ));
        }
        let clean_access = access_key.trim();
        if clean_access.is_empty() || secret_key.trim().is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderAuthFailed,
                "sync_s3_credentials_missing",
            ));
        }
        let clean_region = region.trim();
        let region = if clean_region.is_empty() {
            "us-east-1".to_owned()
        } else {
            clean_region.to_owned()
        };
        let prefix = normalize_remote_prefix(remote_prefix)?;
        let client = sync_client()?;
        Ok(Self {
            client,
            endpoint,
            bucket: clean_bucket.to_owned(),
            region,
            prefix,
            access_key: clean_access.to_owned(),
            secret_key: Zeroizing::new(secret_key.trim().to_owned()),
        })
    }

    fn bucket_url(&self) -> BistreResult<reqwest::Url> {
        let mut url = self.endpoint.clone();
        {
            let mut segs = url.path_segments_mut().map_err(|()| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_endpoint_invalid")
            })?;
            segs.pop_if_empty();
            segs.push(&self.bucket);
        }
        Ok(url)
    }

    fn object_url(&self, rel_key: &str) -> BistreResult<reqwest::Url> {
        let joined = join_remote_key(&self.prefix, rel_key)?;
        let mut url = self.bucket_url()?;
        {
            let mut segs = url.path_segments_mut().map_err(|()| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "sync_endpoint_invalid")
            })?;
            for seg in joined.split('/') {
                if !seg.is_empty() {
                    segs.push(seg);
                }
            }
        }
        Ok(url)
    }
}

impl SyncBackend for S3Backend {
    fn test_connection(&self) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            let url = self.bucket_url()?;
            let headers = sign_s3_headers(
                "HEAD",
                &url,
                &self.region,
                &self.access_key,
                self.secret_key.as_str(),
                &[],
            )?;
            let resp = self
                .client
                .head(url)
                .headers(headers)
                .send()
                .await
                .map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::SyncFailed, "s3_connect_failed")
                })?;
            let status = resp.status();
            if status.is_success() {
                return Ok(());
            }
            Err(map_s3_status(status, "s3_head_bucket"))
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
            let headers = sign_s3_headers(
                "GET",
                &url,
                &self.region,
                &self.access_key,
                self.secret_key.as_str(),
                &[],
            )?;
            let resp = self
                .client
                .get(url)
                .headers(headers)
                .send()
                .await
                .map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::SyncFailed, "s3_get_network")
                })?;
            let status = resp.status();
            if status == StatusCode::NOT_FOUND {
                return Ok(None);
            }
            if !status.is_success() {
                return Err(map_s3_status(status, "s3_get"));
            }
            let body = read_body_capped(
                resp,
                max_bytes,
                BistreError::with_detail(DiagnosticKey::SyncFailed, "s3_get_read"),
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
            let url = self.object_url(&rel_key)?;
            let headers = sign_s3_headers(
                "PUT",
                &url,
                &self.region,
                &self.access_key,
                self.secret_key.as_str(),
                &bytes,
            )?;
            let resp = self
                .client
                .put(url)
                .headers(headers)
                .header(CONTENT_TYPE, content_type)
                .body(bytes)
                .send()
                .await
                .map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::SyncFailed, "s3_put_network")
                })?;
            if !resp.status().is_success() {
                return Err(map_s3_status(resp.status(), "s3_put"));
            }
            Ok(())
        })
    }
}

fn map_s3_status(status: StatusCode, op: &str) -> BistreError {
    if status == StatusCode::UNAUTHORIZED || status == StatusCode::FORBIDDEN {
        return BistreError::with_detail(DiagnosticKey::ProviderAuthFailed, format!("{op}_auth"));
    }
    BistreError::with_detail(
        DiagnosticKey::SyncFailed,
        format!("{op}_http_{}", status.as_u16()),
    )
}
