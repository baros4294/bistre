//! Typed Serde request/response wire codecs for dedicated image endpoints and `OpenRouter`
//! media privacy routing (ADR-0019, Spec 02 §7).

use bistre_protocol::ThinDeserialize;
use serde::Serialize;
use serde::ser::SerializeMap;
use uuid::Uuid;

use super::media_pick::{ImagePick, ImageWireFields, MAX_IMAGE_COUNT};
use super::media_wire::{
    GeneratedMedia, MAX_MEDIA_ITEMS, MediaRef, decode_b64, extension_for, media_ref_of_url,
};

/// Typed `OpenRouter` privacy provider object (`data_collection: "deny"`, optional `zdr: true`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub(crate) struct OpenRouterPrivacyProvider {
    pub(crate) data_collection: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) zdr: Option<bool>,
}

/// Returns `OpenRouter` privacy routing fields when `base_url` is a canonical `OpenRouter` URL.
#[must_use]
pub(crate) fn openrouter_media_privacy(
    base_url: &str,
    private_requests: bool,
) -> Option<OpenRouterPrivacyProvider> {
    let is_openrouter = bistre_protocol::url_parse::Url::parse(base_url.trim())
        .is_ok_and(|parsed| bistre_protocol::dialect::is_openrouter_base(parsed.as_str()));
    is_openrouter.then_some(OpenRouterPrivacyProvider {
        data_collection: "deny",
        zdr: private_requests.then_some(true),
    })
}

/// Which image API a provider speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ImageApi {
    /// `POST /images` with `input_references`.
    OpenRouter,
    /// `POST /images/generations`.
    OpenAi,
}

#[derive(Debug, Serialize)]
pub(crate) struct ImageUrlRef<'a> {
    pub(crate) url: &'a str,
}

#[derive(Debug, Serialize)]
pub(crate) struct OpenRouterInputRef<'a> {
    #[serde(rename = "type")]
    pub(crate) kind: &'static str,
    pub(crate) image_url: ImageUrlRef<'a>,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum OpenAiImageInput<'a> {
    Single(&'a str),
    Multiple(&'a [String]),
}

/// Typed request payload for `POST /images` (`OpenRouter`) or `POST /images/generations` (`OpenAI`).
#[derive(Debug)]
pub(crate) enum ImageRequest<'a> {
    OpenRouter {
        model: &'a str,
        prompt: &'a str,
        input_references: Option<Vec<OpenRouterInputRef<'a>>>,
        options: ImageWireFields<'a>,
        provider: Option<OpenRouterPrivacyProvider>,
    },
    OpenAi {
        model: &'a str,
        prompt: &'a str,
        n: u32,
        image: Option<OpenAiImageInput<'a>>,
        options: ImageWireFields<'a>,
        provider: Option<OpenRouterPrivacyProvider>,
    },
}

impl Serialize for ImageRequest<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        match self {
            Self::OpenRouter {
                model,
                prompt,
                input_references,
                options,
                provider,
            } => {
                map.serialize_entry("model", model)?;
                map.serialize_entry("prompt", prompt)?;
                if let Some(refs) = input_references {
                    map.serialize_entry("input_references", refs)?;
                }
                options.serialize_into_map(&mut map)?;
                if let Some(prov) = provider {
                    map.serialize_entry("provider", prov)?;
                }
            }
            Self::OpenAi {
                model,
                prompt,
                n,
                image,
                options,
                provider,
            } => {
                map.serialize_entry("model", model)?;
                map.serialize_entry("prompt", prompt)?;
                map.serialize_entry("n", n)?;
                if let Some(img) = image {
                    map.serialize_entry("image", img)?;
                }
                options.serialize_into_map(&mut map)?;
                if let Some(prov) = provider {
                    map.serialize_entry("provider", prov)?;
                }
            }
        }
        map.end()
    }
}

