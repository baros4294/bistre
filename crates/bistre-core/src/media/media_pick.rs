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

fn push_opt<T: Serialize>(
    fields: &mut Vec<(&'static str, Value)>,
    key: &'static str,
    val: Option<T>,
) {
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
#[derive(Debug, Clone, Default, PartialEq, Eq)]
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
#[derive(Debug, Clone, Default, PartialEq, Eq)]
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
#[derive(Debug, Clone, Default, PartialEq, Eq)]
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
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct MediaPick {
    pub(crate) image: ImagePick,
    pub(crate) video: VideoPick,
    pub(crate) audio: AudioPick,
}

fn obj_str(map: &serde_json::Map<String, Value>, k: &str) -> Option<String> {
    map.get(k)?.as_str().map(str::to_owned)
}

fn obj_u32(map: &serde_json::Map<String, Value>, k: &str) -> Option<u32> {
    match u32::try_from(map.get(k)?.as_u64()?) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

fn obj_u64(map: &serde_json::Map<String, Value>, k: &str) -> Option<u64> {
    map.get(k)?.as_u64()
}

fn obj_bool(map: &serde_json::Map<String, Value>, k: &str) -> Option<bool> {
    map.get(k)?.as_bool()
}

impl ImagePick {
    fn from_obj(m: &serde_json::Map<String, Value>) -> Self {
        Self {
            aspect_ratio: obj_str(m, "aspect_ratio"),
            resolution: obj_str(m, "resolution"),
            quality: obj_str(m, "quality"),
            output_format: obj_str(m, "output_format"),
            background: obj_str(m, "background"),
            count: obj_u32(m, "count"),
            seed: obj_u64(m, "seed"),
            negative_prompt: obj_str(m, "negative_prompt"),
            watermark: obj_bool(m, "watermark"),
            moderation: obj_str(m, "moderation"),
        }
    }

    fn to_value(&self) -> Value {
        json!({
            "aspect_ratio": self.aspect_ratio,
            "resolution": self.resolution,
            "quality": self.quality,
            "output_format": self.output_format,
            "background": self.background,
            "count": self.count,
            "seed": self.seed,
            "negative_prompt": self.negative_prompt,
            "watermark": self.watermark,
            "moderation": self.moderation,
        })
    }
}

impl VideoPick {
    fn from_obj(m: &serde_json::Map<String, Value>) -> Self {
        Self {
            aspect_ratio: obj_str(m, "aspect_ratio"),
            resolution: obj_str(m, "resolution"),
            duration_s: obj_u32(m, "duration_s"),
            generate_audio: obj_bool(m, "generate_audio"),
            camera_fixed: obj_bool(m, "camera_fixed"),
            fps: obj_u32(m, "fps"),
            seed: obj_u64(m, "seed"),
            negative_prompt: obj_str(m, "negative_prompt"),
            watermark: obj_bool(m, "watermark"),
        }
    }

    fn to_value(&self) -> Value {
        json!({
            "aspect_ratio": self.aspect_ratio,
            "resolution": self.resolution,
            "duration_s": self.duration_s,
            "generate_audio": self.generate_audio,
            "camera_fixed": self.camera_fixed,
            "fps": self.fps,
            "seed": self.seed,
            "negative_prompt": self.negative_prompt,
            "watermark": self.watermark,
        })
    }
}

impl AudioPick {
    fn from_obj(m: &serde_json::Map<String, Value>) -> Self {
        Self {
            voice: obj_str(m, "voice"),
            speed_milli: obj_u32(m, "speed_milli"),
            output_format: obj_str(m, "output_format"),
            instructions: obj_str(m, "instructions"),
            duration_s: obj_u32(m, "duration_s"),
        }
    }

    fn to_value(&self) -> Value {
        json!({
            "voice": self.voice,
            "speed_milli": self.speed_milli,
            "output_format": self.output_format,
            "instructions": self.instructions,
            "duration_s": self.duration_s,
        })
    }
}

impl Serialize for MediaPick {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        json!({
            "image": self.image.to_value(),
            "video": self.video.to_value(),
            "audio": self.audio.to_value(),
        })
        .serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for MediaPick {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let val = Value::deserialize(deserializer)?;
        let Some(m) = val.as_object() else {
            return Err(serde::de::Error::custom("expected media_options object"));
        };
        let mut image = m
            .get("image")
            .and_then(Value::as_object)
            .map_or_else(ImagePick::default, ImagePick::from_obj);
        let mut video = m
            .get("video")
            .and_then(Value::as_object)
            .map_or_else(VideoPick::default, VideoPick::from_obj);
        let audio = m
            .get("audio")
            .and_then(Value::as_object)
            .map_or_else(AudioPick::default, AudioPick::from_obj);
        let legacy_ratio = obj_str(m, "aspect_ratio");
        let legacy_res = obj_str(m, "resolution");
        let legacy_dur = obj_u32(m, "duration_s");
        if image.aspect_ratio.is_none() {
            image.aspect_ratio.clone_from(&legacy_ratio);
        }
        if image.resolution.is_none() {
            image.resolution.clone_from(&legacy_res);
        }
        if video.aspect_ratio.is_none() {
            video.aspect_ratio = legacy_ratio;
        }
        if video.resolution.is_none() {
            video.resolution = legacy_res;
        }
        if video.duration_s.is_none() {
            video.duration_s = legacy_dur;
        }
        Ok(Self {
            image: image.sanitized(),
            video: video.sanitized(),
            audio: audio.sanitized(),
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
        let img = &self.image;
        let mut fields = Vec::new();
        let (ratio_key, size_key, size_val) = match wire {
            PickWire::OpenAiImages => (None, "size", img.openai_size()),
            PickWire::CompatImages => (Some("aspect_ratio"), "size", img.resolution.as_deref()),
            PickWire::Images => (
                Some("aspect_ratio"),
                "resolution",
                img.resolution.as_deref(),
            ),
            PickWire::ChatImage | PickWire::GeminiImage => (
                Some("aspect_ratio"),
                "image_size",
                img.resolution.as_deref(),
            ),
            PickWire::GeminiContentImage => {
                (Some("aspectRatio"), "imageSize", img.resolution.as_deref())
            }
            PickWire::Videos | PickWire::Tasks | PickWire::GeminiVideo => return fields,
        };
        if let Some(k) = ratio_key {
            push_opt(&mut fields, k, img.aspect_ratio.as_deref());
        }
        push_opt(&mut fields, size_key, size_val);
        if matches!(
            wire,
            PickWire::OpenAiImages
                | PickWire::CompatImages
                | PickWire::Images
                | PickWire::ChatImage
        ) {
            push_opt(&mut fields, "quality", img.quality.as_deref());
            push_opt(&mut fields, "output_format", img.effective_output_format());
        }
        if matches!(
            wire,
            PickWire::OpenAiImages | PickWire::CompatImages | PickWire::Images
        ) {
            push_opt(&mut fields, "background", img.background.as_deref());
            push_opt(
                &mut fields,
                "n",
                img.count.map(|n| n.clamp(1, MAX_IMAGE_COUNT)),
            );
        }
        if matches!(
            wire,
            PickWire::CompatImages | PickWire::Images | PickWire::ChatImage | PickWire::GeminiImage
        ) {
            push_opt(&mut fields, "seed", img.seed);
            push_opt(
                &mut fields,
                "negative_prompt",
                img.negative_prompt.as_deref(),
            );
        }
        if matches!(wire, PickWire::CompatImages | PickWire::Images) {
            push_opt(&mut fields, "watermark", img.watermark);
        }
        if matches!(wire, PickWire::OpenAiImages | PickWire::CompatImages) {
            push_opt(&mut fields, "moderation", img.moderation.as_deref());
        }
        if wire == PickWire::GeminiImage && !fields.is_empty() {
            fields.push(("type", json!("image")));
        }
        fields
    }

    fn video_fields(&self, wire: PickWire) -> Vec<(&'static str, Value)> {
        let vid = &self.video;
        let mut fields = Vec::new();
        let ratio_key = if wire == PickWire::Tasks {
            "ratio"
        } else {
            "aspect_ratio"
        };
        push_opt(&mut fields, ratio_key, vid.aspect_ratio.as_deref());
        push_opt(&mut fields, "resolution", vid.resolution.as_deref());
        if let Some(d) = vid.duration_s {
            let clamped = d.clamp(MIN_VIDEO_DURATION_S, MAX_VIDEO_DURATION_S);
            let val = if wire == PickWire::GeminiVideo {
                json!(format!("{clamped}s"))
            } else {
                json!(clamped)
            };
            fields.push(("duration", val));
        }
        push_opt(&mut fields, "generate_audio", vid.generate_audio);
        if wire != PickWire::GeminiVideo {
            push_opt(&mut fields, "camera_fixed", vid.camera_fixed);
        }
        push_opt(
            &mut fields,
            "fps",
            vid.fps.map(|f| f.clamp(MIN_VIDEO_FPS, MAX_VIDEO_FPS)),
        );
        push_opt(&mut fields, "seed", vid.seed);
        push_opt(
            &mut fields,
            "negative_prompt",
            vid.negative_prompt.as_deref(),
        );
        if wire != PickWire::GeminiVideo {
            push_opt(&mut fields, "watermark", vid.watermark);
        }
        fields
    }
}
