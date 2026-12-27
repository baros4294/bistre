//! The media protocol's wire shapes (ADR-0019, Spec 02 §7): one internal form for
//! generated images, audio, and video, read from every provider's reply shape.
//!
//! - In a chat reply: Chat Completions `delta.images[].image_url.url` (data URLs) and
//!   `delta.audio` (`data` as 24 kHz 16-bit mono PCM chunks, `transcript` as the reply text);
//!   Gemini `generateContent` `inlineData` parts and Interactions `step.delta` media deltas.
//!   Thought parts are never kept.
//! - Image and video job request/response codecs live in [`super::media_wire_gen`] and are
//!   re-exported here.
//!
//! Every reply is bounded: at most [`MAX_MEDIA_ITEMS`] files and [`MAX_MEDIA_BYTES`] in all.

use std::borrow::Cow;
use std::collections::BTreeMap;

use base64::Engine as _;
use bistre_protocol::{NodeRecord, NodeRole, ProviderDialect, StoredAttachment};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

pub(crate) use super::media_wire_gen::{
    ImageApi, ImageReply, image_reply_media, image_request, openai_image_edits_multipart,
    openrouter_media_privacy,
};
pub(crate) use super::media_wire_video::{
    GeminiInteractionReply, JobState, VideoApi, VideoJobReply, gemini_interaction_media,
    gemini_video_request, job_id, job_state,
};
use crate::attachments::parse_node_attachments;
#[cfg(test)]
pub(crate) use crate::media_pick::ImagePick;
pub(crate) use crate::media_pick::{MediaPick, PickWire};
use crate::registry::{Modality, ModalitySet};

/// Most files one reply keeps.
pub(crate) const MAX_MEDIA_ITEMS: usize = 16;
/// Most bytes of media one reply keeps, all files together.
pub(crate) const MAX_MEDIA_BYTES: usize = 64 * 1024 * 1024;
/// Chat Completions streams spoken replies as 16-bit mono PCM at this rate.
pub(crate) const CHAT_AUDIO_RATE_HZ: u32 = 24_000;

/// One generated file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct GeneratedMedia {
    pub(crate) mime_type: String,
    pub(crate) bytes: Vec<u8>,
}

/// Where a generated file is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum MediaRef {
    Inline(GeneratedMedia),
    /// To download; `None` lets the bytes name their type.
    Url {
        url: String,
        mime_type: Option<String>,
    },
}

pub(super) fn decode_b64(data: &str) -> Option<Vec<u8>> {
    crate::events::ok_or_log(
        base64::engine::general_purpose::STANDARD.decode(data.trim()),
        |err| tracing::debug!(%err, "media part is not base64"),
    )
}

/// A `data:<mime>;base64,<data>` URL as a file; any other URL is left to download.
pub(crate) fn media_ref_of_url(url: &str, mime_type: Option<&str>) -> Option<MediaRef> {
    if let Some(rest) = url.strip_prefix("data:") {
        let (head, data) = rest.split_once(',')?;
        let mime = head.strip_suffix(";base64")?;
        return Some(MediaRef::Inline(GeneratedMedia {
            mime_type: mime.to_owned(),
            bytes: decode_b64(data)?,
        }));
    }
    (url.starts_with("https://") || url.starts_with("http://")).then(|| MediaRef::Url {
        url: url.to_owned(),
        mime_type: mime_type.map(ToOwned::to_owned),
    })
}

pub(super) fn inline_media(mime: Option<&str>, data: Option<&str>) -> Option<MediaRef> {
    let mime = mime?;
    let kind = mime.split('/').next()?;
    if !matches!(kind, "image" | "audio" | "video") {
        return None;
    }
    Some(MediaRef::Inline(GeneratedMedia {
        mime_type: mime.to_owned(),
        bytes: decode_b64(data?)?,
    }))
}

