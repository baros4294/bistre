//! Provider file uploads for attachments (split out of `attachments.rs`).

use crate::attachments::{
    GEMINI_POLL_MAX_WAIT, GEMINI_URI_TTL_MS, REMOTE_FILE_TTL_MS, gemini_needs_files_api,
    inline_byte_limit_for_attachment, lookup_remote_cache, parse_node_attachments,
    read_attachment_base64_for_dialect, remote_file_cache_key, resolve_blob_path,
    store_remote_cache,
};
use crate::credentials::apply_auth_header;
use crate::media::attachment_multipart::{
    build_gemini_multipart_upload, build_provider_files_multipart_upload,
};
pub(crate) use crate::remote_cleanup::DurablePreuploadCtx;
use crate::remote_cleanup::track_ephemeral_upload;
use bistre_protocol::{BistreResult, NodeRole, ProviderDialect, StoredAttachment};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::path::Path;
use std::pin::Pin;
use std::task::Poll;
use std::time::{Duration, Instant};
use tokio::sync::Semaphore;

const MAX_CONCURRENT_UPLOADS: usize = 4;

/// Polls all futures concurrently in-place (supporting borrowed lifetimes) and returns outputs
/// in original input order. Dropping the returned future immediately cancels all pending work.
pub(crate) async fn join_all_ordered<F: Future>(
    futs: impl IntoIterator<Item = F>,
) -> Vec<F::Output> {
    let mut pending: Vec<Option<Pin<Box<F>>>> =
        futs.into_iter().map(|f| Some(Box::pin(f))).collect();
    let mut results: Vec<Option<F::Output>> = (0..pending.len()).map(|_| None).collect();
    let mut remaining = pending.len();
    std::future::poll_fn(|cx| {
        for (slot, out) in pending.iter_mut().zip(results.iter_mut()) {
            if let Some(fut) = slot
                && let Poll::Ready(val) = fut.as_mut().poll(cx)
            {
                *slot = None;
                *out = Some(val);
                remaining -= 1;
            }
        }
        if remaining == 0 {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
    results.into_iter().flatten().collect()
}

/// Resolved delivery strategy for an Anthropic image attachment after enforcing Anthropic's
/// `5 MiB` inline base64 ceiling (`ANTHROPIC_MAX_INLINE_IMAGE_BYTES`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AnthropicImageDelivery {
    InlineBase64(String),
    RemoteFileId(String),
}

/// Pre-uploaded remote file references (`blake3_hex -> uri_or_file_id`) plus ephemeral file IDs
/// uploaded when an attachment exceeds its inline cap under `store: false`.
#[derive(Debug, Default, Clone)]
pub struct UploadedAttachmentRefs {
    pub refs: HashMap<String, String>,
    pub ephemeral_ids: Vec<(ProviderDialect, String)>,
}

const FILES_API_REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
const FILES_API_POLL_TIMEOUT: Duration = Duration::from_secs(15);

async fn post_multipart_json(
    client: &crate::http_clients::HttpClient,
    url: &str,
    headers: http::HeaderMap,
    body: Vec<u8>,
    label: &str,
) -> Option<Value> {
    let resp = match client
        .post(url)
        .headers(headers)
        .body(body)
        .timeout(FILES_API_REQUEST_TIMEOUT)
        .send()
        .await
    {
        Ok(r) if r.status().is_success() => r,
        Ok(r) => {
            tracing::warn!(
                status = r.status().as_u16(),
                label,
                "files api upload failed"
            );
            return None;
        }
        Err(err) => {
            tracing::warn!(%err, label, "files api upload not sent");
            return None;
        }
    };
    let read_res = match tokio::time::timeout(
        FILES_API_REQUEST_TIMEOUT,
        crate::http_clients::read_body_capped(
            resp,
            4 * 1024 * 1024,
            crate::tool_spill::err_provider("files_api_read"),
            crate::tool_spill::err_provider("files_api_too_large"),
        ),
    )
    .await
    {
        Ok(res) => res,
        Err(_) => Err(crate::tool_spill::err_provider("files_api_timeout")),
    };
    let bytes = crate::events::ok_or_log(read_res, |err| {
        tracing::warn!(%err, label, "files api reply unreadable");
    })?;
    let text = crate::events::ok_or_log(std::str::from_utf8(&bytes), |err| {
        tracing::warn!(%err, label, "files api reply unreadable");
    })?;
    crate::events::ok_or_log(serde_json::from_str::<Value>(text), |err| {
        tracing::warn!(%err, label, "files api reply unreadable");
    })
}

/// Uploads a file via the Google Gemini Files API, polls until `ACTIVE`, and caches `file.uri`.
pub async fn gemini_upload_file(
    client: &crate::http_clients::HttpClient,
    base: &str,
    api_key: &str,
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<String> {
    let ctx = DurablePreuploadCtx::standalone(
        client,
        ProviderDialect::GoogleGemini,
        base,
        api_key,
        Some(data_dir),
        true,
    );
    gemini_upload_file_durable(&ctx, data_dir, att)
        .await
        .map(|(uri, _)| uri)
}

fn check_upload_cache(
    ctx: &DurablePreuploadCtx<'_>,
    dialect: ProviderDialect,
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<(String, Option<String>)> {
    crate::events::ok_or_warn(
        crate::privacy_policy::require_secure_provider_url(ctx.base, ctx.allow_insecure_http),
        "upload blocked by HTTPS",
    )?;
    let cache_key = remote_file_cache_key(dialect, ctx.base, ctx.api_key, &att.blake3_hex);
    let cached = ctx
        .store_server_state
        .then(|| lookup_remote_cache(data_dir, &cache_key))
        .flatten();
    Some((cache_key, cached))
}

/// Uploads a Gemini attachment via the Files API with durable ephemeral deletion tracking.
pub(crate) async fn gemini_upload_file_durable(
    ctx: &DurablePreuploadCtx<'_>,
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<(String, Option<String>)> {
    let (cache_key, cached) =
        check_upload_cache(ctx, ProviderDialect::GoogleGemini, data_dir, att)?;
    if let Some(uri) = cached {
        return Some((uri, None));
    }
    let (headers, body) = build_gemini_multipart_upload(data_dir, att, ctx.api_key)?;
    let clean_base = ProviderDialect::GoogleGemini.api_root(ctx.base);
    let url = format!("{clean_base}/upload/v1beta/files?uploadType=multipart");
    let parsed = post_multipart_json(ctx.client, &url, headers, body, "gemini").await?;
    let (uri, file_name) = finalize_gemini_upload(ctx, clean_base, &parsed).await?;
    if ctx.store_server_state {
        store_remote_cache(data_dir, cache_key, uri.clone(), GEMINI_URI_TTL_MS);
    }
    Some((uri, file_name))
}

fn gemini_field<'a>(parsed: &'a Value, key: &str) -> Option<&'a str> {
    parsed
        .pointer(&format!("/file/{key}"))
        .or_else(|| parsed.get(key))
        .and_then(Value::as_str)
}

async fn finalize_gemini_upload(
    ctx: &DurablePreuploadCtx<'_>,
    clean_base: &str,
    parsed: &Value,
) -> Option<(String, Option<String>)> {
    let uri = gemini_field(parsed, "uri")?.to_owned();
    let state = gemini_field(parsed, "state").unwrap_or("ACTIVE");
    let file_name = gemini_field(parsed, "name").map(str::to_owned);
    if !ctx.store_server_state
        && let Some(ref name) = file_name
    {
        track_ephemeral_upload(
            ctx.storage,
            ctx.ephemeral_tracker,
            ctx.provider_id,
            ProviderDialect::GoogleGemini,
            name,
        );
    }
    let mut failed = state.eq_ignore_ascii_case("FAILED");
    if !failed
        && state.eq_ignore_ascii_case("PROCESSING")
        && let Some(ref name) = file_name
    {
        failed = !poll_gemini_file_active(ctx.client, clean_base, ctx.api_key, name).await;
    }
    if failed {
        if !ctx.store_server_state
            && let Some(name) = file_name
        {
            ctx.spawn_failed_cleanup(ProviderDialect::GoogleGemini, name);
        }
        return None;
    }
    Some((uri, file_name))
}

pub(crate) async fn poll_gemini_file_active(
    client: &crate::http_clients::HttpClient,
    clean_base: &str,
    api_key: &str,
    file_name: &str,
) -> bool {
    let poll_url = format!("{clean_base}/v1beta/{}", file_name.trim_start_matches('/'));
    let deadline = Instant::now() + GEMINI_POLL_MAX_WAIT;
    let mut delay = Duration::from_millis(250);
    while Instant::now() < deadline {
        tokio::time::sleep(delay).await;
        let mut headers = http::header::HeaderMap::new();
        if apply_auth_header(ProviderDialect::GoogleGemini, api_key, &mut headers).is_err() {
            return false;
        }
        let Ok(resp) = client
            .get(&poll_url)
            .headers(headers)
            .timeout(FILES_API_POLL_TIMEOUT)
            .send()
            .await
        else {
            return false;
        };
        if !resp.status().is_success() {
            return false;
        }
        let Ok(Ok(bytes)) = tokio::time::timeout(
            FILES_API_POLL_TIMEOUT,
            crate::http_clients::read_body_capped(
                resp,
                1024 * 1024,
                crate::tool_spill::err_provider("files_api_read"),
                crate::tool_spill::err_provider("files_api_too_large"),
            ),
        )
        .await
        else {
            return false;
        };
        let Ok(text) = std::str::from_utf8(&bytes) else {
            return false;
        };
        let Ok(val) = serde_json::from_str::<Value>(text) else {
            return false;
        };
        let state = gemini_field(&val, "state").unwrap_or("ACTIVE");
        if state.eq_ignore_ascii_case("ACTIVE") {
            return true;
        }
        if state.eq_ignore_ascii_case("FAILED") {
            return false;
        }
        delay = (delay * 2).min(Duration::from_secs(2));
    }
    false
}

/// Uploads an oversized attachment to `OpenAI` or Anthropic `/v1/files`, returning its `file_id`.
#[expect(
    clippy::too_many_arguments,
    reason = "Public upload entrypoint preserving explicit transport, key, path, and cache inputs."
)]
pub async fn upload_provider_file_api(
    client: &crate::http_clients::HttpClient,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
    data_dir: &Path,
    att: &StoredAttachment,
    use_cache: bool,
) -> Option<String> {
    let ctx =
        DurablePreuploadCtx::standalone(client, dialect, base, api_key, Some(data_dir), use_cache);
    upload_provider_file_api_with_policy(&ctx, data_dir, att).await
}

async fn upload_provider_file_api_with_policy(
    ctx: &DurablePreuploadCtx<'_>,
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<String> {
    if !matches!(
        ctx.dialect,
        ProviderDialect::OpenAi | ProviderDialect::Anthropic
    ) {
        return None;
    }
    let (cache_key, cached) = check_upload_cache(ctx, ctx.dialect, data_dir, att)?;
    if let Some(id) = cached {
        return Some(id);
    }
    let (headers, body) =
        build_provider_files_multipart_upload(ctx.dialect, data_dir, att, ctx.api_key)?;
    let url = format!("{}/files", ctx.base.trim_end_matches('/'));
    let parsed = post_multipart_json(ctx.client, &url, headers, body, ctx.dialect.as_str()).await?;
    let id = parsed
        .get("id")
        .and_then(Value::as_str)
        .map(str::to_owned)?;
    if ctx.store_server_state {
        store_remote_cache(data_dir, cache_key, id.clone(), REMOTE_FILE_TTL_MS);
    }
    Some(id)
}

/// Best-effort deletion of an ephemeral remote file uploaded under `store: false`.
pub async fn delete_remote_file(
    client: &crate::http_clients::HttpClient,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
    file_id: &str,
) {
    let target = crate::remote_cleanup::RemoteDeleteTarget {
        dialect,
        base_url: base,
        api_key,
        file_id,
        allow_insecure_http: false,
    };
    let _outcome = crate::remote_cleanup::attempt_delete_remote_file(client, &target).await;
}

/// Resolves an Anthropic image attachment under Anthropic's `5 MiB` base64 inline ceiling.
pub async fn prepare_anthropic_image_delivery(
    client: &crate::http_clients::HttpClient,
    base: &str,
    api_key: &str,
    data_dir: &Path,
    att: &StoredAttachment,
    files_api_cache: Option<bool>,
) -> BistreResult<AnthropicImageDelivery> {
    match read_attachment_base64_for_dialect(data_dir, att, ProviderDialect::Anthropic) {
        Ok(b64) => Ok(AnthropicImageDelivery::InlineBase64(b64)),
        Err(err) if err.detail_code.as_deref() == Some("anthropic_inline_image_exceeds_5mb") => {
            if let Some(use_cache) = files_api_cache
                && !api_key.trim().is_empty()
                && let Some(id) = upload_provider_file_api(
                    client,
                    ProviderDialect::Anthropic,
                    base,
                    api_key,
                    data_dir,
                    att,
                    use_cache,
                )
                .await
            {
                Ok(AnthropicImageDelivery::RemoteFileId(id))
            } else {
                Err(err)
            }
        }
        Err(err) => Err(err),
    }
}

/// Pre-uploads attachments for the active dialect concurrently under a bounded semaphore.
#[expect(
    clippy::too_many_arguments,
    reason = "Public pre-upload entrypoint preserving explicit transport, history, and storage inputs."
)]
pub async fn preupload_attachments_for_dialect(
    client: &crate::http_clients::HttpClient,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
    data_dir: Option<&Path>,
    history: &[bistre_protocol::NodeRecord],
    store_server_state: bool,
) -> UploadedAttachmentRefs {
    let ctx = DurablePreuploadCtx::standalone(
        client,
        dialect,
        base,
        api_key,
        data_dir,
        store_server_state,
    );
    preupload_attachments_durable(&ctx, history).await
}

