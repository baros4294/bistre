//! Typed Serde request/response wire codecs for video generation jobs (`/videos`,
//! `/contents/generations/tasks`) and Gemini Interactions video endpoints (ADR-0019, Spec 02 §7).

use std::borrow::Cow;

use base64::Engine as _;
use serde::Serialize;
use serde::ser::SerializeMap;
use serde_json::value::RawValue;

use super::media_pick::VideoWireFields;
use super::media_wire::{
    GeneratedMedia, MAX_MEDIA_ITEMS, MediaRef, inline_media, media_ref_of_url,
};
use super::media_wire_gen::{ImageUrlRef, OpenRouterPrivacyProvider};

/// Which video job API a provider speaks; an `OpenAI`-shaped provider that answers 404 on
/// one is tried on the next.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum VideoApi {
    /// `POST /videos`, poll `GET /videos/{id}`.
    Videos,
    /// `POST /contents/generations/tasks`, poll `GET /contents/generations/tasks/{id}`.
    Tasks,
}

#[derive(Debug, Serialize)]
pub(crate) struct VideosFrameEntry<'a> {
    #[serde(rename = "type")]
    pub(crate) kind: &'static str,
    pub(crate) image_url: ImageUrlRef<'a>,
    pub(crate) frame_type: &'static str,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum TaskContentEntry<'a> {
    Text {
        #[serde(rename = "type")]
        kind: &'static str,
        text: &'a str,
    },
    Image {
        #[serde(rename = "type")]
        kind: &'static str,
        image_url: ImageUrlRef<'a>,
        role: &'static str,
    },
}

/// Typed request body that starts a video generation job.
#[derive(Debug)]
pub(crate) enum VideoSubmitRequest<'a> {
    Videos {
        model: &'a str,
        prompt: &'a str,
        frame_images: Option<Vec<VideosFrameEntry<'a>>>,
        options: VideoWireFields<'a>,
        provider: Option<OpenRouterPrivacyProvider>,
    },
    Tasks {
        model: &'a str,
        content: Vec<TaskContentEntry<'a>>,
        options: VideoWireFields<'a>,
        provider: Option<OpenRouterPrivacyProvider>,
    },
}

impl Serialize for VideoSubmitRequest<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        match self {
            Self::Videos {
                model,
                prompt,
                frame_images,
                options,
                provider,
            } => {
                map.serialize_entry("model", model)?;
                map.serialize_entry("prompt", prompt)?;
                if let Some(frames) = frame_images {
                    map.serialize_entry("frame_images", frames)?;
                }
                options.serialize_into_map(&mut map)?;
                if let Some(prov) = provider {
                    map.serialize_entry("provider", prov)?;
                }
            }
            Self::Tasks {
                model,
                content,
                options,
                provider,
            } => {
                map.serialize_entry("model", model)?;
                map.serialize_entry("content", content)?;
                options.serialize_into_map(&mut map)?;
                if let Some(prov) = provider {
                    map.serialize_entry("provider", prov)?;
                }
            }
        }
        map.end()
    }
}

impl VideoApi {
    pub(crate) const ORDER: [Self; 2] = [Self::Videos, Self::Tasks];

