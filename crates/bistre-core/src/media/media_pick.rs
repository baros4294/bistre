//! Modality-scoped media generation options (`ImagePick`, `VideoPick`, `AudioPick`) and wire
//! field mapping for image, video, and audio providers (ADR-0019, Spec 02 §7).
//!
//! Each modality holds its own typed struct so settings chosen for one modality never leak into
//! requests for another.

use serde::ser::SerializeMap;
use serde::{Deserialize, Serialize};

const MAX_SHORT_OPTION_CHARS: usize = 64;
const MAX_TEXT_OPTION_CHARS: usize = 1_000;
/// Maximum images requested in one call (matches `OpenAI` `n` cap).
pub(crate) const MAX_IMAGE_COUNT: u32 = 10;
/// Bounds for video duration in seconds.
pub(crate) const MIN_VIDEO_DURATION_S: u32 = 1;
pub(crate) const MAX_VIDEO_DURATION_S: u32 = 120;
/// Bounds for video frames per second.
pub(crate) const MIN_VIDEO_FPS: u32 = 1;
pub(crate) const MAX_VIDEO_FPS: u32 = 120;
/// Fixed-point playback speed bounds (`0.25x ..= 4.00x`, zero floats).
pub(crate) const MIN_AUDIO_SPEED_MILLI: u32 = 250;
pub(crate) const MAX_AUDIO_SPEED_MILLI: u32 = 4_000;
/// Bounds for audio generation duration in seconds.
pub(crate) const MIN_AUDIO_DURATION_S: u32 = 1;
pub(crate) const MAX_AUDIO_DURATION_S: u32 = 300;