#[derive(Deserialize)]
struct ChatMediaFrame<'a> {
    #[serde(borrow)]
    choices: Option<Vec<ChatMediaChoice<'a>>>,
}

#[derive(Deserialize)]
struct ChatMediaChoice<'a> {
    #[serde(borrow)]
    delta: Option<ChatMediaDelta<'a>>,
    #[serde(borrow)]
    message: Option<ChatMediaDelta<'a>>,
}

#[derive(Deserialize)]
struct ChatMediaDelta<'a> {
    #[serde(borrow)]
    images: Option<Vec<ChatDeltaImage<'a>>>,
    #[serde(borrow)]
    audio: Option<ChatDeltaAudio<'a>>,
}

#[derive(Deserialize)]
struct ChatDeltaImage<'a> {
    #[serde(borrow)]
    image_url: Option<ChatDeltaImageUrl<'a>>,
}

#[derive(Deserialize)]
struct ChatDeltaImageUrl<'a> {
    #[serde(borrow)]
    url: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct ChatDeltaAudio<'a> {
    #[serde(borrow)]
    data: Option<Cow<'a, str>>,
    #[serde(borrow)]
    transcript: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct GeminiMediaFrame<'a> {
    #[serde(borrow)]
    event_type: Option<Cow<'a, str>>,
    #[serde(borrow)]
    delta: Option<GeminiStepDelta<'a>>,
    #[serde(borrow)]
    candidates: Option<Vec<GeminiMediaCandidate<'a>>>,
}

#[derive(Deserialize)]
struct GeminiStepDelta<'a> {
    #[serde(borrow)]
    mime_type: Option<Cow<'a, str>>,
    #[serde(borrow)]
    data: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct GeminiMediaCandidate<'a> {
    #[serde(borrow)]
    content: Option<GeminiMediaContent<'a>>,
}

