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
use bistre_protocol::{BistreResult, ProviderDialect, StoredAttachment};
use serde_json::Value;
use std::collections::HashMap;
use std::path::Path;
use std::time::{Duration, Instant};

/// Resolved delivery strategy for an Anthropic image attachment after enforcing Anthropic's
/// `5 MiB` inline base64 ceiling (`ANTHROPIC_MAX_INLINE_IMAGE_BYTES`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AnthropicImageDelivery {
    /// Image fits within Anthropic's `5 MiB` base64 cap and may be sent inline.
    InlineBase64(String),
    /// Image exceeded Anthropic's inline cap and was uploaded via the Anthropic Files API.
    RemoteFileId(String),
}

/// Pre-uploaded remote file references (`blake3_hex -> uri_or_file_id`) plus ephemeral file IDs
/// uploaded when an attachment exceeds its inline cap under `store: false`.
#[derive(Debug, Default, Clone)]
pub struct UploadedAttachmentRefs {
    pub refs: HashMap<String, String>,
    pub ephemeral_ids: Vec<(ProviderDialect, String)>,
}

/// Uploads a file via the Google Gemini Files API (`POST {base}/upload/v1beta/files`), polls
/// `GET {base}/v1beta/{file.name}` while `state == "PROCESSING"` until `ACTIVE`, and caches
/// the returned `file.uri` isolated by `(dialect, base, key_hash, blake3_hex)` for 40 hours.
pub async fn gemini_upload_file(
    client: &reqwest::Client,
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

/// Uploads a Gemini attachment via the Files API. When `ctx.store_server_state` is `false`, skips
/// the 40-hour remote URI cache, persists the returned `file.name` in `pending_remote_deletions`
/// BEFORE polling `PROCESSING -> ACTIVE`, and spawns bounded-retry deletion on poll failure.
///
/// Narrow cancellation window: if cancelled before the upload HTTP response returns a `file.name`,
/// no remote identifier exists client-side yet; once returned, every failure/cancel is tracked.
pub(crate) async fn gemini_upload_file_durable(
    ctx: &DurablePreuploadCtx<'_>,
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<(String, Option<String>)> {
    if let Err(err) =
        crate::privacy_policy::require_secure_provider_url(ctx.base, ctx.allow_insecure_http)
    {
        tracing::warn!(key = err.key.as_key(), "gemini upload blocked by HTTPS");
        return None;
    }
    let (client, base, api_key, store_server_state) =
        (ctx.client, ctx.base, ctx.api_key, ctx.store_server_state);
    let cache_key = remote_file_cache_key(
        ProviderDialect::GoogleGemini,
        base,
        api_key,
        &att.blake3_hex,
    );
    if store_server_state && let Some(uri) = lookup_remote_cache(data_dir, &cache_key) {
        return Some((uri, None));
    }

    let (headers, body) = build_gemini_multipart_upload(data_dir, att, api_key)?;
    let clean_base = ProviderDialect::GoogleGemini.api_root(base);
    let upload_url = format!("{clean_base}/upload/v1beta/files?uploadType=multipart");

    let resp = match client
        .post(&upload_url)
        .headers(headers)
        .body(body)
        .send()
        .await
    {
        Ok(r) => r,
        Err(err) => {
            tracing::warn!(%err, "gemini files api upload not sent; falling back");
            return None;
        }
    };
    if !resp.status().is_success() {
        tracing::warn!(
            status = resp.status().as_u16(),
            name = %att.name,
            "gemini files api upload failed; falling back to inline/text"
        );
        return None;
    }
    let parsed: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "gemini files api reply unreadable; falling back");
            return None;
        }
    };
    let (uri, file_name) = finalize_gemini_upload(ctx, clean_base, &parsed).await?;
    if store_server_state {
        store_remote_cache(data_dir, cache_key, uri.clone(), GEMINI_URI_TTL_MS);
    }
    Some((uri, file_name))
}

