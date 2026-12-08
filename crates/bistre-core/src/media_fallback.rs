//! Audio and video attachment fallbacks for models that do not natively read audio/video.
//!
//! - Audio fallback: transcribes unsupported `audio/*` attachments via an audio-capable
//!   provider (`OpenAI` `/audio/transcriptions` or `GoogleGemini`), cached by `blake3_hex`
//!   under `<data_dir>/attachments/` so later turns reuse the transcript at zero cost.
//! - Video fallback: for vision-capable models, extracts up to [`MAX_VIDEO_KEYFRAMES`] bounded
//!   JPEG keyframes (plus an optional extracted audio track for transcription) via bounded
//!   `ffmpeg` when present on the host (`process_util::run_bounded`, whole-tree kill on timeout).
//! - Fail-closed: never mutates canonical SQLite history; only augments the ephemeral outbound
//!   copy of `history`. If no fallback succeeds, the attachment stays marked unsent so the user
//!   receives `DiagnosticKey::AttachmentNotSent`.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect, ProviderProfile, StoredAttachment};
use serde_json::{Value, json};

use crate::attachments::{
    MAX_ATTACHMENT_BYTES, dialect_supports_attachment_natively, parse_node_attachments,
    read_attachment_bytes, resolve_blob_path,
};
use crate::process_util::{no_window_command, run_bounded};
use crate::registry::{Modality, ModalitySet};

/// Maximum keyframes extracted from one video for vision-only models.
pub(crate) const MAX_VIDEO_KEYFRAMES: usize = 6;
/// Maximum total bytes across all extracted keyframes for one video.
const MAX_TOTAL_KEYFRAME_BYTES: u64 = 2 * 1024 * 1024;
/// Maximum wall time for bounded `ffmpeg` extraction.
const FFMPEG_TIMEOUT: Duration = Duration::from_secs(15);
/// Maximum cached transcript size in bytes.
const MAX_TRANSCRIPT_BYTES: usize = 64 * 1024;

/// Result of applying media fallbacks to an ephemeral outbound copy of `history`.
#[derive(Debug, Default)]
pub(crate) struct MediaFallbackOutcome {
    /// Blake3 hashes of attachments satisfied by a fallback (excluded from `AttachmentNotSent`).
    pub handled_hashes: HashSet<String>,
}

/// Applies audio transcription and video keyframe extraction fallbacks to `history` in place
/// (ephemeral outbound copy only) for attachments unsupported natively by `(dialect, reads)`.
pub(crate) async fn prepare_history_media_fallbacks(
    client: &reqwest::Client,
    data_dir: &Path,
    dialect: ProviderDialect,
    base_url: &str,
    reads: Option<ModalitySet>,
    fallback_audio_provider: Option<(&ProviderProfile, &str)>,
    history: &mut [NodeRecord],
) -> MediaFallbackOutcome {
    let mut out = MediaFallbackOutcome::default();
    let openrouter = bistre_protocol::dialect::is_openrouter_base(base_url);
    let accepts_images = reads.is_none_or(|m| m.contains(Modality::Image));

    for node in history.iter_mut() {
        if node.role != NodeRole::User {
            continue;
        }
        let atts = parse_node_attachments(node.provider_meta_json.as_deref());
        if atts.is_empty() {
            continue;
        }
        let mut extra_atts: Vec<StoredAttachment> = Vec::new();
        let mut appended_notes: Vec<String> = Vec::new();
        let mut kept_atts: Vec<StoredAttachment> = Vec::new();

        for att in atts {
            if dialect_supports_attachment_natively(&att, dialect, openrouter, reads) {
                kept_atts.push(att);
                continue;
            }
            if att.mime_type.starts_with("audio/") {
                if let Some(transcript) =
                    transcribe_audio_cached(client, data_dir, &att, fallback_audio_provider).await
                {
                    appended_notes.push(format!(
                        "[Audio transcript of {}]\n{}",
                        att.name, transcript
                    ));
                    out.handled_hashes.insert(att.blake3_hex.clone());
                    continue;
                }
                kept_atts.push(att);
            } else if att.mime_type.starts_with("video/") && accepts_images {
                let frames = extract_video_keyframes_cached(data_dir, &att).await;
                let audio_transcript = if let Some(audio_att) =
                    extract_video_audio_cached(data_dir, &att).await
                {
                    transcribe_audio_cached(client, data_dir, &audio_att, fallback_audio_provider)
                        .await
                } else {
                    None
                };
                if !frames.is_empty() || audio_transcript.is_some() {
                    let frame_count = frames.len();
                    extra_atts.extend(frames);
                    let mut note = format!(
                        "[Video fallback for {}: extracted {frame_count} keyframes]",
                        att.name
                    );
                    if let Some(tr) = audio_transcript {
                        note.push_str("\n[Video audio transcript]\n");
                        note.push_str(&tr);
                    }
                    appended_notes.push(note);
                    out.handled_hashes.insert(att.blake3_hex.clone());
                    continue;
                }
                kept_atts.push(att);
            } else {
                kept_atts.push(att);
            }
        }

        if !appended_notes.is_empty() || !extra_atts.is_empty() {
            kept_atts.extend(extra_atts);
            if !appended_notes.is_empty() {
                if !node.content.trim().is_empty() {
                    node.content.push_str("\n\n");
                }
                node.content.push_str(&appended_notes.join("\n\n"));
            }
            let mut meta: Value = node
                .provider_meta_json
                .as_deref()
                .and_then(|s| serde_json::from_str(s).ok())
                .unwrap_or_else(|| json!({}));
            if let Some(obj) = meta.as_object_mut() {
                obj.insert("attachments".to_owned(), json!(kept_atts));
                node.provider_meta_json = Some(meta.to_string());
            }
        }
    }
    out
}