    /// The path and typed body that start a job; `frames` holds up to two data URLs
    /// (`first_frame` and optional `last_frame`).
    pub(crate) fn submit<'a>(
        self,
        model: &'a str,
        prompt: &'a str,
        frames: &'a [&'a str],
        options: VideoWireFields<'a>,
        provider: Option<OpenRouterPrivacyProvider>,
    ) -> (&'static str, VideoSubmitRequest<'a>) {
        match self {
            Self::Videos => {
                let list: Vec<VideosFrameEntry<'a>> = frames
                    .iter()
                    .zip(["first_frame", "last_frame"])
                    .map(|(url, frame_type)| VideosFrameEntry {
                        kind: "image_url",
                        image_url: ImageUrlRef { url },
                        frame_type,
                    })
                    .collect();
                (
                    "/videos",
                    VideoSubmitRequest::Videos {
                        model,
                        prompt,
                        frame_images: (!list.is_empty()).then_some(list),
                        options,
                        provider,
                    },
                )
            }
            Self::Tasks => {
                let mut content = Vec::with_capacity(1 + frames.len().min(2));
                content.push(TaskContentEntry::Text {
                    kind: "text",
                    text: prompt,
                });
                for (url, role) in frames.iter().zip(["first_frame", "last_frame"]) {
                    content.push(TaskContentEntry::Image {
                        kind: "image_url",
                        image_url: ImageUrlRef { url },
                        role,
                    });
                }
                (
                    "/contents/generations/tasks",
                    VideoSubmitRequest::Tasks {
                        model,
                        content,
                        options,
                        provider,
                    },
                )
            }
        }
    }

    pub(crate) fn poll_path(self, job_id: &str) -> String {
        match self {
            Self::Videos => format!("/videos/{job_id}"),
            Self::Tasks => format!("/contents/generations/tasks/{job_id}"),
        }
    }

    /// Where a finished job's file is when its status names none.
    pub(crate) fn content_path(self, job_id: &str) -> Option<String> {
        (self == Self::Videos).then(|| format!("/videos/{job_id}/content"))
    }
}

/// A video job's state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum JobState {
    Pending,
    Done {
        media: Vec<MediaRef>,
        /// What the provider says the job cost, in micro-USD.
        cost_micros: Option<i64>,
    },
    /// The provider's own words, bounded.
    Failed(String),
}

/// Typed video job submit/poll reply.
#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
pub(crate) struct VideoJobReply {
    pub(crate) id: Option<String>,
    pub(crate) status: Option<String>,
    pub(crate) unsigned_urls: Option<Vec<String>>,
    pub(crate) urls: Option<Vec<String>>,
    pub(crate) content: Option<VideoJobContent>,
    pub(crate) usage: Option<VideoJobUsage>,
    pub(crate) error: Option<Box<RawValue>>,
}

#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
pub(crate) struct VideoJobContent {
    pub(crate) video_url: Option<String>,
}

#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
pub(crate) struct VideoJobUsage {
    pub(crate) cost: Option<Box<RawValue>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct VideoErrorObject<'a> {
    #[serde(borrow)]
    message: Option<Cow<'a, str>>,
}

/// The id of a started job (`id`, validated against path traversal).
pub(crate) fn job_id(reply: &VideoJobReply) -> Option<String> {
    reply
        .id
        .as_deref()
        .filter(|id| {
            !id.is_empty()
                && *id != "."
                && *id != ".."
                && !id.contains("..")
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        })
        .map(ToOwned::to_owned)
}

fn reported_cost_micros(reply: &VideoJobReply) -> Option<i64> {
    let raw = reply.usage.as_ref()?.cost.as_deref()?.get().trim();
    if raw.starts_with('"') {
        let Ok(decoded) = serde_json::from_str::<String>(raw) else {
            return None;
        };
        return crate::registry::parse_decimal_scaled(&decoded, 6);
    }
    crate::registry::parse_decimal_scaled(raw, 6)
}

fn format_job_error(raw: &RawValue) -> String {
    let text = raw.get().trim();
    if let Ok(s) = serde_json::from_str::<String>(text) {
        return s;
    }
    if let Ok(obj) = serde_json::from_str::<VideoErrorObject<'_>>(text)
        && let Some(msg) = obj.message
    {
        return msg.into_owned();
    }
    text.to_owned()
}