async fn finalize_gemini_upload(
    ctx: &DurablePreuploadCtx<'_>,
    clean_base: &str,
    parsed: &Value,
) -> Option<(String, Option<String>)> {
    let uri = parsed
        .pointer("/file/uri")
        .or_else(|| parsed.get("uri"))
        .and_then(Value::as_str)
        .map(str::to_owned)?;
    let state = parsed
        .pointer("/file/state")
        .or_else(|| parsed.get("state"))
        .and_then(Value::as_str)
        .unwrap_or("ACTIVE");
    let file_name = parsed
        .pointer("/file/name")
        .or_else(|| parsed.get("name"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    if !ctx.store_server_state
        && let Some(ref name) = file_name
    {
        crate::remote_cleanup::track_ephemeral_upload(
            ctx.storage,
            ctx.ephemeral_tracker,
            ctx.provider_id,
            ProviderDialect::GoogleGemini,
            name,
        );
    }
    let mut failed_poll = state.eq_ignore_ascii_case("FAILED");
    if !failed_poll
        && state.eq_ignore_ascii_case("PROCESSING")
        && let Some(ref name) = file_name
    {
        failed_poll = !poll_gemini_file_active(ctx.client, clean_base, ctx.api_key, name).await;
    }
    if failed_poll {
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
    client: &reqwest::Client,
    clean_base: &str,
    api_key: &str,
    file_name: &str,
) -> bool {
    let clean_name = file_name.trim_start_matches('/');
    let poll_url = format!("{clean_base}/v1beta/{clean_name}");
    let deadline = Instant::now() + GEMINI_POLL_MAX_WAIT;
    let mut delay = Duration::from_millis(250);
    while Instant::now() < deadline {
        tokio::time::sleep(delay).await;
        let mut headers = reqwest::header::HeaderMap::new();
        if let Err(err) = apply_auth_header(ProviderDialect::GoogleGemini, api_key, &mut headers) {
            tracing::warn!(key = err.key.as_key(), "gemini poll auth header invalid");
            return false;
        }
        let Ok(resp) = client.get(&poll_url).headers(headers).send().await else {
            return false;
        };
        if !resp.status().is_success() {
            return false;
        }
        let Ok(val) = resp.json::<Value>().await else {
            return false;
        };
        let state = val
            .pointer("/file/state")
            .or_else(|| val.get("state"))
            .and_then(Value::as_str)
            .unwrap_or("ACTIVE");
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

/// Uploads an oversized attachment (`> 16 MiB`, or `> 3.75 MiB` raw / `5 MiB` base64 for
/// Anthropic images) to `OpenAI` (`/v1/files`, `purpose="user_data"`) or Anthropic (`/v1/files`,
/// `anthropic-beta: files-api-2025-04-14`), returning its `file_id`.
#[expect(
    clippy::too_many_arguments,
    reason = "Public upload entrypoint preserving explicit transport, key, path, and cache inputs."
)]
pub async fn upload_provider_file_api(
    client: &reqwest::Client,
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
    let (client, dialect, base, api_key, use_cache) = (
        ctx.client,
        ctx.dialect,
        ctx.base,
        ctx.api_key,
        ctx.store_server_state,
    );
    if !matches!(
        dialect,
        ProviderDialect::OpenAi | ProviderDialect::Anthropic
    ) {
        return None;
    }
    if let Err(err) =
        crate::privacy_policy::require_secure_provider_url(base, ctx.allow_insecure_http)
    {
        tracing::warn!(key = err.key.as_key(), "files api upload blocked by HTTPS");
        return None;
    }
    let cache_key = remote_file_cache_key(dialect, base, api_key, &att.blake3_hex);
    if use_cache && let Some(id) = lookup_remote_cache(data_dir, &cache_key) {
        return Some(id);
    }

    let (headers, body) = build_provider_files_multipart_upload(dialect, data_dir, att, api_key)?;
    let url = format!("{}/files", base.trim_end_matches('/'));
    let resp = match client.post(&url).headers(headers).body(body).send().await {
        Ok(r) => r,
        Err(err) => {
            tracing::warn!(%err, "provider files api upload not sent");
            return None;
        }
    };
    if !resp.status().is_success() {
        tracing::warn!(
            status = resp.status().as_u16(),
            dialect = dialect.as_str(),
            name = %att.name,
            "provider files api upload failed"
        );
        return None;
    }
    let parsed: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "provider files api reply unreadable");
            return None;
        }
    };
    let id = parsed
        .get("id")
        .and_then(Value::as_str)
        .map(str::to_owned)?;
    if use_cache {
        store_remote_cache(data_dir, cache_key, id.clone(), REMOTE_FILE_TTL_MS);
    }
    Some(id)
}

