//! Audio and video attachment fallbacks for models that do not natively read audio/video.

mod video_extract;

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, ProviderDialect,
    ProviderProfile, StoredAttachment, UsageMetrics,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};
use tokio::sync::{Semaphore, mpsc, oneshot};
use tokio::task::JoinSet;

use super::media_gen_http::MediaHttpConfig;
use super::media_stt_http::{transcribe_gemini_audio, transcribe_openai_audio};
use super::stt_billing::{SttReservation, resolve_stt_model};
use crate::attachments::{
    MAX_ATTACHMENT_BYTES, dialect_supports_attachment_natively, parse_node_attachments,
    read_attachment_bytes,
};
use crate::credentials::KeyRing;
use crate::privacy_policy::FallbackPolicy;
use crate::registry::{Modality, ModalitySet, ModelRates};

#[cfg(test)]
pub(crate) use video_extract::override_ffmpeg_for_test;
use video_extract::{
    cache_dir_for, extract_video_audio_cached, extract_video_keyframes_cached,
    rename_keyframes_for_video,
};

const MAX_TRANSCRIPT_BYTES: usize = 64 * 1024;
const MAX_CONCURRENT_STT: usize = 4;
const MAX_CONCURRENT_FFMPEG: usize = 2;

/// Result of applying media fallbacks to an ephemeral outbound copy of `history`.
#[derive(Debug, Default)]
pub(crate) struct MediaFallbackOutcome {
    pub handled_hashes: HashSet<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum FallbackMediaKind {
    Audio,
    Video,
}

type FallbackJobKey = (String, FallbackMediaKind);

enum FallbackJobResult {
    Audio(String),
    Video(Vec<StoredAttachment>, Option<String>),
}

#[derive(Clone, Copy)]
struct FallbackPlanCfg {
    dialect: ProviderDialect,
    openrouter: bool,
    reads: Option<ModalitySet>,
    accepts_images: bool,
    policy: FallbackPolicy,
}

impl FallbackPlanCfg {
    fn classify(self, att: &StoredAttachment) -> Option<FallbackMediaKind> {
        if dialect_supports_attachment_natively(att, self.dialect, self.openrouter, self.reads) {
            return None;
        }
        if att.mime_type.starts_with("audio/") {
            Some(FallbackMediaKind::Audio)
        } else if att.mime_type.starts_with("video/")
            && self.accepts_images
            && !self.policy.private_requests
        {
            Some(FallbackMediaKind::Video)
        } else {
            None
        }
    }
}

struct PreparedStt {
    provider: ProviderProfile,
    keys: KeyRing,
    model: String,
    cfg: MediaHttpConfig,
}

enum BillingMsg {
    Reserve(u64, String, Arc<[u8]>, oneshot::Sender<BistreResult<()>>),
    Finish(u64, Option<(Option<u64>, UsageMetrics, String)>),
}

struct SttCtx {
    client: reqwest::Client,
    stt: Option<PreparedStt>,
    policy: FallbackPolicy,
    stt_sem: Arc<Semaphore>,
    billing_tx: mpsc::Sender<BillingMsg>,
    next_token: AtomicU64,
}

/// Applies audio transcription and video keyframe extraction fallbacks to `history` in place
/// (ephemeral outbound copy only) for attachments unsupported natively by `(dialect, reads)`.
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
    let plan = FallbackPlanCfg {
        dialect,
        openrouter: bistre_protocol::dialect::is_openrouter_base(base_url),
        reads,
        accepts_images: reads.is_none_or(|m| m.contains(Modality::Image)),
        policy: FallbackPolicy::load(storage, fallback_audio_provider.map(|(p, _)| p.id.as_str())),
    };
    let mut out = MediaFallbackOutcome::default();
    let (mut seen, mut jobs) = (HashSet::new(), Vec::new());
    for node in history.iter().filter(|n| n.role == NodeRole::User) {
        for att in parse_node_attachments(node.provider_meta_json.as_deref()) {
            if let Some(kind) = plan.classify(&att)
                && seen.insert((att.blake3_hex.clone(), kind))
            {
                jobs.push(((att.blake3_hex.clone(), kind), att));
            }
        }
    }
    if jobs.is_empty() {
        return out;
    }

    let stt = prepare_stt(storage, fallback_audio_provider);
    let billing_meta = stt.as_ref().map(|s| (s.provider.clone(), s.model.clone()));
    let (billing_tx, mut billing_rx) = mpsc::channel(64);
    let ctx = Arc::new(SttCtx {
        client: client.clone(),
        stt,
        policy: plan.policy,
        stt_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_STT)),
        billing_tx,
        next_token: AtomicU64::new(1),
    });
    let ffmpeg_sem = Arc::new(Semaphore::new(MAX_CONCURRENT_FFMPEG));
    let mut join_set = JoinSet::new();
    for (key, att) in jobs {
        let (dir, c, ff) = (
            data_dir.to_path_buf(),
            Arc::clone(&ctx),
            Arc::clone(&ffmpeg_sem),
        );
        join_set.spawn(async move {
            let res = match key.1 {
                FallbackMediaKind::Audio => transcribe_audio_cached(&dir, &att, &c)
                    .await
                    .map(FallbackJobResult::Audio),
                FallbackMediaKind::Video => try_video_fallback(&dir, &att, &c, &ff).await,
            };
            (key, res)
        });
    }

    let completed = drive_jobs(
        storage,
        billing_meta.as_ref(),
        &mut join_set,
        &mut billing_rx,
    )
    .await;
    apply_results(history, plan, &completed, &mut out);
    out
}