/// Reads a job's status: `completed`/`succeeded` is done; `failed`, `cancelled`,
/// `canceled`, and `expired` are failures; any other status is still running.
pub(crate) fn job_state(reply: &VideoJobReply) -> JobState {
    let raw = reply.status.as_deref().unwrap_or_default();
    let status = raw.to_ascii_lowercase();
    match status.as_str() {
        "completed" | "succeeded" => {
            let urls = reply
                .unsigned_urls
                .iter()
                .flatten()
                .chain(reply.urls.iter().flatten())
                .map(String::as_str)
                .chain(reply.content.as_ref().and_then(|c| c.video_url.as_deref()));
            let mut media: Vec<MediaRef> = Vec::new();
            for url in urls {
                if let Some(found) = media_ref_of_url(url, None)
                    && !media.contains(&found)
                {
                    media.push(found);
                }
            }
            media.truncate(MAX_MEDIA_ITEMS);
            JobState::Done {
                media,
                cost_micros: reported_cost_micros(reply),
            }
        }
        "failed" | "cancelled" | "canceled" | "expired" => {
            let reason = reply.error.as_deref().map_or(status, format_job_error);
            let max = crate::finish::MAX_REASON_CHARS;
            JobState::Failed(reason.chars().take(max).collect())
        }
        _ => JobState::Pending,
    }
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiVideoInputPart<'a> {
    Image {
        #[serde(rename = "type")]
        kind: &'static str,
        mime_type: &'a str,
        data: String,
    },
    Text {
        #[serde(rename = "type")]
        kind: &'static str,
        text: &'a str,
    },
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum GeminiVideoInput<'a> {
    Prompt(&'a str),
    Parts(Vec<GeminiVideoInputPart<'a>>),
}

#[derive(Debug)]
pub(crate) struct GeminiVideoResponseFormat<'a> {
    pub(crate) kind: &'static str,
    pub(crate) options: VideoWireFields<'a>,
}

impl Serialize for GeminiVideoResponseFormat<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        map.serialize_entry("type", self.kind)?;
        self.options.serialize_into_map(&mut map)?;
        map.end()
    }
}

/// Typed request body for Gemini Interactions video generation.
#[derive(Debug, Serialize)]
pub(crate) struct GeminiVideoRequest<'a> {
    pub(crate) model: &'a str,
    pub(crate) input: GeminiVideoInput<'a>,
    pub(crate) response_format: GeminiVideoResponseFormat<'a>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) store: Option<bool>,
}

/// Builds the typed body of a Gemini Interactions video request (up to 2 reference frames).
pub(crate) fn gemini_video_request<'a>(
    model: &'a str,
    prompt: &'a str,
    frames: &'a [GeneratedMedia],
    options: VideoWireFields<'a>,
    private_requests: bool,
) -> GeminiVideoRequest<'a> {
    let input = if frames.is_empty() {
        GeminiVideoInput::Prompt(prompt)
    } else {
        let mut parts: Vec<GeminiVideoInputPart<'a>> = frames
            .iter()
            .take(2)
            .map(|frame| GeminiVideoInputPart::Image {
                kind: "image",
                mime_type: &frame.mime_type,
                data: base64::engine::general_purpose::STANDARD.encode(&frame.bytes),
            })
            .collect();
        parts.push(GeminiVideoInputPart::Text {
            kind: "text",
            text: prompt,
        });
        GeminiVideoInput::Parts(parts)
    };
    GeminiVideoRequest {
        model: model.strip_prefix("models/").unwrap_or(model),
        input,
        response_format: GeminiVideoResponseFormat {
            kind: "video",
            options,
        },
        store: private_requests.then_some(false),
    }
}

/// Typed reply of a Gemini Interactions response (`steps[]` of type `model_output`).
#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
pub(crate) struct GeminiInteractionReply {
    pub(crate) steps: Option<Vec<GeminiInteractionStep>>,
}

#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
pub(crate) struct GeminiInteractionStep {
    #[serde(rename = "type")]
    pub(crate) kind: Option<String>,
    pub(crate) content: Option<Vec<GeminiInteractionBlock>>,
}

#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
pub(crate) struct GeminiInteractionBlock {
    pub(crate) mime_type: Option<String>,
    pub(crate) uri: Option<String>,
    pub(crate) data: Option<String>,
}

/// The media of a Gemini Interactions reply (`steps[]` of type `model_output`).
pub(crate) fn gemini_interaction_media(reply: &GeminiInteractionReply) -> Vec<MediaRef> {
    reply
        .steps
        .iter()
        .flatten()
        .filter(|s| s.kind.as_deref() != Some("thought"))
        .flat_map(|s| s.content.iter().flatten())
        .filter_map(|block| {
            let mime = block.mime_type.as_deref();
            if let Some(uri) = block.uri.as_deref() {
                return media_ref_of_url(uri, mime);
            }
            inline_media(mime, block.data.as_deref())
        })
        .take(MAX_MEDIA_ITEMS)
        .collect()
}
