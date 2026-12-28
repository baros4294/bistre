//! Audio and video attachment fallbacks for models that do not natively read audio/video.

mod video_extract;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, ProviderDialect,
    ProviderProfile, StoredAttachment, UsageMetrics,
};
use bistre_storage::StorageHandle;
use serde::de::IgnoredAny;
use serde::{Serialize, ser::SerializeMap};
use serde_json::value::RawValue;
use tokio::sync::Semaphore;

use super::attachment_multipart::read_attachment_bytes_capped;
use super::attachment_upload::join_all_ordered;
use super::media_gen_http::MediaHttpConfig;
use super::media_stt_http::{transcribe_gemini_audio, transcribe_openai_audio};
use super::stt_billing::{SttReservation, resolve_stt_model};
use crate::attachments::{
    MAX_ATTACHMENT_BYTES, dialect_supports_attachment_natively, parse_node_attachments,
};
use crate::credentials::KeyRing;
use crate::privacy_policy::FallbackPolicy;
use crate::registry::{Modality, ModalitySet, ModelRates};

#[cfg(all(test, unix))]
pub(crate) use video_extract::override_ffmpeg_for_test;
use video_extract::{
    cache_dir_for, extract_video_audio_cached, extract_video_keyframes_cached, format_video_note,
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

#[derive(Clone, Copy)]
struct SttRunner<'a> {
    storage: &'a Arc<StorageHandle>,
    client: &'a crate::http_clients::HttpClient,
    stt: Option<&'a PreparedStt>,
    policy: FallbackPolicy,
    stt_sem: &'a Semaphore,
}

async fn load_fallback_policy_and_stt(
    storage: &Arc<StorageHandle>,
    fallback_audio_provider: Option<(&ProviderProfile, &str)>,
) -> Option<(FallbackPolicy, Option<PreparedStt>)> {
    let st_init = Arc::clone(storage);
    let fb_owned = fallback_audio_provider.map(|(p, k)| (p.clone(), k.to_owned()));
    crate::events::ok_or_warn(
        crate::off_worker::blocking(move || {
            let fb_ref = fb_owned.as_ref().map(|(p, k)| (p, k.as_str()));
            let policy = FallbackPolicy::load(&st_init, fb_ref.map(|(p, _)| p.id.as_str()));
            let stt = prepare_stt(&st_init, fb_ref);
            Ok((policy, stt))
        })
        .await,
        "media fallback preparation failed",
    )
}

/// Applies audio transcription and video keyframe extraction fallbacks to `history` in place
/// (ephemeral outbound copy only) for attachments unsupported natively by `(dialect, reads)`.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable fallback inputs avoid bundling unrelated transport state."
)]
pub(crate) async fn prepare_history_media_fallbacks(
    storage: &Arc<StorageHandle>,
    client: &crate::http_clients::HttpClient,
    data_dir: &Path,
    dialect: ProviderDialect,
    base_url: &str,
    reads: Option<ModalitySet>,
    fallback_audio_provider: Option<(&ProviderProfile, &str)>,
    history: &mut [NodeRecord],
) -> MediaFallbackOutcome {
    let Some((policy, stt)) = load_fallback_policy_and_stt(storage, fallback_audio_provider).await
    else {
        return MediaFallbackOutcome::default();
    };
    let plan = FallbackPlanCfg {
        dialect,
        openrouter: bistre_protocol::dialect::is_openrouter_base(base_url),
        reads,
        accepts_images: reads.is_none_or(|m| m.contains(Modality::Image)),
        policy,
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

    let stt_sem = Semaphore::new(MAX_CONCURRENT_STT);
    let ffmpeg_sem = Semaphore::new(MAX_CONCURRENT_FFMPEG);
    let runner = SttRunner {
        storage,
        client,
        stt: stt.as_ref(),
        policy: plan.policy,
        stt_sem: &stt_sem,
    };
    let futs: Vec<_> = jobs
        .into_iter()
        .map(|(key, att)| {
            let ffmpeg = &ffmpeg_sem;
            async move {
                let res = match key.1 {
                    FallbackMediaKind::Audio => transcribe_audio_cached(data_dir, &att, runner)
                        .await
                        .map(FallbackJobResult::Audio),
                    FallbackMediaKind::Video => {
                        try_video_fallback(data_dir, &att, runner, ffmpeg).await
                    }
                };
                (key, res)
            }
        })
        .collect();
    let completed: HashMap<_, _> = join_all_ordered(futs)
        .await
        .into_iter()
        .filter_map(|(k, r)| r.map(|v| (k, v)))
        .collect();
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
    runner: SttRunner<'_>,
    ffmpeg_sem: &Semaphore,
) -> Option<FallbackJobResult> {
    let kf = extract_video_keyframes_cached(data_dir, att, ffmpeg_sem);
    let au = async {
        let audio_att = extract_video_audio_cached(data_dir, att, ffmpeg_sem).await?;
        transcribe_audio_cached(data_dir, &audio_att, runner).await
    };
    let (frames, audio_tr) = tokio::join!(kf, au);
    (!frames.is_empty() || audio_tr.is_some()).then_some(FallbackJobResult::Video(frames, audio_tr))
}

struct NodeMetaWithAttachments<'a> {
    attachments: &'a [StoredAttachment],
    extra: BTreeMap<String, Box<RawValue>>,
}

