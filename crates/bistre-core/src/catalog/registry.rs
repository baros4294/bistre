//! Live model catalog (Spec 03 / Spec 06): prices, limits, and modalities, never hardcoded.
//!
//! - Sources, in order: `OpenRouter`'s full model list (every output modality), its video
//!   price list, then `LiteLLM`. Earlier sources win; later ones only fill gaps. Each source is
//!   published incrementally through a `tokio::sync::watch` channel.
//! - Lookups are scoped to the provider that serves the model: its own catalog namespace
//!   (`openrouter`, `gemini`, or the API host's name, which is how `LiteLLM` names providers)
//!   comes first, then the plain id, then the id without its `vendor/` prefix as the model's
//!   maker lists it. A reseller's entry (`azure/eu/x`) never prices a model it does not serve.
//! - `24 h` freshness TTL, `60 s` cooldown after a sync that produced nothing. Syncs start only
//!   at engine start (when `pricing_auto_refresh` is on) or on an explicit refresh, never from
//!   a run, and the merged table is cached on disk with a format version.
//! - Callers may wait up to `2.5 s` for one model's rate; waiting never cancels the download.
//! - Every price is converted once, with integer math only, into `MoneyMicros` per one million
//!   tokens (or characters), per image, or per second; JSON floats are re-read from their
//!   shortest decimal text, never multiplied as `f64`.
//! - Catalog GETs carry no identifiers and go through `PublicWebTransport`.

use bistre_protocol::lock_or_recover;
use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{MoneyMicros, ProviderDialect, ProviderProfile};
use tokio::sync::watch;

pub(crate) use crate::registry_parse::parse_source;
use crate::ssrf::PublicWebTransport;

/// Freshness window for a successful sync.
pub(crate) const REGISTRY_TTL: Duration = Duration::from_hours(24);
/// Version of the on-disk price cache; a different version is ignored and rebuilt.
pub(crate) const PRICE_CACHE_FORMAT: u32 = 10;
/// Cooldown after a sync that yielded no rates.
pub(crate) const REGISTRY_FAILURE_COOLDOWN: Duration = Duration::from_secs(60);
/// Maximum wait for one model's rate.
pub(crate) const REGISTRY_MODEL_WAIT: Duration = Duration::from_millis(2_500);
const MAX_CATALOG_BYTES: usize = 32 * 1024 * 1024;

/// Ordered catalog sources: (name, URL). `output_modalities=all` lists image, video, speech,
/// and transcription models too (the bare list holds text models only).
pub(crate) const PRICING_SOURCES: [(&str, &str); 4] = [
    (
        "openrouter",
        "https://openrouter.ai/api/v1/models?output_modalities=all",
    ),
    (
        "openrouter_images",
        "https://openrouter.ai/api/v1/images/models",
    ),
    (
        "openrouter_videos",
        "https://openrouter.ai/api/v1/videos/models",
    ),
    (
        "litellm",
        "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json",
    ),
];

/// One kind of content a model reads or writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Modality {
    Text,
    Image,
    Audio,
    Video,
    File,
}

impl Modality {
    const fn bit(self) -> u8 {
        match self {
            Self::Text => 1,
            Self::Image => 2,
            Self::Audio => 4,
            Self::Video => 8,
            Self::File => 16,
        }
    }

    /// A catalog's name for it (`speech` is spoken audio); other names (`embeddings`,
    /// `rerank`) are not content.
    fn from_catalog_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "text" => Some(Self::Text),
            "image" => Some(Self::Image),
            "audio" | "speech" => Some(Self::Audio),
            "video" => Some(Self::Video),
            "file" | "pdf" => Some(Self::File),
            _ => None,
        }
    }
}

/// A set of [`Modality`] values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(transparent)]
pub struct ModalitySet(u8);

impl ModalitySet {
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

/// Optional service-tier and long-context pricing rates stored out-of-line on [`ModelRates`]
/// so the common single-tier path stays compact on the stack and in the catalog table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub(crate) struct TierRates {
    /// Catalog priority-tier rates (micro-USD per 1M tokens) when reported.
    pub priority_input_per_mtok: Option<i64>,
    pub priority_output_per_mtok: Option<i64>,
    /// Catalog flex-tier rates (micro-USD per 1M tokens) when reported.
    pub flex_input_per_mtok: Option<i64>,
    pub flex_output_per_mtok: Option<i64>,
    /// Catalog fast-mode multiplier in basis points (`10_000` = 1.0x), when defined.
    pub fast_speed_bps: Option<u32>,
    /// Long-context input token threshold (e.g. `200_000`) above which long-context rates apply.
    pub long_context_threshold_tokens: Option<u64>,
    /// Long-context rates above `long_context_threshold_tokens` (micro-USD per 1M tokens).
    pub long_context_input_per_mtok: Option<i64>,
    pub long_context_output_per_mtok: Option<i64>,
    pub long_context_cached_input_per_mtok: Option<i64>,
    pub long_context_cache_write_per_mtok: Option<i64>,
}