fn prepare_stt(
    storage: &StorageHandle,
    provider_and_key: Option<(&ProviderProfile, &str)>,
) -> Option<PreparedStt> {
    let (provider, api_key) = provider_and_key?;
    let keys = KeyRing::from_vault_text(api_key);
    if keys.is_empty() && provider.requires_api_key() {
        return None;
    }
    let model = resolve_stt_model(storage, provider, None)?;
    let Ok(cfg) = MediaHttpConfig::load(storage, provider) else {
        return None;
    };
    Some(PreparedStt {
        provider: provider.clone(),
        keys,
        model,
        cfg,
    })
}

fn handle_billing<'a>(
    storage: &'a StorageHandle,
    meta: Option<&(ProviderProfile, String)>,
    reservations: &mut HashMap<u64, SttReservation<'a>>,
    msg: BillingMsg,
) {
    match msg {
        BillingMsg::Reserve(tok, mime, bytes, reply) => {
            let res = meta
                .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderNotConfigured))
                .and_then(|(p, m)| SttReservation::reserve(storage, p, m, None, &mime, &bytes))
                .map(|r| {
                    reservations.insert(tok, r);
                });
            if reply.send(res).is_err() {
                reservations.remove(&tok);
            }
        }
        BillingMsg::Finish(tok, settlement) => {
            if let Some(r) = reservations.remove(&tok)
                && let Some((secs, usage, tr)) = settlement
            {
                r.settle(secs, &usage, &tr);
            }
        }
    }
}

async fn drive_jobs(
    storage: &StorageHandle,
    meta: Option<&(ProviderProfile, String)>,
    join_set: &mut JoinSet<(FallbackJobKey, Option<FallbackJobResult>)>,
    billing_rx: &mut mpsc::Receiver<BillingMsg>,
) -> HashMap<FallbackJobKey, FallbackJobResult> {
    let (mut done, mut reservations) = (HashMap::new(), HashMap::new());
    loop {
        tokio::select! {
            Some(msg) = billing_rx.recv() => handle_billing(storage, meta, &mut reservations, msg),
            joined = join_set.join_next() => match joined {
                Some(Ok((k, Some(r)))) => { done.insert(k, r); }
                Some(Ok((_, None))) => {}
                Some(Err(err)) => tracing::warn!(%err, "media fallback task failed"),
                None => break,
            }
        }
    }
    while let Ok(msg) = billing_rx.try_recv() {
        handle_billing(storage, meta, &mut reservations, msg);
    }
    done
}

fn format_video_note(name: &str, frames: usize, audio_tr: Option<&str>) -> String {
    match audio_tr {
        Some(tr) => format!(
            "[Video fallback for {name}: extracted {frames} keyframes]\n[Video audio transcript]\n{tr}"
        ),
        None => format!("[Video fallback for {name}: extracted {frames} keyframes]"),
    }
}

fn apply_results(
    history: &mut [NodeRecord],
    plan: FallbackPlanCfg,
    completed: &HashMap<FallbackJobKey, FallbackJobResult>,
    out: &mut MediaFallbackOutcome,
) {
    for node in history.iter_mut().filter(|n| n.role == NodeRole::User) {
        let atts = parse_node_attachments(node.provider_meta_json.as_deref());
        if atts.is_empty() {
            continue;
        }
        let (mut kept, mut extra, mut notes) = (Vec::new(), Vec::new(), Vec::new());
        for att in atts {
            let Some(kind) = plan.classify(&att) else {
                kept.push(att);
                continue;
            };
            match completed.get(&(att.blake3_hex.clone(), kind)) {
                Some(FallbackJobResult::Audio(tr)) => {
                    notes.push(format!("[Audio transcript of {}]\n{tr}", att.name));
                    out.handled_hashes.insert(att.blake3_hex);
                }
                Some(FallbackJobResult::Video(frames, audio_tr)) => {
                    extra.extend(rename_keyframes_for_video(frames, &att.name));
                    notes.push(format_video_note(
                        &att.name,
                        frames.len(),
                        audio_tr.as_deref(),
                    ));
                    out.handled_hashes.insert(att.blake3_hex);
                }
                None => kept.push(att),
            }
        }
        apply_node_fallback_updates(node, kept, extra, &notes);
    }
}

