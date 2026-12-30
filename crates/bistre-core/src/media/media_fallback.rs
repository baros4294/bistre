//! Audio and video attachment fallbacks for models that do not natively read audio/video.

mod audio_stt;
mod video_extract;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;

use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect, ProviderProfile, StoredAttachment};
use bistre_storage::StorageHandle;
use serde::de::IgnoredAny;
use serde::{Serialize, ser::SerializeMap};
use serde_json::value::RawValue;
use tokio::sync::Semaphore;

use super::attachment_upload::join_all_ordered;
use crate::attachments::{dialect_supports_attachment_natively, parse_node_attachments};
use crate::privacy_policy::FallbackPolicy;
use crate::registry::{Modality, ModalitySet};
#[cfg(test)]
pub(crate) use audio_stt::transcribe_ephemeral_wav;
pub(crate) use audio_stt::{
    PreparedStt, transcribe_local_ephemeral_wav, transcribe_prepared_ephemeral_wav,
};
use audio_stt::{SttRunner, load_fallback_policy_and_stt, transcribe_audio_cached};

#[cfg(all(test, unix))]
pub(crate) use video_extract::override_ffmpeg_for_test;
use video_extract::{
    extract_video_audio_cached, extract_video_keyframes_cached, format_video_note,
    rename_keyframes_for_video,
};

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
        if att.blake3_hex.is_empty()
            || dialect_supports_attachment_natively(att, self.dialect, self.openrouter, self.reads)
        {
            return None;
        }
        let mime = att.mime_type.trim().as_bytes();
        if mime
            .get(..6)
            .is_some_and(|p| p.eq_ignore_ascii_case(b"audio/"))
        {
            Some(FallbackMediaKind::Audio)
        } else if mime
            .get(..6)
            .is_some_and(|p| p.eq_ignore_ascii_case(b"video/"))
            && self.accepts_images
            && !self.policy.private_requests
        {
            Some(FallbackMediaKind::Video)
        } else {
            None
        }
    }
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

#[cfg(test)]
mod tests;
