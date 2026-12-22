//! Model catalog metadata and discovered provider model records shared across FFI/IPC.

use serde::{Deserialize, Serialize};

/// Live model metadata discovered from a provider's `/models` endpoint (zero hardcoded models).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderModelInfo {
    pub id: String,
    pub display_name: String,
    #[serde(default)]
    pub catalog: Option<ModelCatalogInfo>,
}

impl ProviderModelInfo {
    /// Constructs a provider model entry prior to `PricingRegistry` catalog enrichment.
    #[must_use]
    pub const fn basic(id: String, display_name: String) -> Self {
        Self {
            id,
            display_name,
            catalog: None,
        }
    }
}

/// Catalog metadata for a single model returned from the live pricing/model registry.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent output-modality capability flags serialized across FFI."
)]
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelCatalogInfo {
    pub context_window: Option<u32>,
    pub max_output_tokens: Option<u32>,
    pub input_per_mtok_micros: Option<i64>,
    pub output_per_mtok_micros: Option<i64>,
    pub cached_input_per_mtok_micros: Option<i64>,
    pub cache_write_per_mtok_micros: Option<i64>,
    pub cache_write_1h_per_mtok_micros: Option<i64>,
    pub reasoning: Option<bool>,
    /// The thinking levels the model accepts (`off` to `max`), lowest first; empty when the
    /// catalog lists none, so every level is offered.
    pub effort_levels: Vec<String>,
    /// False for a model that only draws, films, or speaks (it has no thinking setting).
    pub writes_text: bool,
    /// True when the model outputs images (pure image model or multimodal text + image).
    #[serde(default)]
    pub writes_images: bool,
    /// True when the model outputs video.
    #[serde(default)]
    pub writes_video: bool,
    /// True when the model outputs audio or speech.
    #[serde(default)]
    pub writes_audio: bool,
    /// Catalog-reported default voice name for audio/speech models, if known.
    #[serde(default)]
    pub default_voice: Option<String>,
    /// Picture shapes the model offers (`16:9`); empty leaves the shape to the provider.
    pub aspect_ratios: Vec<String>,
    /// Output sizes the model offers (`2K`, `720p`).
    pub resolutions: Vec<String>,
    /// Video lengths the model offers, in seconds.
    pub durations_s: Vec<u32>,
    /// Input modalities the model accepts natively (`None` when the catalog has no entry).
    #[serde(default)]
    pub reads_images: Option<bool>,
    #[serde(default)]
    pub reads_audio: Option<bool>,
    #[serde(default)]
    pub reads_video: Option<bool>,
    #[serde(default)]
    pub reads_pdf: Option<bool>,
}