fn cache_dir_for(data_dir: &Path, blake3_hex: &str) -> PathBuf {
    data_dir
        .join("attachments")
        .join(format!("fallback_{blake3_hex}"))
}

async fn transcribe_audio_cached(
    client: &reqwest::Client,
    data_dir: &Path,
    att: &StoredAttachment,
    provider_and_key: Option<(&ProviderProfile, &str)>,
) -> Option<String> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let cache_path = dir.join("transcript.txt");
    if let Ok(cached) = std::fs::read_to_string(&cache_path)
        && !cached.trim().is_empty()
    {
        return Some(cached);
    }
    let (provider, api_key) = provider_and_key?;
    if api_key.trim().is_empty() && provider.requires_api_key() {
        return None;
    }
    let bytes = crate::off_worker::in_place(|| {
        read_attachment_bytes(
            data_dir,
            att,
            usize::try_from(MAX_ATTACHMENT_BYTES).unwrap_or(usize::MAX),
        )
    })?;
    let transcript = match provider.dialect {
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            transcribe_openai_audio(client, provider, api_key, att, &bytes).await
        }
        ProviderDialect::GoogleGemini => {
            transcribe_gemini_audio(client, provider, api_key, att, &bytes).await
        }
        ProviderDialect::Anthropic => None,
    }?;
    let trimmed: String = transcript
        .trim()
        .chars()
        .take(MAX_TRANSCRIPT_BYTES)
        .collect();
    if trimmed.is_empty() {
        return None;
    }
    if std::fs::create_dir_all(&dir).is_ok()
        && let Err(err) = std::fs::write(&cache_path, &trimmed)
    {
        tracing::debug!(%err, "audio transcript cache write skipped");
    }
    Some(trimmed)
}

/// Transcribes an ephemeral in-memory WAV clip (desktop dictation fallback) through an
/// audio-capable provider with zero disk persistence.
pub(crate) async fn transcribe_ephemeral_wav(
    client: &reqwest::Client,
    provider: &ProviderProfile,
    api_key: &str,
    wav_bytes: &[u8],
) -> Option<String> {
    if wav_bytes.is_empty()
        || u64::try_from(wav_bytes.len()).unwrap_or(u64::MAX) > MAX_ATTACHMENT_BYTES
    {
        return None;
    }
    if api_key.trim().is_empty() && provider.requires_api_key() {
        return None;
    }
    let att = StoredAttachment {
        id: String::new(),
        name: "dictation.wav".to_owned(),
        mime_type: "audio/wav".to_owned(),
        blake3_hex: String::new(),
        blob_rel_path: String::new(),
        size_bytes: u64::try_from(wav_bytes.len()).unwrap_or(0),
    };
    let transcript = match provider.dialect {
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            transcribe_openai_audio(client, provider, api_key, &att, wav_bytes).await
        }
        ProviderDialect::GoogleGemini => {
            transcribe_gemini_audio(client, provider, api_key, &att, wav_bytes).await
        }
        ProviderDialect::Anthropic => None,
    }?;
    let trimmed: String = transcript
        .trim()
        .chars()
        .take(MAX_TRANSCRIPT_BYTES)
        .collect();
    (!trimmed.is_empty()).then_some(trimmed)
}