#[derive(Deserialize)]
struct GeminiMediaContent<'a> {
    #[serde(borrow)]
    parts: Option<Vec<GeminiMediaPart<'a>>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GeminiMediaPart<'a> {
    thought: Option<bool>,
    #[serde(borrow)]
    inline_data: Option<GeminiMediaInlineData<'a>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GeminiMediaInlineData<'a> {
    #[serde(borrow)]
    mime_type: Option<Cow<'a, str>>,
    #[serde(borrow)]
    data: Option<Cow<'a, str>>,
}

/// Collects the media of one streamed chat reply.
#[derive(Debug, Default)]
pub(crate) struct MediaCollector {
    items: Vec<GeneratedMedia>,
    pcm: Vec<u8>,
    bytes: usize,
    /// Whether a file was left out by the bounds.
    pub(crate) dropped: bool,
}

impl MediaCollector {
    fn room_for(&mut self, len: usize) -> bool {
        let fits =
            self.items.len() < MAX_MEDIA_ITEMS && self.bytes.saturating_add(len) <= MAX_MEDIA_BYTES;
        if fits {
            self.bytes += len;
        } else {
            self.dropped = true;
        }
        fits
    }

    fn keep(&mut self, found: Option<MediaRef>) {
        // A chat reply's media is inline; a URL in a chat reply is not fetched.
        if let Some(MediaRef::Inline(media)) = found
            && self.room_for(media.bytes.len())
        {
            self.items.push(media);
        }
    }

    /// Reads one raw JSON stream frame; returns the spoken reply's transcript text, if any.
    pub(crate) fn absorb(&mut self, dialect: ProviderDialect, payload: &str) -> Option<String> {
        match dialect {
            ProviderDialect::CustomOpenAi | ProviderDialect::OpenAi => {
                if !payload.contains("\"images\"") && !payload.contains("\"audio\"") {
                    return None;
                }
                self.absorb_chat(payload)
            }
            ProviderDialect::GoogleGemini => {
                if !payload.contains("\"inlineData\"") && !payload.contains("\"mime_type\"") {
                    return None;
                }
                self.absorb_gemini(payload);
                None
            }
            ProviderDialect::Anthropic | ProviderDialect::Unknown => None,
        }
    }

    fn absorb_chat(&mut self, payload: &str) -> Option<String> {
        let Ok(frame) = serde_json::from_str::<ChatMediaFrame<'_>>(payload) else {
            return None;
        };
        let mut transcript = String::new();
        for choice in frame.choices? {
            let Some(delta) = choice.delta.or(choice.message) else {
                continue;
            };
            for image in delta.images.into_iter().flatten() {
                let url = image.image_url.and_then(|u| u.url);
                self.keep(url.as_deref().and_then(|u| media_ref_of_url(u, None)));
            }
            if let Some(audio) = delta.audio {
                if let Some(chunk) = audio.data.as_deref().and_then(decode_b64)
                    && self.room_for(chunk.len())
                {
                    self.pcm.extend_from_slice(&chunk);
                }
                if let Some(t) = audio.transcript.as_deref() {
                    transcript.push_str(t);
                }
            }
        }
        (!transcript.is_empty()).then_some(transcript)
    }

    fn absorb_gemini(&mut self, payload: &str) {
        let Ok(frame) = serde_json::from_str::<GeminiMediaFrame<'_>>(payload) else {
            return;
        };
        if frame.event_type.as_deref() == Some("step.delta")
            && let Some(delta) = frame.delta
        {
            self.keep(inline_media(
                delta.mime_type.as_deref(),
                delta.data.as_deref(),
            ));
            return;
        }
        let parts = frame
            .candidates
            .and_then(|mut c| (!c.is_empty()).then(|| c.swap_remove(0)))
            .and_then(|c| c.content)
            .and_then(|c| c.parts);
        for part in parts.into_iter().flatten() {
            if part.thought == Some(true) {
                continue;
            }
            if let Some(data) = part.inline_data {
                self.keep(inline_media(
                    data.mime_type.as_deref(),
                    data.data.as_deref(),
                ));
            }
        }
    }

    /// Returns `true` when any inline image or audio chunk has been collected.
    pub(crate) fn has_items(&self) -> bool {
        !self.items.is_empty() || !self.pcm.is_empty()
    }

    /// The reply's files; streamed PCM becomes one WAV file.
    pub(crate) fn finish(mut self) -> Vec<GeneratedMedia> {
        if !self.pcm.is_empty() {
            self.items.push(GeneratedMedia {
                mime_type: "audio/wav".to_owned(),
                bytes: crate::voice::wrap_pcm16_as_wav(&self.pcm, CHAT_AUDIO_RATE_HZ),
            });
        }
        self.items
    }
}

/// Audio configuration field for Chat Completions spoken output.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct ChatAudioOutputConfig {
    pub(crate) voice: String,
    pub(crate) format: &'static str,
}

/// Typed Chat Completions fields that ask a model for image or spoken output besides text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub(crate) struct ChatOutputConfig {
    pub(crate) modalities: Vec<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) audio: Option<ChatAudioOutputConfig>,
}

/// Chat Completions fields that ask a model for image or spoken output besides text.
pub(crate) fn chat_output_fields(
    media_out: ModalitySet,
    writes_text: bool,
    voice: Option<&str>,
) -> Option<ChatOutputConfig> {
    let mut modalities = Vec::new();
    if media_out.contains(Modality::Image) {
        modalities.push("image");
    }
    if media_out.contains(Modality::Audio) {
        modalities.push("audio");
    }
    if modalities.is_empty() {
        return None;
    }
    if writes_text {
        modalities.push("text");
    }
    let audio = media_out.contains(Modality::Audio).then(|| {
        let voice =
            crate::voice::voice_or_default(ProviderDialect::CustomOpenAi, voice.unwrap_or(""));
        ChatAudioOutputConfig {
            voice: voice.to_owned(),
            format: "pcm16",
        }
    });
    Some(ChatOutputConfig { modalities, audio })
}