impl Serialize for NodeMetaWithAttachments<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(1 + self.extra.len()))?;
        map.serialize_entry("attachments", self.attachments)?;
        for (k, v) in &self.extra {
            map.serialize_entry(k, v)?;
        }
        map.end()
    }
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
    let mut extra = match node.provider_meta_json.as_deref() {
        None => BTreeMap::new(),
        Some(raw) => match serde_json::from_str::<BTreeMap<String, Box<RawValue>>>(raw) {
            Ok(map) => map,
            Err(_) if serde_json::from_str::<IgnoredAny>(raw).is_ok() => return,
            Err(_) => BTreeMap::new(),
        },
    };
    extra.remove("attachments");
    let updated = NodeMetaWithAttachments {
        attachments: &kept_atts,
        extra,
    };
    match serde_json::to_string(&updated) {
        Ok(encoded) => node.provider_meta_json = Some(encoded),
        Err(err) => tracing::warn!(%err, "media fallback metadata encode skipped"),
    }
}

async fn call_stt_trimmed(
    client: &crate::http_clients::HttpClient,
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
        ProviderDialect::Anthropic | ProviderDialect::Unknown => {
            return Err(crate::tool_spill::err_provider("stt_unsupported_dialect"));
        }
    };
    let trimmed: String = resp
        .text
        .trim()
        .chars()
        .take(MAX_TRANSCRIPT_BYTES)
        .collect();
    if trimmed.is_empty() {
        return Err(crate::tool_spill::err_provider("stt_empty_text"));
    }
    Ok((resp.reported_seconds, resp.usage, trimmed))
}

async fn reserve_and_transcribe(
    storage: &Arc<StorageHandle>,
    client: &crate::http_clients::HttpClient,
    stt: &PreparedStt,
    catalog_rates: Option<ModelRates>,
    att: &StoredAttachment,
    bytes: &[u8],
) -> BistreResult<String> {
    let reservation = SttReservation::reserve_async(
        storage,
        &stt.provider,
        &stt.model,
        catalog_rates,
        &att.mime_type,
        bytes,
    )
    .await?;
    match call_stt_trimmed(client, stt, att, bytes).await {
        Ok((secs, usage, text)) => {
            reservation.settle_async(secs, &usage, &text).await;
            Ok(text)
        }
        Err(err) => {
            reservation.release_async().await;
            Err(err)
        }
    }
}

fn read_cached_transcript(path: &Path) -> Option<String> {
    match bistre_protocol::read_bounded_to_string(path, MAX_TRANSCRIPT_BYTES) {
        Ok(cached) if !cached.trim().is_empty() => Some(cached),
        Ok(_) => None,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => {
            tracing::debug!(%err, "audio transcript cache read skipped");
            None
        }
    }
}

