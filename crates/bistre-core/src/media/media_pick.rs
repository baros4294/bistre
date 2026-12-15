//! Modality-scoped media generation options (`ImagePick`, `VideoPick`, `AudioPick`) and wire
//! field mapping for image, video, and audio providers (ADR-0019, Spec 02 §7).
//!
//! Each modality holds its own typed struct so settings chosen for one modality never leak into
//! requests for another. Legacy flat JSON (`{ "aspect_ratio", "resolution", "duration_s" }`)
//! deserializes cleanly into the scoped buckets for backward compatibility.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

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

fn push_str(fields: &mut Vec<(&'static str, Value)>, key: &'static str, val: Option<&str>) {
    if let Some(v) = val {
        fields.push((key, json!(v)));
    }
}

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
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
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
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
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
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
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

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawMediaPick {
    image: Option<ImagePick>,
    video: Option<VideoPick>,
    audio: Option<AudioPick>,
    // Legacy flat keys (v1.4.0 and earlier).
    aspect_ratio: Option<String>,
    resolution: Option<String>,
    duration_s: Option<u32>,
}

/// Persisted user media preferences (`settings.media_options`), isolated by output modality.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "RawMediaPick")]
pub(crate) struct MediaPick {
    pub(crate) image: ImagePick,
    pub(crate) video: VideoPick,
    pub(crate) audio: AudioPick,
}

impl From<RawMediaPick> for MediaPick {
    fn from(raw: RawMediaPick) -> Self {
        let mut image = raw.image.unwrap_or_default();
        let mut video = raw.video.unwrap_or_default();
        let audio = raw.audio.unwrap_or_default();
        if image.aspect_ratio.is_none() {
            image.aspect_ratio.clone_from(&raw.aspect_ratio);
        }
        if image.resolution.is_none() {
            image.resolution.clone_from(&raw.resolution);
        }
        if video.aspect_ratio.is_none() {
            video.aspect_ratio = raw.aspect_ratio;
        }
        if video.resolution.is_none() {
            video.resolution = raw.resolution;
        }
        if video.duration_s.is_none() {
            video.duration_s = raw.duration_s;
        }
        Self {
            image: image.sanitized(),
            video: video.sanitized(),
            audio: audio.sanitized(),
        }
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

impl MediaPick {
    /// Requested image count for Wallet Shield reservation (`1..=10`).
    #[must_use]
    pub(crate) fn image_count(&self) -> u32 {
        self.image.effective_count()
    }

    /// Writes the modality-appropriate picked values into `body` using `wire`'s field schema.
    pub(crate) fn apply(&self, wire: PickWire, body: &mut Value) {
        let fields = match wire {
            PickWire::Images
            | PickWire::OpenAiImages
            | PickWire::CompatImages
            | PickWire::ChatImage
            | PickWire::GeminiImage
            | PickWire::GeminiContentImage => self.image_fields(wire),
            PickWire::Videos | PickWire::Tasks | PickWire::GeminiVideo => self.video_fields(wire),
        };
        if fields.is_empty() {
            return;
        }
        let path: &[&str] = match wire {
            PickWire::Images
            | PickWire::OpenAiImages
            | PickWire::CompatImages
            | PickWire::Videos
            | PickWire::Tasks => &[],
            PickWire::ChatImage => &["image_config"],
            PickWire::GeminiContentImage => &["generationConfig", "imageConfig"],
            PickWire::GeminiImage | PickWire::GeminiVideo => &["response_format"],
        };
        let mut target = body.as_object_mut();
        for key in path {
            target = target.and_then(|map| {
                map.entry((*key).to_owned())
                    .or_insert_with(|| json!({}))
                    .as_object_mut()
            });
        }
        if let Some(map) = target {
            for (k, v) in fields {
                map.insert(k.to_owned(), v);
            }
        }
    }

    fn image_fields(&self, wire: PickWire) -> Vec<(&'static str, Value)> {
        match wire {
            PickWire::OpenAiImages => self.openai_image_fields(),
            PickWire::CompatImages => self.compat_image_fields(),
            PickWire::Images => self.openrouter_image_fields(),
            PickWire::ChatImage => self.chat_image_fields(),
            PickWire::GeminiImage => self.gemini_image_fields(),
            PickWire::GeminiContentImage => self.gemini_content_image_fields(),
            PickWire::Videos | PickWire::Tasks | PickWire::GeminiVideo => Vec::new(),
        }
    }

    fn openai_image_fields(&self) -> Vec<(&'static str, Value)> {
        let img = &self.image;
        let mut fields = Vec::new();
        push_str(&mut fields, "size", img.openai_size());
        push_str(&mut fields, "quality", img.quality.as_deref());
        push_str(&mut fields, "output_format", img.effective_output_format());
        push_str(&mut fields, "background", img.background.as_deref());
        push_str(&mut fields, "moderation", img.moderation.as_deref());
        if let Some(n) = img.count {
            fields.push(("n", json!(n.clamp(1, MAX_IMAGE_COUNT))));
        }
        fields
    }

    fn compat_image_fields(&self) -> Vec<(&'static str, Value)> {
        let img = &self.image;
        let mut fields = Vec::new();
        push_str(&mut fields, "size", img.resolution.as_deref());
        push_str(&mut fields, "aspect_ratio", img.aspect_ratio.as_deref());
        push_str(&mut fields, "quality", img.quality.as_deref());
        push_str(&mut fields, "output_format", img.effective_output_format());
        push_str(&mut fields, "background", img.background.as_deref());
        if let Some(n) = img.count {
            fields.push(("n", json!(n.clamp(1, MAX_IMAGE_COUNT))));
        }
        if let Some(seed) = img.seed {
            fields.push(("seed", json!(seed)));
        }
        push_str(
            &mut fields,
            "negative_prompt",
            img.negative_prompt.as_deref(),
        );
        if let Some(wm) = img.watermark {
            fields.push(("watermark", json!(wm)));
        }
        push_str(&mut fields, "moderation", img.moderation.as_deref());
        fields
    }

    fn openrouter_image_fields(&self) -> Vec<(&'static str, Value)> {
        let img = &self.image;
        let mut fields = Vec::new();
        push_str(&mut fields, "aspect_ratio", img.aspect_ratio.as_deref());
        push_str(&mut fields, "resolution", img.resolution.as_deref());
        push_str(&mut fields, "quality", img.quality.as_deref());
        push_str(&mut fields, "output_format", img.effective_output_format());
        push_str(&mut fields, "background", img.background.as_deref());
        if let Some(n) = img.count {
            fields.push(("n", json!(n.clamp(1, MAX_IMAGE_COUNT))));
        }
        if let Some(seed) = img.seed {
            fields.push(("seed", json!(seed)));
        }
        push_str(
            &mut fields,
            "negative_prompt",
            img.negative_prompt.as_deref(),
        );
        if let Some(wm) = img.watermark {
            fields.push(("watermark", json!(wm)));
        }
        fields
    }

    fn chat_image_fields(&self) -> Vec<(&'static str, Value)> {
        let img = &self.image;
        let mut fields = Vec::new();
        push_str(&mut fields, "aspect_ratio", img.aspect_ratio.as_deref());
        push_str(&mut fields, "image_size", img.resolution.as_deref());
        push_str(&mut fields, "quality", img.quality.as_deref());
        push_str(&mut fields, "output_format", img.effective_output_format());
        if let Some(seed) = img.seed {
            fields.push(("seed", json!(seed)));
        }
        push_str(
            &mut fields,
            "negative_prompt",
            img.negative_prompt.as_deref(),
        );
        fields
    }

    fn gemini_image_fields(&self) -> Vec<(&'static str, Value)> {
        let img = &self.image;
        let mut fields = Vec::new();
        push_str(&mut fields, "aspect_ratio", img.aspect_ratio.as_deref());
        push_str(&mut fields, "image_size", img.resolution.as_deref());
        if let Some(seed) = img.seed {
            fields.push(("seed", json!(seed)));
        }
        push_str(
            &mut fields,
            "negative_prompt",
            img.negative_prompt.as_deref(),
        );
        if !fields.is_empty() {
            fields.push(("type", json!("image")));
        }
        fields
    }

    fn gemini_content_image_fields(&self) -> Vec<(&'static str, Value)> {
        let img = &self.image;
        let mut fields = Vec::new();
        push_str(&mut fields, "aspectRatio", img.aspect_ratio.as_deref());
        push_str(&mut fields, "imageSize", img.resolution.as_deref());
        fields
    }

    fn video_fields(&self, wire: PickWire) -> Vec<(&'static str, Value)> {
        let vid = &self.video;
        let mut fields: Vec<(&'static str, Value)> = Vec::new();
        let ratio_key = if wire == PickWire::Tasks {
            "ratio"
        } else {
            "aspect_ratio"
        };
        if let Some(ar) = vid.aspect_ratio.as_deref() {
            fields.push((ratio_key, json!(ar)));
        }
        if let Some(res) = vid.resolution.as_deref() {
            fields.push(("resolution", json!(res)));
        }
        if let Some(d) = vid.duration_s {
            let clamped = d.clamp(MIN_VIDEO_DURATION_S, MAX_VIDEO_DURATION_S);
            if wire == PickWire::GeminiVideo {
                fields.push(("duration", json!(format!("{clamped}s"))));
            } else {
                fields.push(("duration", json!(clamped)));
            }
        }
        if let Some(audio) = vid.generate_audio {
            fields.push(("generate_audio", json!(audio)));
        }
        if let Some(cam) = vid.camera_fixed
            && wire != PickWire::GeminiVideo
        {
            fields.push(("camera_fixed", json!(cam)));
        }
        if let Some(fps) = vid.fps {
            fields.push(("fps", json!(fps.clamp(MIN_VIDEO_FPS, MAX_VIDEO_FPS))));
        }
        if let Some(seed) = vid.seed {
            fields.push(("seed", json!(seed)));
        }
        if let Some(neg) = vid.negative_prompt.as_deref() {
            fields.push(("negative_prompt", json!(neg)));
        }
        if let Some(wm) = vid.watermark
            && wire != PickWire::GeminiVideo
        {
            fields.push(("watermark", json!(wm)));
        }
        fields
    }
}