/// Best-effort deletion of an ephemeral `OpenAI`, Anthropic, or Google Gemini remote file
/// uploaded under `store: false` (enforcing HTTPS-by-default for non-loopback endpoints).
pub async fn delete_remote_file(
    client: &reqwest::Client,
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

/// Resolves an Anthropic image attachment under Anthropic's `5 MiB` base64 inline ceiling:
/// - Within cap: returns `AnthropicImageDelivery::InlineBase64`.
/// - Over cap with `files_api_cache == Some(use_cache)`: uploads via Anthropic Files API and
///   returns `AnthropicImageDelivery::RemoteFileId`.
/// - Over cap with `files_api_cache == None` (inline-only / ZDR) or failed upload: fails closed
///   with `DiagnosticKey::AttachmentNotSent` (`anthropic_inline_image_exceeds_5mb`).
pub async fn prepare_anthropic_image_delivery(
    client: &reqwest::Client,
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
                && let Some(file_id) = upload_provider_file_api(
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
                Ok(AnthropicImageDelivery::RemoteFileId(file_id))
            } else {
                Err(err)
            }
        }
        Err(err) => Err(err),
    }
}

/// Pre-uploads attachments for the active dialect:
/// - Gemini: PDF, audio, video, and `> 4 MiB` images via Gemini Files API (polling until `ACTIVE`).
/// - `OpenAI`: attachments exceeding `MAX_INLINE_BYTES` (`16 MiB`) via `OpenAI` Files API.
/// - Anthropic: images exceeding `ANTHROPIC_MAX_INLINE_IMAGE_BYTES` (`3.75 MiB` raw / `5 MiB`
///   base64) and other attachments exceeding `MAX_INLINE_BYTES` via Anthropic Files API.
#[expect(
    clippy::too_many_arguments,
    reason = "Public pre-upload entrypoint preserving explicit transport, history, and storage inputs."
)]
pub async fn preupload_attachments_for_dialect(
    client: &reqwest::Client,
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
    if ctx.api_key.trim().is_empty()
        || crate::privacy_policy::require_secure_provider_url(ctx.base, ctx.allow_insecure_http)
            .is_err()
    {
        return out;
    }
    for node in history {
        if node.role != bistre_protocol::NodeRole::User {
            continue;
        }
        for att in parse_node_attachments(node.provider_meta_json.as_deref()) {
            if out.refs.contains_key(&att.blake3_hex) {
                continue;
            }
            match ctx.dialect {
                ProviderDialect::GoogleGemini => {
                    if gemini_needs_files_api(&att)
                        && let Some((uri, file_name)) =
                            gemini_upload_file_durable(ctx, dir, &att).await
                    {
                        out.refs.insert(att.blake3_hex.clone(), uri);
                        if !ctx.store_server_state
                            && let Some(name) = file_name
                        {
                            out.ephemeral_ids.push((ctx.dialect, name));
                        }
                    }
                }
                ProviderDialect::OpenAi | ProviderDialect::Anthropic => {
                    let is_av =
                        att.mime_type.starts_with("audio/") || att.mime_type.starts_with("video/");
                    let limit = u64::try_from(inline_byte_limit_for_attachment(&att, ctx.dialect))
                        .unwrap_or(u64::MAX);
                    if !is_av
                        && effective_attachment_size(dir, &att).await > limit
                        && let Some(file_id) =
                            upload_provider_file_api_with_policy(ctx, dir, &att).await
                    {
                        if !ctx.store_server_state {
                            crate::remote_cleanup::track_ephemeral_upload(
                                ctx.storage,
                                ctx.ephemeral_tracker,
                                ctx.provider_id,
                                ctx.dialect,
                                &file_id,
                            );
                            out.ephemeral_ids.push((ctx.dialect, file_id.clone()));
                        }
                        out.refs.insert(att.blake3_hex.clone(), file_id);
                    }
                }
                ProviderDialect::CustomOpenAi => {}
            }
        }
    }
    out
}
