//! Pure per-model limit, modality, and micro-USD pricing overrides.

use bistre_protocol::ThinDeserialize;
use std::collections::HashMap;

use serde::{Deserialize, Deserializer};
use serde_json::value::RawValue;

use crate::{
    context::parsed_history::lenient_opt,
    registry::{Modality, ModalitySet, ModelRates, parse_decimal_scaled},
};

/// Closed set of persisted per-model `outputKind` overrides.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OutputKind {
    Text,
    Image,
    Video,
    Audio,
    TextImage,
    TextAudio,
    TextVideo,
    Embeddings,
}

impl OutputKind {
    /// Parses a persisted `outputKind` label into a closed [`OutputKind`].
    #[must_use]
    pub(crate) fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "text" => Some(Self::Text),
            "image" => Some(Self::Image),
            "video" => Some(Self::Video),
            "audio" => Some(Self::Audio),
            "text_image" => Some(Self::TextImage),
            "text_audio" => Some(Self::TextAudio),
            "text_video" => Some(Self::TextVideo),
            "embeddings" => Some(Self::Embeddings),
            _ => None,
        }
    }

    /// Converts this output kind into its concrete [`ModalitySet`].
    #[must_use]
    pub(crate) fn to_modality_set(self) -> ModalitySet {
        match self {
            Self::Text => ModalitySet::of(&[Modality::Text]),
            Self::Image => ModalitySet::of(&[Modality::Image]),
            Self::Video => ModalitySet::of(&[Modality::Video]),
            Self::Audio => ModalitySet::of(&[Modality::Audio]),
            Self::TextImage => ModalitySet::of(&[Modality::Text, Modality::Image]),
            Self::TextAudio => ModalitySet::of(&[Modality::Text, Modality::Audio]),
            Self::TextVideo => ModalitySet::of(&[Modality::Text, Modality::Video]),
            Self::Embeddings => ModalitySet::of(&[Modality::Embedding]),
        }
    }
}

/// Per-model limits, output modality, and USD/1M price overrides saved under `provider.adv:<id>`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct ModelOverride {
    pub context_tokens: Option<u32>,
    pub max_output_tokens: Option<u32>,
    pub input_per_mtok: Option<i64>,
    pub output_per_mtok: Option<i64>,
    pub cached_input_per_mtok: Option<i64>,
    pub cache_write_per_mtok: Option<i64>,
    pub cache_write_1h_per_mtok: Option<i64>,
    pub reasoning_per_mtok: Option<i64>,
    /// Optional explicit output modality override for uncataloged or misclassified custom models.
    pub output_modalities: Option<ModalitySet>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(rename_all = "camelCase")]
struct WireModelOverride {
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    context_limit: Option<u32>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    max_output_tokens: Option<u32>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    input_per_million: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    output_per_million: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    cache_read_per_million: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    cache_write_per_million: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    cache_write_long_per_million: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    reasoning_per_million: Option<String>,
    #[thin_serde(default, deserialize_with = "lenient_opt")]
    output_kind: Option<String>,
}

impl From<WireModelOverride> for ModelOverride {
    fn from(wire: WireModelOverride) -> Self {
        let price = |raw: Option<String>| raw.and_then(|s| parse_decimal_scaled(&s, 6));
        Self {
            context_tokens: wire.context_limit.filter(|&n| n > 0),
            max_output_tokens: wire.max_output_tokens.filter(|&n| n > 0),
            input_per_mtok: price(wire.input_per_million),
            output_per_mtok: price(wire.output_per_million),
            cached_input_per_mtok: price(wire.cache_read_per_million),
            cache_write_per_mtok: price(wire.cache_write_per_million),
            cache_write_1h_per_mtok: price(wire.cache_write_long_per_million),
            reasoning_per_mtok: price(wire.reasoning_per_million),
            output_modalities: wire
                .output_kind
                .as_deref()
                .and_then(OutputKind::parse)
                .map(OutputKind::to_modality_set),
        }
    }
}

impl ModelOverride {
    /// Applies this override over registry `base` rates. When `base` is absent, text rates are
    /// synthesized only if the user gave both input and output prices (fail closed: setting
    /// only context or reply limits never turns an unpriced model into `$0`). Pure-media
    /// overrides (`image`/`video`/`audio`) synthesize modality-only rates whose media price
    /// fields stay `None` so Wallet Shield still fails closed under a cap.
    #[must_use]
    pub(crate) fn apply_to_rates(&self, base: Option<ModelRates>) -> Option<ModelRates> {
        let mut rates = match base {
            Some(r) => r,
            None => self.synthesize_unlisted_rates()?,
        };
        rates.input_per_mtok = self.input_per_mtok.unwrap_or(rates.input_per_mtok);
        rates.output_per_mtok = self.output_per_mtok.unwrap_or(rates.output_per_mtok);
        rates.cached_input_per_mtok = self.cached_input_per_mtok.or(rates.cached_input_per_mtok);
        rates.cache_write_per_mtok = self.cache_write_per_mtok.or(rates.cache_write_per_mtok);
        rates.cache_write_1h_per_mtok = self
            .cache_write_1h_per_mtok
            .or(rates.cache_write_1h_per_mtok);
        rates.reasoning_per_mtok = self.reasoning_per_mtok.or(rates.reasoning_per_mtok);
        rates.context_tokens = self.context_tokens.or(rates.context_tokens);
        rates.max_output_tokens = self.max_output_tokens.or(rates.max_output_tokens);
        rates.output_modalities = self.output_modalities.or(rates.output_modalities);
        Some(rates)
    }

    fn synthesize_unlisted_rates(&self) -> Option<ModelRates> {
        if let (Some(i), Some(o)) = (self.input_per_mtok, self.output_per_mtok) {
            return Some(ModelRates {
                input_per_mtok: i,
                output_per_mtok: o,
                ..ModelRates::default()
            });
        }
        let media_only = self
            .output_modalities
            .filter(|m| !m.contains(Modality::Text))?;
        Some(ModelRates {
            output_modalities: Some(media_only),
            ..ModelRates::default()
        })
    }
}

pub(super) fn deserialize_model_overrides<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<HashMap<String, ModelOverride>, D::Error> {
    let raw: &'de RawValue = Deserialize::deserialize(deserializer)?;
    let Ok(entries) = serde_json::from_str::<HashMap<String, &RawValue>>(raw.get()) else {
        return Ok(HashMap::new());
    };
    Ok(entries
        .into_iter()
        .filter_map(|(k, v)| {
            let clean = k.trim();
            let raw_entry = v.get().trim_start();
            if clean.is_empty() || !raw_entry.starts_with('{') {
                return None;
            }
            let Ok(wire) = serde_json::from_str::<WireModelOverride>(raw_entry) else {
                return None;
            };
            Some((clean.to_owned(), ModelOverride::from(wire)))
        })
        .collect())
}