async fn transcribe_openai_audio(
    client: &reqwest::Client,
    provider: &ProviderProfile,
    api_key: &str,
    att: &StoredAttachment,
    bytes: &[u8],
) -> Option<String> {
    let base = provider.dialect.api_root(&provider.base_url);
    let url = format!("{}/audio/transcriptions", base.trim_end_matches('/'));
    let model = provider.default_model.trim();
    if model.is_empty() {
        return None;
    }
    let boundary = format!("bistre_stt_{}", uuid::Uuid::now_v7().simple());
    let mut body = Vec::with_capacity(bytes.len() + 512);
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        format!(
            "Content-Disposition: form-data; name=\"model\"\r\n\r\n{model}\r\n--{boundary}\r\n"
        )
        .as_bytes(),
    );
    let safe_name: String = att
        .name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        .take(64)
        .collect();
    let filename = if safe_name.is_empty() {
        "audio.mp3".to_owned()
    } else {
        safe_name
    };
    body.extend_from_slice(
        format!("Content-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\n")
            .as_bytes(),
    );
    body.extend_from_slice(format!("Content-Type: {}\r\n\r\n", att.mime_type).as_bytes());
    body.extend_from_slice(bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());

    let mut headers = reqwest::header::HeaderMap::new();
    let ct = match reqwest::header::HeaderValue::from_str(&format!(
        "multipart/form-data; boundary={boundary}"
    )) {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "stt multipart content-type invalid");
            return None;
        }
    };
    headers.insert(reqwest::header::CONTENT_TYPE, ct);
    if !api_key.is_empty()
        && let Err(err) =
            crate::credentials::apply_auth_header(provider.dialect, api_key, &mut headers)
    {
        tracing::warn!(key = err.key.as_key(), "stt auth header invalid");
        return None;
    }
    let resp = match client.post(&url).headers(headers).body(body).send().await {
        Ok(r) => r,
        Err(err) => {
            tracing::warn!(%err, "stt transcription request failed");
            return None;
        }
    };
    if !resp.status().is_success() {
        tracing::warn!(
            status = resp.status().as_u16(),
            "stt transcription rejected"
        );
        return None;
    }
    let val: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "stt transcription response unreadable");
            return None;
        }
    };
    val.get("text")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
}

async fn transcribe_gemini_audio(
    client: &reqwest::Client,
    provider: &ProviderProfile,
    api_key: &str,
    att: &StoredAttachment,
    bytes: &[u8],
) -> Option<String> {
    use base64::Engine as _;
    let model = provider.default_model.trim();
    if model.is_empty() {
        return None;
    }
    let clean_model = model.strip_prefix("models/").unwrap_or(model);
    let base = provider.dialect.api_root(&provider.base_url);
    let url = format!("{base}/v1beta/models/{clean_model}:generateContent");
    let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
    let payload = json!({
        "contents": [{
            "role": "user",
            "parts": [
                { "inline_data": { "mime_type": att.mime_type, "data": b64 } },
                { "text": "Transcribe the spoken audio verbatim. Output only the transcript." }
            ]
        }]
    });
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(
        reqwest::header::CONTENT_TYPE,
        reqwest::header::HeaderValue::from_static("application/json"),
    );
    if let Err(err) =
        crate::credentials::apply_auth_header(ProviderDialect::GoogleGemini, api_key, &mut headers)
    {
        tracing::warn!(key = err.key.as_key(), "gemini audio fallback auth invalid");
        return None;
    }
    let resp = match client
        .post(&url)
        .headers(headers)
        .json(&payload)
        .send()
        .await
    {
        Ok(r) => r,
        Err(err) => {
            tracing::warn!(%err, "gemini audio fallback request failed");
            return None;
        }
    };
    if !resp.status().is_success() {
        tracing::warn!(
            status = resp.status().as_u16(),
            "gemini audio fallback rejected"
        );
        return None;
    }
    let val: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "gemini audio fallback json unreadable");
            return None;
        }
    };
    crate::wire_parse::delta_of_frame(ProviderDialect::GoogleGemini, &val)
}