impl TierRates {
    #[must_use]
    pub(crate) fn into_boxed_non_empty(self) -> Option<Box<Self>> {
        (self != Self::default()).then(|| Box::new(self))
    }

    fn fill_gaps(&mut self, other: &Self) {
        self.priority_input_per_mtok = self
            .priority_input_per_mtok
            .or(other.priority_input_per_mtok);
        self.priority_output_per_mtok = self
            .priority_output_per_mtok
            .or(other.priority_output_per_mtok);
        self.flex_input_per_mtok = self.flex_input_per_mtok.or(other.flex_input_per_mtok);
        self.flex_output_per_mtok = self.flex_output_per_mtok.or(other.flex_output_per_mtok);
        self.fast_speed_bps = self.fast_speed_bps.or(other.fast_speed_bps);
        self.long_context_threshold_tokens = self
            .long_context_threshold_tokens
            .or(other.long_context_threshold_tokens);
        self.long_context_input_per_mtok = self
            .long_context_input_per_mtok
            .or(other.long_context_input_per_mtok);
        self.long_context_output_per_mtok = self
            .long_context_output_per_mtok
            .or(other.long_context_output_per_mtok);
        self.long_context_cached_input_per_mtok = self
            .long_context_cached_input_per_mtok
            .or(other.long_context_cached_input_per_mtok);
        self.long_context_cache_write_per_mtok = self
            .long_context_cache_write_per_mtok
            .or(other.long_context_cache_write_per_mtok);
    }
}

/// Integer rates in micro-USD (per one million tokens unless the field says otherwise),
/// limits, and modalities of one model.
#[derive(Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub(crate) struct ModelRates {
    pub input_per_mtok: i64,
    pub output_per_mtok: i64,
    /// Cached-input (cache read) rate when the source reports one.
    pub cached_input_per_mtok: Option<i64>,
    /// Cache-write rate for the default (5-minute) TTL, when the source reports one.
    pub cache_write_per_mtok: Option<i64>,
    /// Cache-write rate for the 1-hour TTL, when the source reports one.
    pub cache_write_1h_per_mtok: Option<i64>,
    /// Separate reasoning-token rate when explicitly overridden per model.
    pub reasoning_per_mtok: Option<i64>,
    /// The model's conversation limit (context window) in tokens, when the source reports one.
    pub context_tokens: Option<u32>,
    /// Whether the model accepts a reasoning/thinking effort, when the source reports it.
    pub reasoning: Option<bool>,
    /// The thinking-effort levels the model accepts, when the source lists them.
    pub effort_levels: Option<crate::effort_levels::EffortSet>,
    /// The most tokens one reply may have, when the source reports it (Anthropic's
    /// required `max_tokens` comes from here, not a fixed number).
    pub max_output_tokens: Option<u32>,
    /// What the model reads, when the source says.
    pub input_modalities: Option<ModalitySet>,
    /// What the model writes, when the source says; it picks the request route (Spec 02 §7).
    pub output_modalities: Option<ModalitySet>,
    /// Micro-USD per generated image.
    pub per_image_micros: Option<i64>,
    /// Micro-USD per second of generated video (the dearest resolution).
    pub per_video_second_micros: Option<i64>,
    /// The longest video the model makes, in seconds.
    pub max_video_seconds: Option<u32>,
    /// Micro-USD per one million characters of text read aloud.
    pub per_mchar_micros: Option<i64>,
    /// Rate of a reply's picture tokens, when the source lists one apart from text.
    pub image_output_per_mtok: Option<i64>,
    /// Rate of a reply's sound tokens, when the source lists one apart from text.
    pub audio_output_per_mtok: Option<i64>,
    /// Micro-USD per provider web search (the dearest search size the source lists).
    pub per_search_micros: Option<i64>,
    /// Micro-USD per provider code session (`OpenAI` code interpreter container).
    pub per_code_session_micros: Option<i64>,
    /// Optional out-of-line service-tier and long-context pricing rates.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tiers: Option<Box<TierRates>>,
}

pub(crate) use crate::context::turn_context::cache_metrics::effective_cache_ratio_permille;

