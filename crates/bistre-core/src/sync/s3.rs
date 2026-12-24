//! S3-compatible HTTP adapter implementing [`SyncBackend`] using AWS Signature V4.

use bistre_protocol::BistreResult;
use reqwest::header::CONTENT_TYPE;
use zeroize::Zeroizing;

use crate::sync::archive::sync_err;
use crate::sync::backend::{
    PutOutcome, PutPrecondition, RemoteObject, SyncBackend, append_path_segments,
    check_sync_conditional_put_response, check_sync_put_response, join_remote_key,
    normalize_remote_prefix, read_sync_get_response, validate_sync_endpoint,
};
use crate::sync::s3_sigv4::sign_s3_headers;
use crate::{BoxFuture, http_clients::sync_client};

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
            return Err(crate::tool_spill::err_invalid("sync_s3_bucket_invalid"));
        }
        let clean_access = access_key.trim();
        if clean_access.is_empty() || secret_key.trim().is_empty() {
            return Err(crate::tool_spill::err_auth("sync_s3_credentials_missing"));
        }
        let clean_region = region.trim();
        let region = if clean_region.is_empty() {
            "us-east-1"
        } else {
            clean_region
        }
        .to_owned();
        Ok(Self {
            client: sync_client()?,
            endpoint,
            bucket: clean_bucket.to_owned(),
            region,
            prefix: normalize_remote_prefix(remote_prefix)?,
            access_key: clean_access.to_owned(),
            secret_key: Zeroizing::new(secret_key.trim().to_owned()),
        })
    }

    fn bucket_url(&self) -> BistreResult<reqwest::Url> {
        append_path_segments(&self.endpoint, &self.bucket)
    }

    fn object_url(&self, rel_key: &str) -> BistreResult<reqwest::Url> {
        append_path_segments(
            &self.bucket_url()?,
            &join_remote_key(&self.prefix, rel_key)?,
        )
    }

    fn sign(
        &self,
        method: &str,
        url: &reqwest::Url,
        body: &[u8],
        extra_headers: &[(&str, &str)],
    ) -> BistreResult<reqwest::header::HeaderMap> {
        sign_s3_headers(
            method,
            url,
            (&self.region, &self.access_key, self.secret_key.as_str()),
            body,
            extra_headers,
        )
    }
}

impl SyncBackend for S3Backend {
    fn test_connection(&self) -> BoxFuture<'_, BistreResult<()>> {
        Box::pin(async move {
            let url = self.bucket_url()?;
            let headers = self.sign("HEAD", &url, &[], &[])?;
            let resp = self
                .client
                .head(url)
                .headers(headers)
                .send()
                .await
                .map_err(|_| sync_err("s3_connect_failed"))?;
            check_sync_put_response(resp.status(), "s3_head_bucket")
        })
    }

    fn get_object(
        &self,
        rel_key: &str,
        max_bytes: usize,
    ) -> BoxFuture<'_, BistreResult<Option<RemoteObject>>> {
        let rel_key = rel_key.to_owned();
        Box::pin(async move {
            let url = self.object_url(&rel_key)?;
            let headers = self.sign("GET", &url, &[], &[])?;
            let resp = self
                .client
                .get(url)
                .headers(headers)
                .send()
                .await
                .map_err(|_| sync_err("s3_get_network"))?;
            read_sync_get_response(resp, max_bytes, "s3_get", "s3_get_read").await
        })
    }

    fn put_object(
        &self,
        rel_key: &str,
        bytes: Vec<u8>,
        content_type: &'static str,
        precondition: PutPrecondition,
    ) -> BoxFuture<'_, BistreResult<PutOutcome>> {
        let rel_key = rel_key.to_owned();
        Box::pin(async move {
            let url = self.object_url(&rel_key)?;
            let extra = precondition.header_pair();
            let extra_slice = extra.as_slice();
            let headers = self.sign("PUT", &url, &bytes, extra_slice)?;
            let resp = self
                .client
                .put(url)
                .headers(headers)
                .header(CONTENT_TYPE, content_type)
                .body(bytes)
                .send()
                .await
                .map_err(|_| sync_err("s3_put_network"))?;
            check_sync_conditional_put_response(resp.status(), "s3_put", &precondition, true)
        })
    }
}