async fn effective_attachment_size(dir: &Path, att: &StoredAttachment) -> u64 {
    let fallback = att.size_bytes;
    let Some(path) = resolve_blob_path(dir, att) else {
        return fallback;
    };
    match tokio::task::spawn_blocking(move || match std::fs::metadata(&path) {
        Ok(m) if m.is_file() => Some(m.len()),
        _ => None,
    })
    .await
    {
        Ok(Some(len)) => len.max(fallback),
        Ok(None) | Err(_) => fallback,
    }
}

async fn upload_candidate(
    ctx: &DurablePreuploadCtx<'_>,
    dir: &Path,
    att: StoredAttachment,
) -> Option<(String, String, Option<(ProviderDialect, String)>)> {
    match ctx.dialect {
        ProviderDialect::GoogleGemini => {
            let (uri, name) = gemini_upload_file_durable(ctx, dir, &att).await?;
            let ephem = (!ctx.store_server_state)
                .then_some(name)
                .flatten()
                .map(|n| (ctx.dialect, n));
            Some((att.blake3_hex, uri, ephem))
        }
        ProviderDialect::OpenAi | ProviderDialect::Anthropic => {
            let limit = u64::try_from(inline_byte_limit_for_attachment(&att, ctx.dialect))
                .unwrap_or(u64::MAX);
            if effective_attachment_size(dir, &att).await <= limit {
                return None;
            }
            let id = upload_provider_file_api_with_policy(ctx, dir, &att).await?;
            let ephem = (!ctx.store_server_state).then(|| {
                track_ephemeral_upload(
                    ctx.storage,
                    ctx.ephemeral_tracker,
                    ctx.provider_id,
                    ctx.dialect,
                    &id,
                );
                (ctx.dialect, id.clone())
            });
            Some((att.blake3_hex, id, ephem))
        }
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => None,
    }
}