impl ModelRates {
    /// Fills fields this entry lacks from `other` (a later source or a prefix-less id).
    fn fill_gaps(&mut self, other: &Self) {
        self.cached_input_per_mtok = self.cached_input_per_mtok.or(other.cached_input_per_mtok);
        self.cache_write_per_mtok = self.cache_write_per_mtok.or(other.cache_write_per_mtok);
        self.cache_write_1h_per_mtok = self
            .cache_write_1h_per_mtok
            .or(other.cache_write_1h_per_mtok);
        self.reasoning_per_mtok = self.reasoning_per_mtok.or(other.reasoning_per_mtok);
        self.context_tokens = self.context_tokens.or(other.context_tokens);
        self.max_output_tokens = self.max_output_tokens.or(other.max_output_tokens);
        self.reasoning = self.reasoning.or(other.reasoning);
        self.effort_levels = self.effort_levels.or(other.effort_levels);
        self.input_modalities = self.input_modalities.or(other.input_modalities);
        self.output_modalities = self.output_modalities.or(other.output_modalities);
        self.per_image_micros = self.per_image_micros.or(other.per_image_micros);
        self.per_video_second_micros = self
            .per_video_second_micros
            .or(other.per_video_second_micros);
        self.max_video_seconds = self.max_video_seconds.or(other.max_video_seconds);
        self.per_mchar_micros = self.per_mchar_micros.or(other.per_mchar_micros);
        self.per_search_micros = self.per_search_micros.or(other.per_search_micros);
        self.image_output_per_mtok = self.image_output_per_mtok.or(other.image_output_per_mtok);
        self.audio_output_per_mtok = self.audio_output_per_mtok.or(other.audio_output_per_mtok);
        self.per_code_session_micros = self
            .per_code_session_micros
            .or(other.per_code_session_micros);
        if let Some(other_tiers) = other.tiers.as_deref() {
            if let Some(own_tiers) = self.tiers.as_deref_mut() {
                own_tiers.fill_gaps(other_tiers);
            } else {
                self.tiers = Some(Box::new(*other_tiers));
            }
        }
    }

    /// Whether the model writes text (an unknown model is treated as a text model).
    #[cfg(test)]
    #[must_use]
    pub(crate) fn writes_text(&self) -> bool {
        self.output_modalities
            .is_none_or(|m| m.contains(Modality::Text))
    }

    /// Micro-USD for `images` generated images, when the catalog prices images.
    #[must_use]
    pub(crate) fn image_cost(&self, images: u32) -> Option<MoneyMicros> {
        self.per_image_micros
            .map(|p| MoneyMicros::from_micros(p.saturating_mul(i64::from(images))))
    }

    /// The most one video can cost: the dearest per-second rate times the chosen length,
    /// else the longest one.
    #[must_use]
    pub(crate) fn video_cost_for(&self, seconds: Option<u32>) -> Option<MoneyMicros> {
        let per_second = self.per_video_second_micros?;
        let seconds = seconds.or(self.max_video_seconds)?;
        Some(MoneyMicros::from_micros(
            per_second.saturating_mul(i64::from(seconds)),
        ))
    }

    /// Micro-USD to read `chars` characters aloud. A per-token price is applied per character,
    /// an upper bound (a token is at least one character).
    #[must_use]
    pub(crate) fn speech_cost(&self, chars: u64) -> Option<MoneyMicros> {
        let rate = self
            .per_mchar_micros
            .or(Some(self.input_per_mtok))
            .filter(|&r| r > 0)?;
        let Ok(rate) = u128::try_from(rate) else {
            return None;
        };
        let total = u128::from(chars) * rate / 1_000_000;
        Some(MoneyMicros::from_micros(
            i64::try_from(total).unwrap_or(i64::MAX),
        ))
    }

    /// `tokens` of a reply at `out_per_mtok`, except its picture and sound tokens, which use
    /// their own rates when the catalog lists them.
    fn output_cost_with_rate(
        &self,
        tokens: u64,
        out_per_mtok: i64,
        usage: &bistre_protocol::UsageMetrics,
    ) -> u128 {
        let rate = |r: i64| u128::try_from(r).unwrap_or(0);
        let image = usage.output_image_tokens.min(tokens);
        let audio = usage.output_audio_tokens.min(tokens - image);
        let text = tokens - image - audio;
        let own = |r: Option<i64>| rate(r.unwrap_or(out_per_mtok));
        u128::from(text) * rate(out_per_mtok)
            + u128::from(image) * own(self.image_output_per_mtok)
            + u128::from(audio) * own(self.audio_output_per_mtok)
    }

    /// Catalog-derived multiplier in basis points (`10_000` = 1.0x) for pre-flight Wallet Shield
    /// reservations under a requested service tier.
    #[must_use]
    pub(crate) fn tier_reserve_bps(&self, tier: bistre_protocol::ServiceTier) -> u64 {
        let tiers = self.tiers.as_deref();
        match tier {
            bistre_protocol::ServiceTier::Auto | bistre_protocol::ServiceTier::Standard => 10_000,
            bistre_protocol::ServiceTier::Flex => {
                if let (Some(fi), true) = (
                    tiers.and_then(|t| t.flex_input_per_mtok),
                    self.input_per_mtok > 0,
                ) {
                    u64::try_from((i128::from(fi) * 10_000) / i128::from(self.input_per_mtok))
                        .unwrap_or(5_000)
                        .max(1)
                } else {
                    5_000
                }
            }
            bistre_protocol::ServiceTier::Priority => {
                if let (Some(pi), true) = (
                    tiers.and_then(|t| t.priority_input_per_mtok),
                    self.input_per_mtok > 0,
                ) {
                    u64::try_from((i128::from(pi) * 10_000) / i128::from(self.input_per_mtok))
                        .unwrap_or(20_000)
                        .max(10_000)
                } else {
                    20_000
                }
            }
            bistre_protocol::ServiceTier::Fast => {
                u64::from(tiers.and_then(|t| t.fast_speed_bps).unwrap_or(10_000)).max(10_000)
            }
        }
    }