fn clean_str(raw: Option<String>, max_chars: usize) -> Option<String> {
    let s = raw?;
    let cleaned: String = s
        .trim()
        .chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(max_chars)
        .collect();
    let trimmed = cleaned.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

/// User-selected image generation options.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
#[serde(default)]
pub(crate) struct ImagePick {
    pub(crate) aspect_ratio: Option<String>,
    pub(crate) resolution: Option<String>,
    pub(crate) quality: Option<String>,
    pub(crate) output_format: Option<String>,
    pub(crate) background: Option<String>,
    pub(crate) count: Option<u32>,
    pub(crate) seed: Option<u64>,
    pub(crate) negative_prompt: Option<String>,
    pub(crate) watermark: Option<bool>,
    pub(crate) moderation: Option<String>,
}

impl ImagePick {
    pub(crate) fn sanitized(self) -> Self {
        Self {
            aspect_ratio: clean_str(self.aspect_ratio, MAX_SHORT_OPTION_CHARS),
            resolution: clean_str(self.resolution, MAX_SHORT_OPTION_CHARS),
            quality: clean_str(self.quality, MAX_SHORT_OPTION_CHARS),
            output_format: clean_str(self.output_format, 16).map(|s| s.to_ascii_lowercase()),
            background: clean_str(self.background, 24).map(|s| s.to_ascii_lowercase()),
            count: self.count.map(|c| c.clamp(1, MAX_IMAGE_COUNT)),
            seed: self.seed,
            negative_prompt: clean_str(self.negative_prompt, MAX_TEXT_OPTION_CHARS),
            watermark: self.watermark,
            moderation: clean_str(self.moderation, 24).map(|s| s.to_ascii_lowercase()),
        }
    }

    /// Effective image count for billing reservation and wire `n` (at least 1).
    #[must_use]
    pub(crate) fn effective_count(&self) -> u32 {
        self.count.unwrap_or(1).clamp(1, MAX_IMAGE_COUNT)
    }

    /// Effective output format, coercing JPEG to PNG if transparent background is requested.
    #[must_use]
    pub(crate) fn effective_output_format(&self) -> Option<&str> {
        let fmt = self.output_format.as_deref()?;
        if self.background.as_deref() == Some("transparent") && matches!(fmt, "jpeg" | "jpg") {
            Some("png")
        } else {
            Some(fmt)
        }
    }

    /// Resolves `size` for official `OpenAI` `/images/generations` and `/images/edits`:
    /// explicit `resolution` wins; otherwise common aspect ratios map to GPT-Image dimensions.
    #[must_use]
    pub(crate) fn openai_size(&self) -> Option<&str> {
        if let Some(res) = self.resolution.as_deref() {
            return Some(res);
        }
        match self.aspect_ratio.as_deref()? {
            "1:1" => Some("1024x1024"),
            "3:2" | "16:9" | "4:3" | "21:9" => Some("1536x1024"),
            "2:3" | "9:16" | "3:4" => Some("1024x1536"),
            _ => None,
        }
    }
}

/// User-selected video generation options.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
#[serde(default)]
pub(crate) struct VideoPick {
    pub(crate) aspect_ratio: Option<String>,
    pub(crate) resolution: Option<String>,
    pub(crate) duration_s: Option<u32>,
    pub(crate) generate_audio: Option<bool>,
    pub(crate) camera_fixed: Option<bool>,
    pub(crate) fps: Option<u32>,
    pub(crate) seed: Option<u64>,
    pub(crate) negative_prompt: Option<String>,
    pub(crate) watermark: Option<bool>,
}

impl VideoPick {
    pub(crate) fn sanitized(self) -> Self {
        Self {
            aspect_ratio: clean_str(self.aspect_ratio, MAX_SHORT_OPTION_CHARS),
            resolution: clean_str(self.resolution, MAX_SHORT_OPTION_CHARS),
            duration_s: self
                .duration_s
                .map(|d| d.clamp(MIN_VIDEO_DURATION_S, MAX_VIDEO_DURATION_S)),
            generate_audio: self.generate_audio,
            camera_fixed: self.camera_fixed,
            fps: self.fps.map(|f| f.clamp(MIN_VIDEO_FPS, MAX_VIDEO_FPS)),
            seed: self.seed,
            negative_prompt: clean_str(self.negative_prompt, MAX_TEXT_OPTION_CHARS),
            watermark: self.watermark,
        }
    }
}

/// User-selected audio and speech generation options.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, bistre_protocol::MapDeserialize)]
#[serde(default)]
pub(crate) struct AudioPick {
    pub(crate) voice: Option<String>,
    pub(crate) speed_milli: Option<u32>,
    pub(crate) output_format: Option<String>,
    pub(crate) instructions: Option<String>,
    pub(crate) duration_s: Option<u32>,
}

impl AudioPick {
    pub(crate) fn sanitized(self) -> Self {
        Self {
            voice: clean_str(self.voice, MAX_SHORT_OPTION_CHARS),
            speed_milli: self
                .speed_milli
                .map(|s| s.clamp(MIN_AUDIO_SPEED_MILLI, MAX_AUDIO_SPEED_MILLI)),
            output_format: clean_str(self.output_format, 16).map(|s| s.to_ascii_lowercase()),
            instructions: clean_str(self.instructions, MAX_TEXT_OPTION_CHARS),
            duration_s: self
                .duration_s
                .map(|d| d.clamp(MIN_AUDIO_DURATION_S, MAX_AUDIO_DURATION_S)),
        }
    }
}

/// Persisted user media preferences (`settings.media_options`), isolated by output modality.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub(crate) struct MediaPick {
    pub(crate) image: ImagePick,
    pub(crate) video: VideoPick,
    pub(crate) audio: AudioPick,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
#[serde(default)]
struct MediaPickWire {
    image: Option<ImagePick>,
    video: Option<VideoPick>,
    audio: Option<AudioPick>,
}

impl<'de> Deserialize<'de> for MediaPick {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = MediaPickWire::deserialize(deserializer)?;
        Ok(Self {
            image: raw.image.unwrap_or_default().sanitized(),
            video: raw.video.unwrap_or_default().sanitized(),
            audio: raw.audio.unwrap_or_default().sanitized(),
        })
    }
}

/// Where a [`MediaPick`] goes in a provider request body.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PickWire {
    /// `OpenRouter` `/images`.
    Images,
    /// Official `OpenAI` `/images/generations`.
    OpenAiImages,
    /// `OpenAI`-compatible / `ModelArk` / `Seedream` `/images/generations`.
    CompatImages,
    /// `OpenRouter` Chat Completions `image_config`.
    ChatImage,
    /// Gemini Interactions `response_format` for image output.
    GeminiImage,
    /// Gemini `generateContent` `generationConfig.imageConfig`.
    GeminiContentImage,
    /// `/videos` (`OpenRouter` / `OpenAI`-shaped video jobs).
    Videos,
    /// `/contents/generations/tasks` (`ModelArk` / `Seedance` video jobs).
    Tasks,
    /// Gemini Interactions `response_format` for video output.
    GeminiVideo,
}

fn serialize_opt_entry<M: SerializeMap, T: Serialize>(
    map: &mut M,
    key: &'static str,
    value: Option<&T>,
) -> Result<(), M::Error> {
    if let Some(v) = value {
        map.serialize_entry(key, v)?;
    }
    Ok(())
}