/// Durable pre-upload variant that persists ephemeral remote `file_id`s in
/// `pending_remote_deletions` immediately upon upload response (before polling or inference).
pub(crate) async fn preupload_attachments_durable(
    ctx: &DurablePreuploadCtx<'_>,
    history: &[bistre_protocol::NodeRecord],
) -> UploadedAttachmentRefs {
    let mut out = UploadedAttachmentRefs::default();
    let Some(dir) = ctx.data_dir else {
        return out;
    };
    if ctx.dialect == ProviderDialect::CustomOpenAi
        || ctx.api_key.trim().is_empty()
        || crate::privacy_policy::require_secure_provider_url(ctx.base, ctx.allow_insecure_http)
            .is_err()
    {
        return out;
    }
    let (mut seen, mut candidates) = (HashSet::new(), Vec::new());
    for node in history.iter().filter(|n| n.role == NodeRole::User) {
        for att in parse_node_attachments(node.provider_meta_json.as_deref()) {
            let ok = match ctx.dialect {
                ProviderDialect::GoogleGemini => gemini_needs_files_api(&att),
                ProviderDialect::OpenAi | ProviderDialect::Anthropic => {
                    !att.mime_type.starts_with("audio/") && !att.mime_type.starts_with("video/")
                }
                ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => false,
            };
            if ok && seen.insert(att.blake3_hex.clone()) {
                candidates.push(att);
            }
        }
    }
    if candidates.is_empty() {
        return out;
    }
    let sem = Semaphore::new(MAX_CONCURRENT_UPLOADS);
    let futs: Vec<_> = candidates
        .into_iter()
        .map(|att| {
            let sem = &sem;
            async move {
                let Ok(_permit) = sem.acquire().await else {
                    return None;
                };
                upload_candidate(ctx, dir, att).await
            }
        })
        .collect();
    for (hash, reference, ephem) in join_all_ordered(futs).await.into_iter().flatten() {
        out.refs.insert(hash, reference);
        if let Some(e) = ephem {
            out.ephemeral_ids.push(e);
        }
    }
    out
}