    fn resolve_tier_rates(
        &self,
        dialect: ProviderDialect,
        usage: &bistre_protocol::UsageMetrics,
    ) -> (i64, i64, Option<i64>, Option<i64>, u128) {
        let tiers = self.tiers.as_deref();
        let prompt_tokens = if dialect == ProviderDialect::Anthropic {
            usage
                .input_tokens
                .saturating_add(usage.cached_input_tokens)
                .saturating_add(usage.cache_creation_input_tokens)
        } else {
            usage.input_tokens
        };
        let long_ctx = tiers
            .and_then(|t| t.long_context_threshold_tokens)
            .is_some_and(|thr| prompt_tokens > thr);
        let mut in_rate = if long_ctx {
            tiers
                .and_then(|t| t.long_context_input_per_mtok)
                .unwrap_or(self.input_per_mtok)
        } else {
            self.input_per_mtok
        };
        let mut out_rate = if long_ctx {
            tiers
                .and_then(|t| t.long_context_output_per_mtok)
                .unwrap_or(self.output_per_mtok)
        } else {
            self.output_per_mtok
        };
        let read_rate = if long_ctx {
            tiers
                .and_then(|t| t.long_context_cached_input_per_mtok)
                .or(self.cached_input_per_mtok)
        } else {
            self.cached_input_per_mtok
        };
        let write_rate = if long_ctx {
            tiers
                .and_then(|t| t.long_context_cache_write_per_mtok)
                .or(self.cache_write_per_mtok)
        } else {
            self.cache_write_per_mtok
        };
        let mut scale_bps: u128 = 10_000;
        let prio_in = tiers.and_then(|t| t.priority_input_per_mtok);
        let prio_out = tiers.and_then(|t| t.priority_output_per_mtok);
        let flex_in = tiers.and_then(|t| t.flex_input_per_mtok);
        let flex_out = tiers.and_then(|t| t.flex_output_per_mtok);
        if usage.priority_tier {
            if prio_in.is_some() || prio_out.is_some() {
                in_rate = prio_in.unwrap_or(in_rate);
                out_rate = prio_out.unwrap_or(out_rate);
            } else {
                scale_bps = 20_000;
            }
        } else if usage.flex_tier {
            if flex_in.is_some() || flex_out.is_some() {
                in_rate = flex_in.unwrap_or(in_rate);
                out_rate = flex_out.unwrap_or(out_rate);
            } else {
                scale_bps = 5_000;
            }
        }
        if usage.fast_speed
            && let Some(bps) = tiers.and_then(|t| t.fast_speed_bps)
        {
            scale_bps = scale_bps.saturating_mul(u128::from(bps)) / 10_000;
        }
        (in_rate, out_rate, read_rate, write_rate, scale_bps)
    }