fn splice_node_attachments(
    node_id: &str,
    existing_json: Option<&str>,
    attachments: &[StoredAttachment],
) -> Option<String> {
    let mut meta: BTreeMap<Cow<'_, str>, Cow<'_, RawValue>> = BTreeMap::new();
    if let Some(raw) = existing_json {
        let Ok(parsed) = serde_json::from_str::<BTreeMap<Cow<'_, str>, &RawValue>>(raw) else {
            tracing::warn!(node = %node_id, "message metadata unreadable; generated files not resent");
            return None;
        };
        for (k, v) in parsed {
            meta.insert(k, Cow::Borrowed(v));
        }
    }
    let Ok(att_raw) = serde_json::value::to_raw_value(attachments) else {
        tracing::warn!(node = %node_id, "generated attachments failed to encode");
        return None;
    };
    meta.insert(Cow::Borrowed("attachments"), Cow::Owned(att_raw));
    match serde_json::to_string(&meta) {
        Ok(encoded) => Some(encoded),
        Err(err) => {
            tracing::warn!(node = %node_id, %err, "message metadata failed to encode");
            None
        }
    }
}

/// Sends each reply's generated files back to the model the one way every dialect takes
/// media: as attachments of the next user message, for the kinds the catalog says the
/// model reads. A reply with files and no text gets a note naming them, since several
/// providers reject an empty assistant turn.
pub(crate) fn carry_generated_media(history: &mut [NodeRecord], reads: Option<ModalitySet>) {
    let mut remaining = history;
    while let Some((cur, rest)) = remaining.split_first_mut() {
        remaining = rest;
        if cur.role != NodeRole::Assistant {
            continue;
        }
        let made = parse_node_attachments(cur.provider_meta_json.as_deref());
        if made.is_empty() {
            continue;
        }
        if cur.content.trim().is_empty() {
            let names: Vec<&str> = made.iter().map(|a| a.name.as_str()).collect();
            cur.content = format!("[Generated files: {}]", names.join(", "));
        }
        let carried: Vec<StoredAttachment> = made
            .into_iter()
            .filter(|a| reads.is_some_and(|r| kind_of(&a.mime_type).is_some_and(|k| r.contains(k))))
            .collect();
        if carried.is_empty() {
            continue;
        }
        let Some(next) = remaining.iter_mut().find(|n| n.role == NodeRole::User) else {
            continue;
        };
        let mut all = carried;
        all.extend(parse_node_attachments(next.provider_meta_json.as_deref()));
        if let Some(updated) =
            splice_node_attachments(&next.id, next.provider_meta_json.as_deref(), &all)
        {
            next.provider_meta_json = Some(updated);
        }
    }
}

/// The kind of file a MIME type names, for the catalog's modality lists.
fn kind_of(mime_type: &str) -> Option<Modality> {
    match mime_type.split('/').next()? {
        "image" => Some(Modality::Image),
        "audio" => Some(Modality::Audio),
        "video" => Some(Modality::Video),
        _ => None,
    }
}

/// The file extension for a generated file's type.
pub(crate) fn extension_for(mime: &str) -> &'static str {
    let base = mime.split(';').next().unwrap_or_default().trim();
    match base.to_ascii_lowercase().as_str() {
        "image/png" => "png",
        "image/jpeg" | "image/jpg" => "jpg",
        "image/webp" => "webp",
        "image/gif" => "gif",
        "audio/wav" | "audio/x-wav" | "audio/wave" => "wav",
        "audio/mpeg" | "audio/mp3" => "mp3",
        "audio/ogg" => "ogg",
        "audio/flac" | "audio/x-flac" => "flac",
        "audio/aac" => "aac",
        "audio/opus" => "opus",
        "video/mp4" => "mp4",
        "video/webm" => "webm",
        "video/quicktime" => "mov",
        _ => "bin",
    }
}

#[cfg(test)]
#[path = "media_wire_tests.rs"]
mod tests;