async fn extract_video_keyframes_cached(
    data_dir: &Path,
    att: &StoredAttachment,
) -> Vec<StoredAttachment> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    if let Some(existing) = read_cached_keyframes(data_dir, &dir, &att.name)
        && !existing.is_empty()
    {
        return existing;
    }
    let Some(src_path) = resolve_blob_path(data_dir, att) else {
        return Vec::new();
    };
    if std::fs::create_dir_all(&dir).is_err() {
        return Vec::new();
    }
    let out_pattern = dir.join("frame_%02d.jpg");
    let args = vec![
        "-hide_banner".to_owned(),
        "-loglevel".to_owned(),
        "error".to_owned(),
        "-y".to_owned(),
        "-i".to_owned(),
        src_path.to_string_lossy().into_owned(),
        "-vf".to_owned(),
        "fps=1/5,scale='min(768,iw)':-2".to_owned(),
        "-frames:v".to_owned(),
        MAX_VIDEO_KEYFRAMES.to_string(),
        "-q:v".to_owned(),
        "4".to_owned(),
        out_pattern.to_string_lossy().into_owned(),
    ];
    let mut cmd = no_window_command("ffmpeg");
    cmd.args(&args).current_dir(&dir);
    let run = run_bounded(cmd, FFMPEG_TIMEOUT).await;
    if run.is_err() {
        return Vec::new();
    }
    read_cached_keyframes(data_dir, &dir, &att.name).unwrap_or_default()
}

fn read_cached_keyframes(
    data_dir: &Path,
    dir: &Path,
    video_name: &str,
) -> Option<Vec<StoredAttachment>> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return None;
    };
    let mut paths: Vec<PathBuf> = entries
        .filter_map(|e| match e {
            Ok(x) => Some(x.path()),
            Err(err) => {
                tracing::debug!(%err, "skipping unreadable keyframe entry");
                None
            }
        })
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("frame_"))
                && p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("jpg"))
        })
        .collect();
    paths.sort();
    let mut out = Vec::new();
    let mut total_bytes = 0_u64;
    for (idx, path) in paths.into_iter().take(MAX_VIDEO_KEYFRAMES).enumerate() {
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() == 0 {
            continue;
        }
        if total_bytes.saturating_add(meta.len()) > MAX_TOTAL_KEYFRAME_BYTES {
            break;
        }
        let Ok(rel) = path.strip_prefix(data_dir) else {
            continue;
        };
        let Ok(bytes) = std::fs::read(&path) else {
            continue;
        };
        let hash = blake3::hash(&bytes).to_hex().to_string();
        total_bytes = total_bytes.saturating_add(meta.len());
        out.push(StoredAttachment {
            id: format!("kf_{idx}_{}", &hash[..8.min(hash.len())]),
            name: format!("{video_name}_frame_{:02}.jpg", idx + 1),
            mime_type: "image/jpeg".to_owned(),
            blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
            size_bytes: meta.len(),
            blake3_hex: hash,
        });
    }
    Some(out)
}

async fn extract_video_audio_cached(
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<StoredAttachment> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let audio_path = dir.join("track.mp3");
    if !audio_path.is_file() {
        let src_path = resolve_blob_path(data_dir, att)?;
        if let Err(err) = std::fs::create_dir_all(&dir) {
            tracing::warn!(%err, "failed to create video audio fallback cache dir");
            return None;
        }
        let args = vec![
            "-hide_banner".to_owned(),
            "-loglevel".to_owned(),
            "error".to_owned(),
            "-y".to_owned(),
            "-i".to_owned(),
            src_path.to_string_lossy().into_owned(),
            "-vn".to_owned(),
            "-ac".to_owned(),
            "1".to_owned(),
            "-ar".to_owned(),
            "16000".to_owned(),
            "-b:a".to_owned(),
            "48k".to_owned(),
            "-fs".to_owned(),
            "8388608".to_owned(),
            audio_path.to_string_lossy().into_owned(),
        ];
        let mut cmd = no_window_command("ffmpeg");
        cmd.args(&args).current_dir(&dir);
        if run_bounded(cmd, FFMPEG_TIMEOUT).await.is_err() {
            return None;
        }
    }
    let Ok(meta) = std::fs::metadata(&audio_path) else {
        return None;
    };
    if !meta.is_file() || meta.len() == 0 {
        return None;
    }
    let Ok(rel) = audio_path.strip_prefix(data_dir) else {
        return None;
    };
    let Ok(bytes) = std::fs::read(&audio_path) else {
        return None;
    };
    let hash = blake3::hash(&bytes).to_hex().to_string();
    Some(StoredAttachment {
        id: format!("va_{}", &hash[..8.min(hash.len())]),
        name: format!("{}.mp3", att.name),
        mime_type: "audio/mpeg".to_owned(),
        blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
        size_bytes: meta.len(),
        blake3_hex: hash,
    })
}