    /// Dialect-accurate exact micro-USD cost using catalog-defined tier & long-context rates.
    ///
    /// - Anthropic's `input_tokens` **excludes** `cache_read_input_tokens` and
    ///   `cache_creation_input_tokens` (additive billing). Missing cache-write rates fall back
    ///   to the base input rate so a partial catalog entry never zeroes out turn settlement.
    /// - `OpenAI`, Gemini, and `CustomOpenAi` report `input_tokens` **inclusive** of cached tokens.
    /// - Gemini thinking tokens are billed as output on top of `output_tokens`.
    pub(crate) fn cost_for_dialect(
        &self,
        dialect: ProviderDialect,
        usage: &bistre_protocol::UsageMetrics,
    ) -> Option<MoneyMicros> {
        if self.input_per_mtok < 0 || self.output_per_mtok < 0 {
            return None;
        }
        let rate = |r: i64| u128::try_from(r).unwrap_or(0);
        let (in_per_mtok, out_per_mtok, read_opt, write_opt, scale_bps) =
            self.resolve_tier_rates(dialect, usage);
        let base_in = rate(in_per_mtok);
        let read_rate = rate(read_opt.unwrap_or(in_per_mtok));
        let out_cost = if let Some(reason_rate) = self.reasoning_per_mtok {
            let r_cost = u128::from(usage.reasoning_tokens) * rate(reason_rate);
            let non_reason_out = if dialect == ProviderDialect::GoogleGemini {
                usage.output_tokens
            } else {
                usage.output_tokens.saturating_sub(usage.reasoning_tokens)
            };
            r_cost + self.output_cost_with_rate(non_reason_out, out_per_mtok, usage)
        } else {
            let billed_output = if dialect == ProviderDialect::GoogleGemini {
                usage.output_tokens.saturating_add(usage.reasoning_tokens)
            } else {
                usage.output_tokens
            };
            self.output_cost_with_rate(billed_output, out_per_mtok, usage)
        };
        let token_total = if dialect == ProviderDialect::Anthropic {
            let one_hour = usage
                .cache_creation_1h_input_tokens
                .min(usage.cache_creation_input_tokens);
            let five_min = usage.cache_creation_input_tokens - one_hour;
            let short_write = rate(write_opt.unwrap_or(in_per_mtok));
            let long_write = rate(
                self.cache_write_1h_per_mtok
                    .or(write_opt)
                    .unwrap_or(in_per_mtok),
            );
            u128::from(usage.input_tokens) * base_in
                + u128::from(usage.cached_input_tokens) * read_rate
                + u128::from(five_min) * short_write
                + u128::from(one_hour) * long_write
                + out_cost
        } else {
            let cached = usage.cached_input_tokens.min(usage.input_tokens);
            let remaining = usage.input_tokens - cached;
            let writes = usage.cache_creation_input_tokens.min(remaining);
            let long_writes = usage.cache_creation_1h_input_tokens.min(writes);
            let short_writes = writes - long_writes;
            let fresh = remaining - writes;
            let short_write_rate = write_opt.map_or_else(|| base_in.saturating_mul(5) / 4, rate);
            let long_write_rate = self
                .cache_write_1h_per_mtok
                .map_or_else(|| base_in.saturating_mul(5) / 2, rate);
            u128::from(fresh) * base_in
                + u128::from(cached) * read_rate
                + u128::from(short_writes) * short_write_rate
                + u128::from(long_writes) * long_write_rate
                + out_cost
        };
        let scaled_tokens = token_total.saturating_mul(scale_bps) / 10_000;
        let search_fee = if usage.web_searches > 0 {
            u128::from(usage.web_searches) * rate(self.per_search_micros?) * 1_000_000
        } else {
            0
        };
        let code_fee = if usage.code_sessions > 0 {
            u128::from(usage.code_sessions) * rate(self.per_code_session_micros?) * 1_000_000
        } else {
            0
        };
        Some(MoneyMicros::from_micros(
            i64::try_from((scaled_tokens + search_fee + code_fee) / 1_000_000).unwrap_or(i64::MAX),
        ))
    }
}
/// Parses a decimal (`"0.000000075"`, `"7.5e-8"`, `"2.5"`) times `10^scale` into an integer,
/// truncating below one unit. Returns `None` for negatives, NaN-like text, or overflow.
pub(crate) fn parse_decimal_scaled(text: &str, scale: u32) -> Option<i64> {
    let t = text.trim();
    if t.is_empty() || t.starts_with('-') {
        return None;
    }
    let (mantissa, exp) = if let Some((m, e)) = t.split_once(['e', 'E']) {
        let Ok(exp) = e.parse::<i32>() else {
            return None;
        };
        (m, exp)
    } else {
        (t, 0)
    };
    let (int_part, frac_part) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    if !int_part
        .bytes()
        .chain(frac_part.bytes())
        .all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let digits = format!("{int_part}{frac_part}");
    // A catalog number's exponent is untrusted: overflow makes the price unknown.
    let (Ok(frac_len), Ok(scale_i32)) = (i32::try_from(frac_part.len()), i32::try_from(scale))
    else {
        return None;
    };
    let shift = scale_i32.checked_add(exp)?.checked_sub(frac_len)?;
    let significant = digits.trim_start_matches('0');
    let mut value: i128 = if significant.is_empty() {
        0
    } else if let Ok(v) = significant.parse::<i128>() {
        v
    } else {
        return None;
    };
    // Zero never overflows or reaches zero, so the loops below would run `shift` times.
    if value == 0 {
        return Some(0);
    }
    if shift >= 0 {
        for _ in 0..shift {
            value = value.checked_mul(10)?;
        }
    } else {
        for _ in 0..shift.unsigned_abs() {
            value /= 10;
            if value == 0 {
                break;
            }
        }
    }
    let Ok(v) = i64::try_from(value) else {
        return None;
    };
    Some(v)
}

/// One model as one source lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CatalogEntry {
    /// The provider the source lists it under (`openrouter`, `openai`, `azure`), if any.
    pub namespace: Option<String>,
    pub id: String,
    pub rates: ModelRates,
    pub extras: ModelExtras,
}

/// Most values kept per media choice list.
pub(crate) const MAX_MEDIA_CHOICES: usize = 32;

/// What a media model lets the user pick, as the catalog lists it. Empty means the model
/// offers no choice the catalog names (the provider's default applies).
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub(crate) struct ModelExtras {
    /// The first voice the source names for a speech model.
    pub voice: Option<String>,
    /// Picture shapes (`16:9`, `9:19.5`); `auto` is left out (it is the default).
    pub aspect_ratios: Vec<String>,
    /// Output sizes (`1K`, `2K`, `720p`).
    pub resolutions: Vec<String>,
    /// Video lengths in seconds.
    pub durations_s: Vec<u32>,
}