/// Typed wire representation of image generation options for a specific [`PickWire`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct ImageWireFields<'a> {
    pub(crate) kind: Option<&'static str>,
    pub(crate) aspect_ratio: Option<&'a str>,
    pub(crate) aspect_ratio_camel: Option<&'a str>,
    pub(crate) size: Option<&'a str>,
    pub(crate) resolution: Option<&'a str>,
    pub(crate) image_size: Option<&'a str>,
    pub(crate) image_size_camel: Option<&'a str>,
    pub(crate) quality: Option<&'a str>,
    pub(crate) output_format: Option<&'a str>,
    pub(crate) background: Option<&'a str>,
    pub(crate) n: Option<u32>,
    pub(crate) seed: Option<u64>,
    pub(crate) negative_prompt: Option<&'a str>,
    pub(crate) watermark: Option<bool>,
    pub(crate) moderation: Option<&'a str>,
}

impl ImageWireFields<'_> {
    #[must_use]
    pub(crate) fn is_empty(&self) -> bool {
        self.kind.is_none()
            && self.aspect_ratio.is_none()
            && self.aspect_ratio_camel.is_none()
            && self.size.is_none()
            && self.resolution.is_none()
            && self.image_size.is_none()
            && self.image_size_camel.is_none()
            && self.quality.is_none()
            && self.output_format.is_none()
            && self.background.is_none()
            && self.n.is_none()
            && self.seed.is_none()
            && self.negative_prompt.is_none()
            && self.watermark.is_none()
            && self.moderation.is_none()
    }

    pub(crate) fn serialize_into_map<M: SerializeMap>(&self, map: &mut M) -> Result<(), M::Error> {
        serialize_opt_entry(map, "type", self.kind.as_ref())?;
        serialize_opt_entry(map, "aspect_ratio", self.aspect_ratio.as_ref())?;
        serialize_opt_entry(map, "aspectRatio", self.aspect_ratio_camel.as_ref())?;
        serialize_opt_entry(map, "size", self.size.as_ref())?;
        serialize_opt_entry(map, "resolution", self.resolution.as_ref())?;
        serialize_opt_entry(map, "image_size", self.image_size.as_ref())?;
        serialize_opt_entry(map, "imageSize", self.image_size_camel.as_ref())?;
        serialize_opt_entry(map, "quality", self.quality.as_ref())?;
        serialize_opt_entry(map, "output_format", self.output_format.as_ref())?;
        serialize_opt_entry(map, "background", self.background.as_ref())?;
        serialize_opt_entry(map, "n", self.n.as_ref())?;
        serialize_opt_entry(map, "seed", self.seed.as_ref())?;
        serialize_opt_entry(map, "negative_prompt", self.negative_prompt.as_ref())?;
        serialize_opt_entry(map, "watermark", self.watermark.as_ref())?;
        serialize_opt_entry(map, "moderation", self.moderation.as_ref())
    }
}

impl Serialize for ImageWireFields<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        self.serialize_into_map(&mut map)?;
        map.end()
    }
}

/// Wire encoding of video duration (`12` for job APIs, `"12s"` for Gemini Interactions).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub(crate) enum VideoDurationWire {
    Seconds(u32),
    Text(String),
}

/// Typed wire representation of video generation options for a specific [`PickWire`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct VideoWireFields<'a> {
    pub(crate) aspect_ratio: Option<&'a str>,
    pub(crate) ratio: Option<&'a str>,
    pub(crate) resolution: Option<&'a str>,
    pub(crate) duration: Option<VideoDurationWire>,
    pub(crate) generate_audio: Option<bool>,
    pub(crate) camera_fixed: Option<bool>,
    pub(crate) fps: Option<u32>,
    pub(crate) seed: Option<u64>,
    pub(crate) negative_prompt: Option<&'a str>,
    pub(crate) watermark: Option<bool>,
}

impl VideoWireFields<'_> {
    pub(crate) fn serialize_into_map<M: SerializeMap>(&self, map: &mut M) -> Result<(), M::Error> {
        serialize_opt_entry(map, "aspect_ratio", self.aspect_ratio.as_ref())?;
        serialize_opt_entry(map, "ratio", self.ratio.as_ref())?;
        serialize_opt_entry(map, "resolution", self.resolution.as_ref())?;
        serialize_opt_entry(map, "duration", self.duration.as_ref())?;
        serialize_opt_entry(map, "generate_audio", self.generate_audio.as_ref())?;
        serialize_opt_entry(map, "camera_fixed", self.camera_fixed.as_ref())?;
        serialize_opt_entry(map, "fps", self.fps.as_ref())?;
        serialize_opt_entry(map, "seed", self.seed.as_ref())?;
        serialize_opt_entry(map, "negative_prompt", self.negative_prompt.as_ref())?;
        serialize_opt_entry(map, "watermark", self.watermark.as_ref())
    }
}