async fn transcribe_audio_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    runner: SttRunner<'_>,
) -> Option<String> {
    let cache_path = cache_dir_for(data_dir, &att.blake3_hex).join("transcript.txt");
    if !runner.policy.private_requests {
        let read_path = cache_path.clone();
        if let Some(cached) = crate::events::ok_or_debug(
            crate::off_worker::blocking(move || Ok(read_cached_transcript(&read_path))).await,
            "audio transcript cache lookup skipped",
        )
        .flatten()
        {
            return Some(cached);
        }
    }
    let stt = runner.stt?;
    let (dir, att_owned) = (data_dir.to_path_buf(), att.clone());
    let bytes = crate::events::ok_or_debug(
        crate::off_worker::blocking(move || Ok(read_attachment_bytes_capped(&dir, &att_owned)))
            .await,
        "audio attachment read skipped",
    )
    .flatten()?;
    let Ok(permit) = runner.stt_sem.acquire().await else {
        return None;
    };
    let res = reserve_and_transcribe(runner.storage, runner.client, stt, None, att, &bytes).await;
    drop(permit);
    let trimmed = crate::events::ok_or_warn(res, "audio fallback transcription skipped")?;
    if !runner.policy.private_requests {
        let payload = trimmed.as_bytes().to_vec();
        if let Err(err) = crate::off_worker::blocking(move || {
            bistre_protocol::atomic_write_bytes(&cache_path, &payload)
                .map_err(|e| crate::tool_spill::err_internal(format!("transcript_cache_write:{e}")))
        })
        .await
        {
            crate::events::debug_err(&err, "audio transcript cache write skipped");
        }
    }
    Some(trimmed)
}

/// Transcribes an ephemeral in-memory WAV clip (desktop dictation fallback) through an
/// audio-capable provider with audio-duration Wallet Shield billing and zero disk persistence.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable dictation STT parameters keep billing and transport isolated."
)]
pub(crate) async fn transcribe_ephemeral_wav(
    storage: &Arc<StorageHandle>,
    client: &crate::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    catalog_rates: Option<ModelRates>,
    wav_bytes: &[u8],
) -> BistreResult<String> {
    let len = u64::try_from(wav_bytes.len()).unwrap_or(u64::MAX);
    if wav_bytes.is_empty() || len > MAX_ATTACHMENT_BYTES {
        return Err(crate::tool_spill::err_invalid("dictation_invalid_wav"));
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
    let (st_cfg, prov_cfg) = (Arc::clone(storage), provider.clone());
    let cfg =
        crate::off_worker::blocking(move || MediaHttpConfig::load(&st_cfg, &prov_cfg)).await?;
    let stt = PreparedStt {
        provider: provider.clone(),
        keys: keys.clone(),
        model: model.to_owned(),
        cfg,
    };
    reserve_and_transcribe(storage, client, &stt, catalog_rates, &att, wav_bytes).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_attachment(id: &str, name: &str) -> StoredAttachment {
        StoredAttachment {
            id: id.to_owned(),
            name: name.to_owned(),
            mime_type: "image/png".to_owned(),
            blake3_hex: "aa".repeat(32),
            blob_rel_path: format!("blobs/{id}.png"),
            size_bytes: 42,
        }
    }

    fn sample_user_node(meta: Option<&str>) -> NodeRecord {
        NodeRecord {
            id: "n1".to_owned(),
            thread_id: "t1".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "hello".to_owned(),
            provider_meta_json: meta.map(str::to_owned),
            created_at_ms: 1,
        }
    }

    #[test]
    fn apply_node_fallback_updates_preserves_exact_metadata_wire_format()
    -> Result<(), Box<dyn std::error::Error>> {
        let kept = sample_attachment("a1", "kept.png");
        let extra = sample_attachment("a2", "frame1.png");
        let mut node = sample_user_node(Some(
            r#"{"z_flag":true,"attachments":[{"old":1}],"a_nested":{"k":"v"}}"#,
        ));
        apply_node_fallback_updates(
            &mut node,
            vec![kept.clone()],
            vec![extra.clone()],
            &["[Audio transcript of clip.mp3]\nhello".to_owned()],
        );
        let expected_atts = serde_json::to_string(&[kept, extra])?;
        assert_eq!(
            node.provider_meta_json.as_deref(),
            Some(
                format!(
                    r#"{{"attachments":{expected_atts},"a_nested":{{"k":"v"}},"z_flag":true}}"#
                )
                .as_str()
            )
        );
        assert_eq!(
            node.content,
            "hello\n\n[Audio transcript of clip.mp3]\nhello"
        );

        let mut non_object = sample_user_node(Some("[1,2,3]"));
        apply_node_fallback_updates(
            &mut non_object,
            Vec::new(),
            Vec::new(),
            &["note".to_owned()],
        );
        assert_eq!(non_object.provider_meta_json.as_deref(), Some("[1,2,3]"));
        Ok(())
    }
}
