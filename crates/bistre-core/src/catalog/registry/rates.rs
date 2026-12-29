//! Integer model pricing math, service-tier rates, and decimal scaling for the live catalog.

use bistre_protocol::{MoneyMicros, ProviderDialect};

use super::ModalitySet;

/// Optional service-tier and long-context pricing rates stored out-of-line on [`ModelRates`]
/// so the common single-tier path stays compact on the stack and in the catalog table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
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

macro_rules! fill_opt {
    ($dst:expr, $src:expr, $($field:ident),+ $(,)?) => {
        $($dst.$field = $dst.$field.or($src.$field);)+
    };
}

impl TierRates {
    fn fill_gaps(&mut self, other: &Self) {
        fill_opt!(
            self,
            other,
            priority_input_per_mtok,
            priority_output_per_mtok,
            flex_input_per_mtok,
            flex_output_per_mtok,
            fast_speed_bps,
            long_context_threshold_tokens,
            long_context_input_per_mtok,
            long_context_output_per_mtok,
            long_context_cached_input_per_mtok,
            long_context_cache_write_per_mtok,
        );
    }
}

/// Integer rates in micro-USD (per one million tokens unless the field says otherwise),
/// limits, and modalities of one model.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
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
    /// Whether the model accepts tool/function calling, when the source reports it.
    pub supports_tools: Option<bool>,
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
    pub tiers: Option<Box<TierRates>>,
}

impl ModelRates {
    /// Fills fields this entry lacks from `other` (a later entry or a prefix-less id).
    pub(super) fn fill_gaps(&mut self, other: &Self) {
        fill_opt!(
            self,
            other,
            cached_input_per_mtok,
            cache_write_per_mtok,
            cache_write_1h_per_mtok,
            reasoning_per_mtok,
            context_tokens,
            max_output_tokens,
            reasoning,
            supports_tools,
            effort_levels,
            input_modalities,
            output_modalities,
            per_image_micros,
            per_video_second_micros,
            max_video_seconds,
            per_mchar_micros,
            per_search_micros,
            image_output_per_mtok,
            audio_output_per_mtok,
            per_code_session_micros,
        );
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
            .is_none_or(|m| m.contains(super::Modality::Text))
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
        let ratio = |rate: Option<i64>, default: u64, min: u64| {
            rate.filter(|_| self.input_per_mtok > 0)
                .and_then(|r| {
                    crate::ok_opt(u64::try_from(
                        (i128::from(r) * 10_000) / i128::from(self.input_per_mtok),
                    ))
                })
                .unwrap_or(default)
                .max(min)
        };
        match tier {
            bistre_protocol::ServiceTier::Auto | bistre_protocol::ServiceTier::Standard => 10_000,
            bistre_protocol::ServiceTier::Flex => {
                ratio(tiers.and_then(|t| t.flex_input_per_mtok), 5_000, 1)
            }
            bistre_protocol::ServiceTier::Priority => ratio(
                tiers.and_then(|t| t.priority_input_per_mtok),
                20_000,
                10_000,
            ),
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
        let long_tiers = tiers.filter(|t| {
            t.long_context_threshold_tokens
                .is_some_and(|thr| prompt_tokens > thr)
        });
        let mut in_rate = long_tiers
            .and_then(|t| t.long_context_input_per_mtok)
            .unwrap_or(self.input_per_mtok);
        let mut out_rate = long_tiers
            .and_then(|t| t.long_context_output_per_mtok)
            .unwrap_or(self.output_per_mtok);
        let read_rate = long_tiers
            .and_then(|t| t.long_context_cached_input_per_mtok)
            .or(self.cached_input_per_mtok);
        let write_rate = long_tiers
            .and_then(|t| t.long_context_cache_write_per_mtok)
            .or(self.cache_write_per_mtok);
        let mut scale_bps: u128 = 10_000;
        let apply_tier = |in_opt: Option<i64>,
                          out_opt: Option<i64>,
                          fallback_bps: u128,
                          in_r: &mut i64,
                          out_r: &mut i64,
                          bps: &mut u128| {
            if in_opt.is_some() || out_opt.is_some() {
                *in_r = in_opt.unwrap_or(*in_r);
                *out_r = out_opt.unwrap_or(*out_r);
            } else {
                *bps = fallback_bps;
            }
        };
        if usage.priority_tier {
            apply_tier(
                tiers.and_then(|t| t.priority_input_per_mtok),
                tiers.and_then(|t| t.priority_output_per_mtok),
                20_000,
                &mut in_rate,
                &mut out_rate,
                &mut scale_bps,
            );
        } else if usage.flex_tier {
            apply_tier(
                tiers.and_then(|t| t.flex_input_per_mtok),
                tiers.and_then(|t| t.flex_output_per_mtok),
                5_000,
                &mut in_rate,
                &mut out_rate,
                &mut scale_bps,
            );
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
    let (mantissa, exp) = match t.split_once(['e', 'E']) {
        Some((m, e)) => (m, crate::ok_opt(e.parse::<i32>())?),
        None => (t, 0),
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
    let shift = crate::ok_opt(i32::try_from(scale))?
        .checked_add(exp)?
        .checked_sub(crate::ok_opt(i32::try_from(frac_part.len()))?)?;
    let significant = digits.trim_start_matches('0');
    let mut value: i128 = if significant.is_empty() {
        return Some(0);
    } else {
        crate::ok_opt(significant.parse::<i128>())?
    };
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
    crate::ok_opt(i64::try_from(value))
}