/// The path and typed body of one image request; `references` are data URLs of input images.
pub(crate) fn image_request<'a>(
    api: ImageApi,
    model: &'a str,
    prompt: &'a str,
    references: &'a [String],
    options: Option<ImageWireFields<'a>>,
    provider: Option<OpenRouterPrivacyProvider>,
) -> (&'static str, ImageRequest<'a>) {
    let mut opts = options.unwrap_or_default();
    match api {
        ImageApi::OpenRouter => {
            let input_references = (!references.is_empty()).then(|| {
                references
                    .iter()
                    .map(|url| OpenRouterInputRef {
                        kind: "image_url",
                        image_url: ImageUrlRef { url: url.as_str() },
                    })
                    .collect()
            });
            (
                "/images",
                ImageRequest::OpenRouter {
                    model,
                    prompt,
                    input_references,
                    options: opts,
                    provider,
                },
            )
        }
        ImageApi::OpenAi => {
            let n = opts.n.take().unwrap_or(1);
            let image = match references {
                [] => None,
                [single] => Some(OpenAiImageInput::Single(single.as_str())),
                many => Some(OpenAiImageInput::Multiple(many)),
            };
            (
                "/images/generations",
                ImageRequest::OpenAi {
                    model,
                    prompt,
                    n,
                    image,
                    options: opts,
                    provider,
                },
            )
        }
    }
}

/// Builds an RFC 7578 `multipart/form-data` payload for official `OpenAI` `POST /images/edits`
/// when input reference images are attached.
pub(crate) fn openai_image_edits_multipart(
    model: &str,
    prompt: &str,
    images: &[GeneratedMedia],
    pick: &ImagePick,
) -> (String, Vec<u8>) {
    let boundary = format!("bistre_img_{}", Uuid::now_v7().simple());
    let mut body = Vec::new();
    let push_field = |buf: &mut Vec<u8>, name: &str, val: &str| {
        buf.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{val}\r\n"
            )
            .as_bytes(),
        );
    };
    push_field(&mut body, "model", model);
    push_field(&mut body, "prompt", prompt);
    for (key, val) in [
        ("size", pick.openai_size()),
        ("quality", pick.quality.as_deref()),
        ("output_format", pick.effective_output_format()),
        ("background", pick.background.as_deref()),
        ("moderation", pick.moderation.as_deref()),
    ] {
        if let Some(v) = val {
            push_field(&mut body, key, v);
        }
    }
    if let Some(n) = pick.count {
        push_field(&mut body, "n", &n.clamp(1, MAX_IMAGE_COUNT).to_string());
    }
    let field_name = if images.len() > 1 { "image[]" } else { "image" };
    for (idx, img) in images.iter().take(MAX_MEDIA_ITEMS).enumerate() {
        let ext = extension_for(&img.mime_type);
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"{field_name}\"; filename=\"input_{idx}.{ext}\"\r\nContent-Type: {}\r\n\r\n",
                img.mime_type
            )
            .as_bytes(),
        );
        body.extend_from_slice(&img.bytes);
        body.extend_from_slice(b"\r\n");
    }
    body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
    (format!("multipart/form-data; boundary={boundary}"), body)
}

/// Typed reply of an image generation endpoint (`data[]` with `b64_json` or `url`).
#[derive(Debug, Default, ThinDeserialize)]
pub(crate) struct ImageReply {
    pub(crate) data: Option<Vec<ImageReplyItem>>,
}

#[derive(Debug, Default, ThinDeserialize)]
pub(crate) struct ImageReplyItem {
    pub(crate) b64_json: Option<String>,
    pub(crate) url: Option<String>,
    pub(crate) media_type: Option<String>,
    pub(crate) mime_type: Option<String>,
}

/// The files of an image reply (`data[]` with `b64_json` or `url`).
pub(crate) fn image_reply_media(reply: &ImageReply) -> Vec<MediaRef> {
    reply
        .data
        .iter()
        .flatten()
        .filter_map(|item| {
            let mime = item.media_type.as_deref().or(item.mime_type.as_deref());
            if let Some(b64) = item.b64_json.as_deref() {
                return Some(MediaRef::Inline(GeneratedMedia {
                    mime_type: mime.unwrap_or("image/png").to_owned(),
                    bytes: decode_b64(b64)?,
                }));
            }
            media_ref_of_url(item.url.as_deref()?, mime)
        })
        .take(MAX_MEDIA_ITEMS)
        .collect()
}