impl ModelExtras {
    fn fill_gaps(&mut self, other: &Self) {
        if self.voice.is_none() {
            self.voice.clone_from(&other.voice);
        }
        for (mine, theirs) in [
            (&mut self.aspect_ratios, &other.aspect_ratios),
            (&mut self.resolutions, &other.resolutions),
        ] {
            if mine.is_empty() {
                mine.clone_from(theirs);
            }
        }
        if self.durations_s.is_empty() {
            self.durations_s.clone_from(&other.durations_s);
        }
    }

    fn is_empty(&self) -> bool {
        self == &Self::default()
    }
}

/// Which catalog namespace a provider is billed under: `gemini` for the Gemini dialect,
/// else the second-to-last label of its API host (`api.deepseek.com` → `deepseek`), which
/// matches a namespace exactly or as `<label>_...` (`api.together.xyz` → `together_ai`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct CatalogScope {
    label: Option<String>,
}

impl CatalogScope {
    /// No provider: plain and maker ids only.
    pub(crate) const ANY: Self = Self { label: None };

    #[must_use]
    pub(crate) fn of(provider: &ProviderProfile) -> Self {
        if provider.dialect == ProviderDialect::GoogleGemini {
            return Self {
                label: Some("gemini".to_owned()),
            };
        }
        let host = reqwest::Url::parse(provider.base_url.trim()).map_or(None, |u| {
            u.host_str()
                .map(str::to_ascii_lowercase)
                .filter(|h| h.parse::<std::net::IpAddr>().is_err() && !h.starts_with('['))
        });
        let label = host.and_then(|h| {
            let mut labels = h.rsplit('.');
            labels.next();
            labels.next().map(str::to_owned)
        });
        Self { label }
    }
}

fn normalize_id(id: &str) -> String {
    id.trim().to_ascii_lowercase()
}

fn short_id(full: &str) -> &str {
    full.rsplit('/').next().unwrap_or(full)
}

/// Key prefix of the last-resort tier: any source's entry by its id without prefix.
const ANY_SHORT: &str = "~";

/// Immutable snapshot of known models.
#[derive(Debug, Clone, Default)]
pub(crate) struct RateTable {
    rates: HashMap<String, ModelRates>,
    extras: HashMap<String, ModelExtras>,
    namespaces: BTreeSet<String>,
}

impl RateTable {
    fn put(&mut self, key: String, rates: &ModelRates) {
        self.rates
            .entry(key)
            .and_modify(|known| known.fill_gaps(rates))
            .or_insert_with(|| rates.clone());
    }

    /// Fills gaps only: a key already present keeps its earlier-source rate.
    ///
    /// Keys: `<namespace>:<id>` (the id without the namespace's own prefix), the plain id,
    /// the maker's id without its `vendor/` prefix (from `OpenRouter`, whose ids are
    /// `maker/model` at the maker's price, and from unprefixed `LiteLLM` ids, which are the
    /// makers' own APIs), and `~<id without prefix>` from any source as the last resort.
    pub(crate) fn merge_gaps(&mut self, entries: Vec<CatalogEntry>) {
        for entry in entries {
            let full = normalize_id(&entry.id);
            let short = short_id(&full).to_owned();
            if !entry.extras.is_empty() {
                for key in [full.clone(), short.clone()] {
                    self.extras
                        .entry(key)
                        .and_modify(|known| known.fill_gaps(&entry.extras))
                        .or_insert_with(|| entry.extras.clone());
                }
            }
            // An entry that carries only choices adds no rates.
            if entry.rates == ModelRates::default() {
                continue;
            }
            let openrouter = entry.namespace.as_deref() == Some("openrouter");
            if let Some(ns) = &entry.namespace {
                let own = full
                    .strip_prefix(ns.as_str())
                    .and_then(|rest| rest.strip_prefix('/'))
                    .unwrap_or(&full);
                self.put(format!("{ns}:{own}"), &entry.rates);
                self.namespaces.insert(ns.clone());
            }
            self.put(full.clone(), &entry.rates);
            // `~vendor/x` ids on OpenRouter are moving aliases, never a maker's own id.
            let alias = full.starts_with('~');
            let maker = (openrouter && !alias) || !full.contains('/');
            if maker && short != full {
                self.put(short.clone(), &entry.rates);
            }
            if !alias {
                self.put(format!("{ANY_SHORT}{short}"), &entry.rates);
            }
        }
    }

    /// A refresh's prices replace what was known ("Update prices now" never changed a
    /// known price: syncs only filled gaps); ids no source returned this time keep their
    /// old price, so one failed source does not lose prices.
    #[must_use]
    pub(crate) fn refreshed_from(&self, fresh: &Self) -> Self {
        let mut next = fresh.clone();
        for (id, old) in &self.rates {
            next.rates.entry(id.clone()).or_insert_with(|| old.clone());
        }
        for (id, old) in &self.extras {
            next.extras.entry(id.clone()).or_insert_with(|| old.clone());
        }
        next.namespaces.extend(self.namespaces.iter().cloned());
        next
    }

