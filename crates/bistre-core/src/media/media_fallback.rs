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

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, ProviderDialect,
    ProviderProfile, StoredAttachment,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use super::media_gen_http::MediaHttpConfig;
use super::media_stt_http::{
    TranscriptionResult, transcribe_gemini_audio, transcribe_openai_audio,
};
use super::stt_billing::{SttReservation, resolve_stt_model};
use crate::attachments::{
    MAX_ATTACHMENT_BYTES, dialect_supports_attachment_natively, parse_node_attachments,
    read_attachment_bytes, resolve_blob_path,
};
use crate::credentials::KeyRing;
use crate::privacy_policy::FallbackPolicy;
use crate::process_util::{no_window_command, run_bounded};
use crate::registry::{Modality, ModalitySet, ModelRates};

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
/// When `policy.private_requests` is `true`, skips disk transcript/keyframe caches (`A-071`).
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable fallback inputs avoid bundling unrelated transport state."
)]
pub(crate) async fn prepare_history_media_fallbacks(
    storage: &StorageHandle,
    client: &reqwest::Client,
    data_dir: &Path,
    dialect: ProviderDialect,
    base_url: &str,
    reads: Option<ModalitySet>,
    fallback_audio_provider: Option<(&ProviderProfile, &str)>,
    history: &mut [NodeRecord],
) -> MediaFallbackOutcome {
    let policy = FallbackPolicy::load(storage, fallback_audio_provider.map(|(p, _)| p.id.as_str()));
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
                if let Some(transcript) = transcribe_audio_cached(
                    storage,
                    client,
                    data_dir,
                    &att,
                    fallback_audio_provider,
                    policy,
                )
                .await
                {
                    appended_notes
                        .push(format!("[Audio transcript of {}]\n{transcript}", att.name));
                    out.handled_hashes.insert(att.blake3_hex.clone());
                    continue;
                }
                kept_atts.push(att);
            } else if att.mime_type.starts_with("video/")
                && accepts_images
                && !policy.private_requests
            {
                if let Some((frames, note)) = try_video_fallback(
                    storage,
                    client,
                    data_dir,
                    &att,
                    fallback_audio_provider,
                    policy,
                )
                .await
                {
                    extra_atts.extend(frames);
                    appended_notes.push(note);
                    out.handled_hashes.insert(att.blake3_hex.clone());
                    continue;
                }
                kept_atts.push(att);
            } else {
                kept_atts.push(att);
            }
        }

        apply_node_fallback_updates(node, kept_atts, extra_atts, &appended_notes);
    }
    out
}

async fn try_video_fallback(
    storage: &StorageHandle,
    client: &reqwest::Client,
    data_dir: &Path,
    att: &StoredAttachment,
    fallback_audio_provider: Option<(&ProviderProfile, &str)>,
    policy: FallbackPolicy,
) -> Option<(Vec<StoredAttachment>, String)> {
    let frames = extract_video_keyframes_cached(data_dir, att).await;
    let audio_transcript = if let Some(audio_att) = extract_video_audio_cached(data_dir, att).await
    {
        transcribe_audio_cached(
            storage,
            client,
            data_dir,
            &audio_att,
            fallback_audio_provider,
            policy,
        )
        .await
    } else {
        None
    };
    if frames.is_empty() && audio_transcript.is_none() {
        return None;
    }
    let mut note = format!(
        "[Video fallback for {}: extracted {} keyframes]",
        att.name,
        frames.len()
    );
    if let Some(tr) = audio_transcript {
        note.push_str("\n[Video audio transcript]\n");
        note.push_str(&tr);
    }
    Some((frames, note))
}

fn apply_node_fallback_updates(
    node: &mut NodeRecord,
    mut kept_atts: Vec<StoredAttachment>,
    extra_atts: Vec<StoredAttachment>,
    appended_notes: &[String],
) {
    if appended_notes.is_empty() && extra_atts.is_empty() {
        return;
    }
    kept_atts.extend(extra_atts);
    if !appended_notes.is_empty() {
        if !node.content.trim().is_empty() {
            node.content.push_str("\n\n");
        }
        node.content.push_str(&appended_notes.join("\n\n"));
    }
    let mut meta: Value = match node.provider_meta_json.as_deref().map(serde_json::from_str) {
        Some(Ok(v)) => v,
        Some(Err(err)) => {
            tracing::debug!(error = %err, "fallback meta parse failed");
            json!({})
        }
        None => json!({}),
    };
    if let Some(obj) = meta.as_object_mut() {
        obj.insert("attachments".to_owned(), json!(kept_atts));
        node.provider_meta_json = Some(meta.to_string());
    }
}

