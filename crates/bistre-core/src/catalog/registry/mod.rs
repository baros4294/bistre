//! Live model catalog (Spec 03 / Spec 06): prices, limits, and modalities, never hardcoded.
//!
//! - Live source: `OpenRouter`'s unified model list (every output modality), published through a
//!   `tokio::sync::watch` channel.
//! - Lookups are scoped to the provider that serves the model: its own catalog namespace
//!   (`openrouter`, `gemini`, or the API host's name) comes first, then the plain id, then the
//!   id without its `vendor/` prefix as the model's maker lists it. A reseller's entry
//!   (`azure/eu/x`) never prices a model it does not serve.
//! - `24 h` freshness TTL, `60 s` cooldown after a sync that produced nothing. Syncs start only
//!   at engine start (when `pricing_auto_refresh` is on) or on an explicit refresh, never from
//!   a run, and the table is cached on disk with a format version.
//! - Callers may wait up to `2.5 s` for one model's rate; waiting never cancels the download.
//! - Every price is converted once, with integer math only, into `MoneyMicros` per one million
//!   tokens (or characters), per image, or per second; JSON floats are re-read from their
//!   shortest decimal text, never multiplied as `f64`.
//! - Catalog GETs carry no identifiers and go through `PublicWebTransport`.

use std::time::Duration;

mod cache_store;
mod rates;
mod sync;
mod table;

pub(crate) use crate::registry_parse::parse_openrouter_catalog;
pub(super) use cache_store::PriceCache;
pub(crate) use rates::{ModelRates, TierRates, parse_decimal_scaled};
pub(crate) use sync::PricingRegistry;
pub(crate) use table::{CatalogEntry, CatalogScope, ModelExtras, RateTable};

/// Freshness window for a successful sync.
pub(crate) const REGISTRY_TTL: Duration = Duration::from_hours(24);
/// Version of the on-disk price cache; a different version is ignored and rebuilt.
pub(crate) const PRICE_CACHE_FORMAT: u32 = 12;
/// Cooldown after a sync that yielded no rates.
pub(crate) const REGISTRY_FAILURE_COOLDOWN: Duration = Duration::from_mins(1);
/// Maximum wait for one model's rate during a turn.
pub(crate) const REGISTRY_MODEL_WAIT: Duration = Duration::from_millis(2_500);
/// Maximum wait for an explicit user-triggered catalog refresh.
pub(crate) const REGISTRY_REFRESH_WAIT: Duration = Duration::from_secs(30);
/// Idle duration after which a persisted in-memory rate table is evicted until next access.
pub(crate) const REGISTRY_IDLE_EVICT: Duration = Duration::from_secs(60);
pub(super) const MAX_CATALOG_BYTES: usize = 4 * 1024 * 1024;

/// Single live catalog source: `OpenRouter`'s unified model list (pricing, context windows,
/// and modalities).
pub(crate) const OPENROUTER_CATALOG_URL: &str =
    "https://openrouter.ai/api/v1/models?output_modalities=all";

/// One kind of content a model reads or writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Modality {
    Text,
    Image,
    Audio,
    Video,
    File,
    Embedding,
}

impl Modality {
    const fn bit(self) -> u8 {
        match self {
            Self::Text => 1,
            Self::Image => 2,
            Self::Audio => 4,
            Self::Video => 8,
            Self::File => 16,
            Self::Embedding => 32,
        }
    }

    /// Maps a catalog modality name to a [`Modality`] (`speech` is spoken audio,
    /// `transcription` is text output from audio, `embeddings` is vector output).
    fn from_catalog_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "text" | "transcription" => Some(Self::Text),
            "image" => Some(Self::Image),
            "audio" | "speech" => Some(Self::Audio),
            "video" => Some(Self::Video),
            "file" | "pdf" => Some(Self::File),
            "embedding" | "embeddings" => Some(Self::Embedding),
            _ => None,
        }
    }
}

/// A set of [`Modality`] values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ModalitySet(u8);

impl ModalitySet {
    pub(crate) const fn bits(self) -> u8 {
        self.0
    }

    pub(crate) const fn from_bits(bits: u8) -> Self {
        Self(bits)
    }

    #[must_use]
    pub fn of(items: &[Modality]) -> Self {
        let mut set = Self::default();
        for m in items {
            set.insert(*m);
        }
        set
    }

    pub fn insert(&mut self, m: Modality) {
        self.0 |= m.bit();
    }

    #[must_use]
    pub const fn contains(self, m: Modality) -> bool {
        self.0 & m.bit() != 0
    }
}

impl<'a> FromIterator<&'a str> for ModalitySet {
    fn from_iter<I: IntoIterator<Item = &'a str>>(names: I) -> Self {
        let mut set = Self::default();
        for m in names.into_iter().filter_map(Modality::from_catalog_name) {
            set.insert(m);
        }
        set
    }
}

#[cfg(test)]
#[path = "../registry_tests.rs"]
mod tests;