async fn try_video_fallback(
    data_dir: &Path,
    att: &StoredAttachment,
    ctx: &SttCtx,
    ffmpeg_sem: &Semaphore,
) -> Option<FallbackJobResult> {
    let kf = extract_video_keyframes_cached(data_dir, att, ffmpeg_sem);
    let au = async {
        let audio_att = extract_video_audio_cached(data_dir, att, ffmpeg_sem).await?;
        transcribe_audio_cached(data_dir, &audio_att, ctx).await
    };
    let (frames, audio_tr) = tokio::join!(kf, au);
    (!frames.is_empty() || audio_tr.is_some()).then_some(FallbackJobResult::Video(frames, audio_tr))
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
        Some(Err(_)) | None => json!({}),
    };
    if let Some(obj) = meta.as_object_mut() {
        obj.insert("attachments".to_owned(), json!(kept_atts));
        node.provider_meta_json = Some(meta.to_string());
    }
}

async fn call_stt_trimmed(
    client: &reqwest::Client,
    stt: &PreparedStt,
    att: &StoredAttachment,
    bytes: &[u8],
) -> BistreResult<(Option<u64>, UsageMetrics, String)> {
    let (provider, keys, model, cfg) = (&stt.provider, &stt.keys, &stt.model, &stt.cfg);
    let resp = match cfg.dialect {
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            transcribe_openai_audio(client, provider, keys, model, att, bytes, cfg).await?
        }
        ProviderDialect::GoogleGemini => {
            transcribe_gemini_audio(client, provider, keys, model, att, bytes, cfg).await?
        }
        ProviderDialect::Anthropic => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "stt_unsupported_dialect",
            ));
        }
    };
    let trimmed: String = resp
        .text
        .trim()
        .chars()
        .take(MAX_TRANSCRIPT_BYTES)
        .collect();
    if trimmed.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "stt_empty_text",
        ));
    }
    Ok((resp.reported_seconds, resp.usage, trimmed))
}

async fn transcribe_audio_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    ctx: &SttCtx,
) -> Option<String> {
    let cache_path = cache_dir_for(data_dir, &att.blake3_hex).join("transcript.txt");
    if !ctx.policy.private_requests
        && let Ok(cached) = std::fs::read_to_string(&cache_path)
        && !cached.trim().is_empty()
    {
        return Some(cached);
    }
    let stt = ctx.stt.as_ref()?;
    let bytes: Arc<[u8]> = Arc::from(crate::off_worker::in_place(|| {
        read_attachment_bytes(
            data_dir,
            att,
            usize::try_from(MAX_ATTACHMENT_BYTES).unwrap_or(usize::MAX),
        )
    })?);
    let Ok(permit) = ctx.stt_sem.acquire().await else {
        return None;
    };
    let trimmed = match run_billed_stt(ctx, stt, att, &bytes).await {
        Ok(text) => text,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "audio fallback transcription skipped"
            );
            return None;
        }
    };
    drop(permit);
    if !ctx.policy.private_requests
        && let Err(err) = bistre_protocol::atomic_write_bytes(&cache_path, trimmed.as_bytes())
    {
        tracing::debug!(%err, "audio transcript cache write skipped");
    }
    Some(trimmed)
}

async fn run_billed_stt(
    ctx: &SttCtx,
    stt: &PreparedStt,
    att: &StoredAttachment,
    bytes: &Arc<[u8]>,
) -> BistreResult<String> {
    let tok = ctx.next_token.fetch_add(1, Ordering::Relaxed);
    let (tx, rx) = oneshot::channel();
    ctx.billing_tx
        .send(BillingMsg::Reserve(
            tok,
            att.mime_type.clone(),
            Arc::clone(bytes),
            tx,
        ))
        .await
        .map_err(|_| BistreError::new(DiagnosticKey::ProviderRequestFailed))?;
    rx.await
        .map_err(|_| BistreError::new(DiagnosticKey::ProviderRequestFailed))??;
    let res = call_stt_trimmed(&ctx.client, stt, att, bytes).await;
    let settlement = match &res {
        Ok(v) => Some(v.clone()),
        Err(_) => None,
    };
    if ctx
        .billing_tx
        .send(BillingMsg::Finish(tok, settlement))
        .await
        .is_err()
    {
        tracing::debug!("stt billing channel closed");
    }
    res.map(|(_, _, text)| text)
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
    let stt = PreparedStt {
        provider: provider.clone(),
        keys: keys.clone(),
        model: model.to_owned(),
        cfg: MediaHttpConfig::load(storage, provider)?,
    };
    let reservation = SttReservation::reserve(
        storage,
        provider,
        model,
        catalog_rates,
        &att.mime_type,
        wav_bytes,
    )?;
    let (secs, usage, trimmed) = call_stt_trimmed(client, &stt, &att, wav_bytes).await?;
    reservation.settle(secs, &usage, &trimmed);
    Ok(trimmed)
}