    fn namespace_of(&self, scope: &CatalogScope) -> Option<&str> {
        let label = scope.label.as_deref()?;
        if let Some(ns) = self.namespaces.get(label) {
            return Some(ns);
        }
        let prefix = format!("{label}_");
        self.namespaces
            .iter()
            .find(|ns| ns.starts_with(&prefix))
            .map(String::as_str)
    }

    /// The scoped entry first, then the plain id, the maker's id, and the last resort; each
    /// later match only fills fields the earlier one lacks.
    pub(crate) fn lookup(&self, scope: &CatalogScope, model: &str) -> Option<ModelRates> {
        let full = normalize_id(model);
        let short = short_id(&full);
        let mut keys = Vec::with_capacity(5);
        if let Some(ns) = self.namespace_of(scope) {
            let own = full
                .strip_prefix(ns)
                .and_then(|rest| rest.strip_prefix('/'))
                .unwrap_or(&full);
            keys.push(format!("{ns}:{own}"));
            keys.push(format!("{ns}:{short}"));
        }
        keys.push(full.clone());
        keys.push(short.to_owned());
        keys.push(format!("{ANY_SHORT}{short}"));
        let mut found = keys.iter().filter_map(|k| self.rates.get(k));
        let mut rates = found.next()?.clone();
        for other in found {
            rates.fill_gaps(other);
        }
        Some(rates)
    }

    /// The voice and media choices the catalog lists for `model` (by its id, else the
    /// maker's id without prefix).
    pub(crate) fn extras(&self, model: &str) -> Option<&ModelExtras> {
        let full = normalize_id(model);
        self.extras
            .get(&full)
            .or_else(|| self.extras.get(short_id(&full)))
    }

    /// The first voice the catalog names for a speech model.
    pub(crate) fn voice(&self, model: &str) -> Option<&str> {
        self.extras(model)?.voice.as_deref()
    }
}

#[derive(Debug, Default)]
struct SyncClock {
    last_success: Option<Instant>,
    last_empty: Option<Instant>,
}

/// Process-wide single-flight pricing registry.
#[derive(Debug)]
pub(crate) struct PricingRegistry {
    table_tx: watch::Sender<Arc<RateTable>>,
    syncing: AtomicBool,
    clock: Mutex<SyncClock>,
    /// Where the merged table is cached between launches (`None` in tests).
    cache_path: Option<PathBuf>,
    /// The running refresh, stopped and awaited by [`Self::stop_sync`] so no download or
    /// cache write outlives the engine (it writes into the data folder).
    sync_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

#[derive(Debug, serde::Serialize, serde::Deserialize)]
struct PriceCache {
    format: u32,
    fetched_at_ms: i64,
    /// Keyed as in [`RateTable::merge_gaps`].
    rates: HashMap<String, ModelRates>,
    extras: HashMap<String, ModelExtras>,
    namespaces: BTreeSet<String>,
}

impl Default for PricingRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl PricingRegistry {
    pub(crate) fn new() -> Self {
        let (table_tx, _) = watch::channel(Arc::new(RateTable::default()));
        Self {
            table_tx,
            syncing: AtomicBool::new(false),
            clock: Mutex::new(SyncClock::default()),
            cache_path: None,
            sync_task: Mutex::new(None),
        }
    }

    /// A registry backed by an on-disk cache: a fresh cache (same format, under 24 h old)
    /// is loaded immediately and counts as the last successful sync.
    pub(crate) fn with_cache(path: PathBuf) -> Self {
        let mut registry = Self::new();
        let cache = std::fs::read(&path)
            .map_err(|err| tracing::debug!(%err, "no price cache yet"))
            .and_then(|bytes| {
                serde_json::from_slice::<PriceCache>(&bytes)
                    .map_err(|err| tracing::debug!(%err, "price cache unreadable; rebuilt on sync"))
            });
        if let Ok(cache) = cache
            && cache.format == PRICE_CACHE_FORMAT
        {
            let age = u64::try_from(
                crate::turn_context::utc_now_unix_ms().saturating_sub(cache.fetched_at_ms),
            )
            .unwrap_or(0);
            let (rates, extras, namespaces) = (cache.rates, cache.extras, cache.namespaces);
            registry.table_tx.send_replace(Arc::new(RateTable {
                rates,
                extras,
                namespaces,
            }));
            lock_or_recover(&registry.clock, "clock").last_success =
                Instant::now().checked_sub(Duration::from_millis(age));
        }
        registry.cache_path = Some(path);
        registry
    }