impl Serialize for VideoWireFields<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        self.serialize_into_map(&mut map)?;
        map.end()
    }
}

impl MediaPick {
    /// Requested image count for Wallet Shield reservation (`1..=10`).
    #[must_use]
    pub(crate) fn image_count(&self) -> u32 {
        self.image.effective_count()
    }

    /// Builds typed wire fields for an image [`PickWire`], returning `None` when no options apply.
    #[must_use]
    pub(crate) fn image_wire_fields(&self, wire: PickWire) -> Option<ImageWireFields<'_>> {
        let img = &self.image;
        let mut fields = ImageWireFields::default();
        match wire {
            PickWire::OpenAiImages => {
                fields.size = img.openai_size();
            }
            PickWire::CompatImages => {
                fields.aspect_ratio = img.aspect_ratio.as_deref();
                fields.size = img.resolution.as_deref();
            }
            PickWire::Images => {
                fields.aspect_ratio = img.aspect_ratio.as_deref();
                fields.resolution = img.resolution.as_deref();
            }
            PickWire::ChatImage | PickWire::GeminiImage => {
                fields.aspect_ratio = img.aspect_ratio.as_deref();
                fields.image_size = img.resolution.as_deref();
            }
            PickWire::GeminiContentImage => {
                fields.aspect_ratio_camel = img.aspect_ratio.as_deref();
                fields.image_size_camel = img.resolution.as_deref();
            }
            PickWire::Videos | PickWire::Tasks | PickWire::GeminiVideo => return None,
        }
        if matches!(
            wire,
            PickWire::OpenAiImages
                | PickWire::CompatImages
                | PickWire::Images
                | PickWire::ChatImage
        ) {
            fields.quality = img.quality.as_deref();
            fields.output_format = img.effective_output_format();
        }
        if matches!(
            wire,
            PickWire::OpenAiImages | PickWire::CompatImages | PickWire::Images
        ) {
            fields.background = img.background.as_deref();
            fields.n = img.count.map(|n| n.clamp(1, MAX_IMAGE_COUNT));
        }
        if matches!(
            wire,
            PickWire::CompatImages | PickWire::Images | PickWire::ChatImage | PickWire::GeminiImage
        ) {
            fields.seed = img.seed;
            fields.negative_prompt = img.negative_prompt.as_deref();
        }
        if matches!(wire, PickWire::CompatImages | PickWire::Images) {
            fields.watermark = img.watermark;
        }
        if matches!(wire, PickWire::OpenAiImages | PickWire::CompatImages) {
            fields.moderation = img.moderation.as_deref();
        }
        if fields.is_empty() {
            return None;
        }
        if wire == PickWire::GeminiImage {
            fields.kind = Some("image");
        }
        Some(fields)
    }

    /// Builds typed wire fields for a video [`PickWire`].
    #[must_use]
    pub(crate) fn video_wire_fields(&self, wire: PickWire) -> VideoWireFields<'_> {
        if !matches!(
            wire,
            PickWire::Videos | PickWire::Tasks | PickWire::GeminiVideo
        ) {
            return VideoWireFields::default();
        }
        let vid = &self.video;
        let duration = vid.duration_s.map(|d| {
            let clamped = d.clamp(MIN_VIDEO_DURATION_S, MAX_VIDEO_DURATION_S);
            if wire == PickWire::GeminiVideo {
                VideoDurationWire::Text(format!("{clamped}s"))
            } else {
                VideoDurationWire::Seconds(clamped)
            }
        });
        VideoWireFields {
            aspect_ratio: (wire != PickWire::Tasks)
                .then_some(vid.aspect_ratio.as_deref())
                .flatten(),
            ratio: (wire == PickWire::Tasks)
                .then_some(vid.aspect_ratio.as_deref())
                .flatten(),
            resolution: vid.resolution.as_deref(),
            duration,
            generate_audio: vid.generate_audio,
            camera_fixed: (wire != PickWire::GeminiVideo)
                .then_some(vid.camera_fixed)
                .flatten(),
            fps: vid.fps.map(|f| f.clamp(MIN_VIDEO_FPS, MAX_VIDEO_FPS)),
            seed: vid.seed,
            negative_prompt: vid.negative_prompt.as_deref(),
            watermark: (wire != PickWire::GeminiVideo)
                .then_some(vid.watermark)
                .flatten(),
        }
    }
}