fn cache_dir_for(data_dir: &Path, blake3_hex: &str) -> PathBuf {
    data_dir
        .join("attachments")
        .join(format!("fallback_{blake3_hex}"))
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable STT fallback parameters keep Wallet Shield and transport testable."
)]
async fn dispatch_billed_stt(
    storage: &StorageHandle,
    client: &reqwest::Client,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    catalog_rates: Option<ModelRates>,
    att: &StoredAttachment,
    bytes: &[u8],
) -> BistreResult<String> {
    let cfg = MediaHttpConfig::load(storage, provider)?;
    let reservation = SttReservation::reserve(
        storage,
        provider,
        model,
        catalog_rates,
        &att.mime_type,
        bytes,
    )?;
    let result: TranscriptionResult = match cfg.dialect {
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            transcribe_openai_audio(client, provider, keys, model, att, bytes, &cfg).await?
        }
        ProviderDialect::GoogleGemini => {
            transcribe_gemini_audio(client, provider, keys, model, att, bytes, &cfg).await?
        }
        ProviderDialect::Anthropic => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "stt_unsupported_dialect",
            ));
        }
    };
    let trimmed = trim_transcript(&result.text).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "stt_empty_text")
    })?;
    reservation.settle(result.reported_seconds, &result.usage, &trimmed);
    Ok(trimmed)
}

async fn transcribe_audio_cached(
    storage: &StorageHandle,
    client: &reqwest::Client,
    data_dir: &Path,
    att: &StoredAttachment,
    provider_and_key: Option<(&ProviderProfile, &str)>,
    policy: FallbackPolicy,
) -> Option<String> {
    let dir = cache_dir_for(data_dir, &att.blake3_hex);
    let cache_path = dir.join("transcript.txt");
    if !policy.private_requests
        && let Ok(cached) = std::fs::read_to_string(&cache_path)
        && !cached.trim().is_empty()
    {
        return Some(cached);
    }
    let (provider, api_key) = provider_and_key?;
    let keys = KeyRing::from_vault_text(api_key);
    if keys.is_empty() && provider.requires_api_key() {
        return None;
    }
    let model = resolve_stt_model(storage, provider, None)?;
    let bytes = crate::off_worker::in_place(|| {
        read_attachment_bytes(
            data_dir,
            att,
            usize::try_from(MAX_ATTACHMENT_BYTES).unwrap_or(usize::MAX),
        )
    })?;
    let trimmed = match dispatch_billed_stt(
        storage, client, provider, &keys, &model, None, att, &bytes,
    )
    .await
    {
        Ok(text) => text,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "audio fallback transcription skipped"
            );
            return None;
        }
    };
    if !policy.private_requests
        && let Err(err) = bistre_protocol::atomic_write_bytes(&cache_path, trimmed.as_bytes())
    {
        tracing::debug!(%err, "audio transcript cache write skipped");
    }
    Some(trimmed)
}

fn trim_transcript(raw: &str) -> Option<String> {
    let trimmed: String = raw.trim().chars().take(MAX_TRANSCRIPT_BYTES).collect();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// Transcribes an ephemeral in-memory WAV clip (desktop dictation fallback) through an
/// audio-capable provider with audio-duration Wallet Shield billing and zero disk persistence.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable dictation STT parameters keep billing and transport isolated."
)]
pub(crate) async fn transcribe_ephemeral_wav(
    storage: &StorageHandle,
    client: &reqwest::Client,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    catalog_rates: Option<ModelRates>,
    wav_bytes: &[u8],
) -> BistreResult<String> {
    let len = u64::try_from(wav_bytes.len()).unwrap_or(u64::MAX);
    if wav_bytes.is_empty() || len > MAX_ATTACHMENT_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "dictation_invalid_wav",
        ));
    }
    if keys.is_empty() && provider.requires_api_key() {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let att = StoredAttachment {
        id: String::new(),
        name: "dictation.wav".to_owned(),
        mime_type: "audio/wav".to_owned(),
        blake3_hex: String::new(),
        blob_rel_path: String::new(),
        size_bytes: len,
    };
    dispatch_billed_stt(
        storage,
        client,
        provider,
        keys,
        model,
        catalog_rates,
        &att,
        wav_bytes,
    )
    .await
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
            id: format!("kf_{idx}_{}", hash.get(..8).unwrap_or(&hash)),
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
    if !std::fs::metadata(&audio_path).is_ok_and(|m| m.is_file()) {
        let src_path = resolve_blob_path(data_dir, att)?;
        if let Err(err) = std::fs::create_dir_all(&dir) {
            tracing::warn!(%err, "failed to create video audio fallback cache dir");
            return None;
        }
        let mut cmd = no_window_command("ffmpeg");
        cmd.args(["-hide_banner", "-loglevel", "error", "-y", "-i"])
            .arg(&src_path)
            .args([
                "-vn", "-ac", "1", "-ar", "16000", "-b:a", "48k", "-fs", "8388608",
            ])
            .arg(&audio_path)
            .current_dir(&dir);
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
        id: format!("va_{}", hash.get(..8).unwrap_or(&hash)),
        name: format!("{}.mp3", att.name),
        mime_type: "audio/mpeg".to_owned(),
        blob_rel_path: rel.to_string_lossy().replace('\\', "/"),
        size_bytes: meta.len(),
        blake3_hex: hash,
    })
}