    fn save_cache(&self) {
        let Some(path) = &self.cache_path else { return };
        let table = self.snapshot();
        let cache = PriceCache {
            format: PRICE_CACHE_FORMAT,
            fetched_at_ms: crate::turn_context::utc_now_unix_ms(),
            rates: table.rates.clone(),
            extras: table.extras.clone(),
            namespaces: table.namespaces.clone(),
        };
        let written = serde_json::to_vec(&cache)
            .map_err(std::io::Error::other)
            .and_then(|bytes| bistre_protocol::atomic_write_bytes(path, &bytes));
        if let Err(err) = written {
            tracing::warn!(error = %err, "price cache write failed; prices refresh again next start");
        }
    }

    /// Current snapshot (never blocks).
    pub(crate) fn snapshot(&self) -> Arc<RateTable> {
        Arc::clone(&self.table_tx.borrow())
    }

    /// Publishes a merged snapshot (used by the sync task and tests).
    #[cfg(test)]
    pub(crate) fn publish(&self, entries: Vec<CatalogEntry>) {
        let mut next = (*self.snapshot()).clone();
        next.merge_gaps(entries);
        self.table_tx.send_replace(Arc::new(next));
    }

    fn sync_due(&self) -> bool {
        let clock = lock_or_recover(&self.clock, "clock");
        let fresh = clock
            .last_success
            .is_some_and(|t| t.elapsed() < REGISTRY_TTL);
        let cooling = clock
            .last_empty
            .is_some_and(|t| t.elapsed() < REGISTRY_FAILURE_COOLDOWN);
        !fresh && !cooling
    }

    /// Starts one detached background sync when stale (single-flight; returns immediately).
    pub(crate) fn ensure_fresh(self: &Arc<Self>, web: &PublicWebTransport) {
        if self.sync_due() {
            self.start_sync(web);
        }
    }

    /// Starts a sync now regardless of age (the user's "Update prices now").
    pub(crate) fn force_refresh(self: &Arc<Self>, web: &PublicWebTransport) {
        self.start_sync(web);
    }

    fn start_sync(self: &Arc<Self>, web: &PublicWebTransport) {
        // Outside a Tokio runtime there is nothing to run the download on.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            tracing::warn!("price refresh skipped: no async runtime");
            return;
        };
        if self
            .syncing
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        let registry = Arc::clone(self);
        let web = web.clone();
        let task = runtime.spawn(async move {
            let mut any = false;
            let base = registry.snapshot();
            let mut fresh = RateTable::default();
            for (name, url) in PRICING_SOURCES {
                let Ok(fetched) = web.get(url, MAX_CATALOG_BYTES).await else {
                    continue;
                };
                if fetched.truncated || !(200..300).contains(&fetched.status) {
                    continue;
                }
                let entries = parse_source(name, &fetched.body);
                any |= !entries.is_empty();
                // Within one refresh an earlier source wins and later ones fill its gaps; the
                // refresh as a whole wins over the prices known before it.
                fresh.merge_gaps(entries);
                let updated = Arc::new(base.refreshed_from(&fresh));
                registry.table_tx.send_replace(updated);
            }
            {
                let mut clock = lock_or_recover(&registry.clock, "clock");
                if any {
                    clock.last_success = Some(Instant::now());
                } else {
                    clock.last_empty = Some(Instant::now());
                }
            }
            if any {
                registry.save_cache();
            }
            registry.syncing.store(false, Ordering::Release);
            // Wake any `rates_for` waiters so unknown models return immediately instead of
            // sitting until `REGISTRY_MODEL_WAIT` expires.
            registry.table_tx.send_modify(|_| {});
        });
        *lock_or_recover(&self.sync_task, "sync_task") = Some(task);
    }

    /// Stops a running refresh and waits until it has ended. The cache write has no await
    /// point, so a stop never cuts it in half.
    pub(crate) async fn stop_sync(&self) {
        let task = lock_or_recover(&self.sync_task, "sync_task").take();
        if let Some(task) = task {
            task.abort();
            if let Err(err) = task.await
                && !err.is_cancelled()
            {
                tracing::warn!(%err, "price refresh ended with a panic");
            }
        }
        self.syncing.store(false, Ordering::Release);
        self.table_tx.send_modify(|_| {});
    }

    /// Rate for `model` as `scope`'s provider serves it, waiting up to
    /// [`REGISTRY_MODEL_WAIT`] for an in-flight sync to publish it.
    pub(crate) async fn rates_for(&self, scope: &CatalogScope, model: &str) -> Option<ModelRates> {
        let mut rx = self.table_tx.subscribe();
        if let Some(r) = rx.borrow().lookup(scope, model) {
            return Some(r);
        }
        if !self.syncing.load(Ordering::Acquire) {
            return None;
        }
        let wait = async {
            while rx.changed().await.is_ok() {
                if let Some(r) = rx.borrow().lookup(scope, model) {
                    return Some(r);
                }
                if !self.syncing.load(Ordering::Acquire) {
                    return None;
                }
            }
            None
        };
        let Ok(rates) = tokio::time::timeout(REGISTRY_MODEL_WAIT, wait).await else {
            return None;
        };
        rates
    }
}

#[cfg(test)]
#[path = "registry_tests.rs"]
mod tests;
