//! Binary decoder for the on-disk [`PriceCache`].

use std::collections::{BTreeSet, HashMap};

use super::registry::{
    ModalitySet, ModelExtras, ModelRates, PRICE_CACHE_FORMAT, PriceCache, TierRates,
};
use super::registry_cache_codec::{
    CACHE_HEADER_BYTES, EXTRAS_ASPECT_RATIOS, EXTRAS_DURATIONS_S, EXTRAS_RESOLUTIONS, EXTRAS_VOICE,
    MAGIC, MAX_CACHE_BYTES, MAX_EXTRAS_ENTRIES, MAX_EXTRAS_VEC_LEN, MAX_NAMESPACES,
    MAX_RATE_ENTRIES, MAX_STRING_LEN, RATE_AUDIO_OUT, RATE_CACHE_WRITE, RATE_CACHE_WRITE_1H,
    RATE_CACHED_INPUT, RATE_CONTEXT_TOKENS, RATE_EFFORT_LEVELS, RATE_IMAGE_OUT,
    RATE_INPUT_MODALITIES, RATE_MAX_OUTPUT_TOKENS, RATE_MAX_VIDEO_SECS, RATE_OUTPUT_MODALITIES,
    RATE_PER_CODE_SESSION, RATE_PER_IMAGE, RATE_PER_MCHAR, RATE_PER_SEARCH, RATE_PER_VIDEO_SEC,
    RATE_REASONING_PER_MTOK, RATE_REASONING_PRESENT, RATE_REASONING_TRUE, RATE_TIERS,
    RATE_TOOLS_PRESENT, RATE_TOOLS_TRUE, TIER_FAST_SPEED_BPS, TIER_FLEX_IN, TIER_FLEX_OUT,
    TIER_LONG_CTX_CACHE_WRITE, TIER_LONG_CTX_CACHED_IN, TIER_LONG_CTX_IN, TIER_LONG_CTX_OUT,
    TIER_LONG_CTX_THRESHOLD, TIER_PRIORITY_IN, TIER_PRIORITY_OUT, VALID_EFFORT_BITS,
    VALID_EXTRAS_FLAGS, VALID_MODALITY_BITS, VALID_RATE_FLAGS, VALID_TIER_FLAGS,
};
use crate::effort_levels::EffortSet;

type DecodeResult<T> = Result<T, ()>;

struct Decoder<'a> {
    bytes: &'a [u8],
}

impl<'a> Decoder<'a> {
    const fn new(bytes: &'a [u8]) -> Self {
        Self { bytes }
    }

    fn read_array<const N: usize>(&mut self) -> DecodeResult<[u8; N]> {
        let (&chunk, rest) = self.bytes.split_first_chunk::<N>().ok_or(())?;
        self.bytes = rest;
        Ok(chunk)
    }

    fn read_u8(&mut self) -> DecodeResult<u8> {
        let (&byte, rest) = self.bytes.split_first().ok_or(())?;
        self.bytes = rest;
        Ok(byte)
    }

    fn read_u16(&mut self) -> DecodeResult<u16> {
        Ok(u16::from_le_bytes(self.read_array::<2>()?))
    }

    fn read_u32(&mut self) -> DecodeResult<u32> {
        Ok(u32::from_le_bytes(self.read_array::<4>()?))
    }

    fn read_u64(&mut self) -> DecodeResult<u64> {
        Ok(u64::from_le_bytes(self.read_array::<8>()?))
    }

    fn read_i64(&mut self) -> DecodeResult<i64> {
        Ok(i64::from_le_bytes(self.read_array::<8>()?))
    }

    fn read_nonneg_i64(&mut self) -> DecodeResult<i64> {
        let val = self.read_i64()?;
        (val >= 0).then_some(val).ok_or(())
    }

    fn opt_nonneg_i64(&mut self, on: bool) -> DecodeResult<Option<i64>> {
        if on {
            Ok(Some(self.read_nonneg_i64()?))
        } else {
            Ok(None)
        }
    }

    fn opt_u32(&mut self, on: bool) -> DecodeResult<Option<u32>> {
        if on {
            Ok(Some(self.read_u32()?))
        } else {
            Ok(None)
        }
    }

    fn opt_u64(&mut self, on: bool) -> DecodeResult<Option<u64>> {
        if on {
            Ok(Some(self.read_u64()?))
        } else {
            Ok(None)
        }
    }

    fn opt_modality(&mut self, on: bool) -> DecodeResult<Option<ModalitySet>> {
        if !on {
            return Ok(None);
        }
        let bits = self.read_u8()?;
        (bits & !VALID_MODALITY_BITS == 0)
            .then_some(Some(ModalitySet::from_bits(bits)))
            .ok_or(())
    }

    fn opt_effort(&mut self, on: bool) -> DecodeResult<Option<EffortSet>> {
        if !on {
            return Ok(None);
        }
        let bits = self.read_u8()?;
        (bits & !VALID_EFFORT_BITS == 0)
            .then_some(Some(EffortSet::from_bits(bits)))
            .ok_or(())
    }

    fn read_var_u32(&mut self) -> DecodeResult<u32> {
        let mut result = 0u32;
        let mut shift = 0u32;
        loop {
            let byte = self.read_u8()?;
            if (shift == 28 && byte >= 0x10) || (shift > 0 && byte == 0) {
                return Err(());
            }
            result |= u32::from(byte & 0x7F) << shift;
            if byte & 0x80 == 0 {
                return Ok(result);
            }
            shift += 7;
        }
    }

    fn read_len(&mut self, max: usize) -> DecodeResult<usize> {
        let Ok(count) = usize::try_from(self.read_var_u32()?) else {
            return Err(());
        };
        (count <= max).then_some(count).ok_or(())
    }

    fn read_str(&mut self) -> DecodeResult<String> {
        let len = self.read_len(MAX_STRING_LEN)?;
        let (head, rest) = self.bytes.split_at_checked(len).ok_or(())?;
        self.bytes = rest;
        match std::str::from_utf8(head) {
            Ok(s) => Ok(s.to_owned()),
            Err(_) => Err(()),
        }
    }

    fn read_nonempty_str(&mut self) -> DecodeResult<String> {
        let s = self.read_str()?;
        (!s.is_empty()).then_some(s).ok_or(())
    }

    fn read_str_vec(&mut self) -> DecodeResult<Vec<String>> {
        let count = self.read_len(MAX_EXTRAS_VEC_LEN)?;
        let mut out = Vec::with_capacity(count.min(self.bytes.len()));
        for _ in 0..count {
            out.push(self.read_str()?);
        }
        Ok(out)
    }

    fn read_tiers(&mut self) -> DecodeResult<TierRates> {
        let f = self.read_u16()?;
        if f & !VALID_TIER_FLAGS != 0 {
            return Err(());
        }
        Ok(TierRates {
            priority_input_per_mtok: self.opt_nonneg_i64(f & TIER_PRIORITY_IN != 0)?,
            priority_output_per_mtok: self.opt_nonneg_i64(f & TIER_PRIORITY_OUT != 0)?,
            flex_input_per_mtok: self.opt_nonneg_i64(f & TIER_FLEX_IN != 0)?,
            flex_output_per_mtok: self.opt_nonneg_i64(f & TIER_FLEX_OUT != 0)?,
            fast_speed_bps: self.opt_u32(f & TIER_FAST_SPEED_BPS != 0)?,
            long_context_threshold_tokens: self.opt_u64(f & TIER_LONG_CTX_THRESHOLD != 0)?,
            long_context_input_per_mtok: self.opt_nonneg_i64(f & TIER_LONG_CTX_IN != 0)?,
            long_context_output_per_mtok: self.opt_nonneg_i64(f & TIER_LONG_CTX_OUT != 0)?,
            long_context_cached_input_per_mtok: self
                .opt_nonneg_i64(f & TIER_LONG_CTX_CACHED_IN != 0)?,
            long_context_cache_write_per_mtok: self
                .opt_nonneg_i64(f & TIER_LONG_CTX_CACHE_WRITE != 0)?,
        })
    }

    fn read_rates(&mut self) -> DecodeResult<ModelRates> {
        let f = self.read_u32()?;
        let has_reasoning = f & RATE_REASONING_PRESENT != 0;
        let is_reasoning = f & RATE_REASONING_TRUE != 0;
        let has_tools = f & RATE_TOOLS_PRESENT != 0;
        let is_tools = f & RATE_TOOLS_TRUE != 0;
        if (f & !VALID_RATE_FLAGS != 0)
            || (is_reasoning && !has_reasoning)
            || (is_tools && !has_tools)
        {
            return Err(());
        }
        Ok(ModelRates {
            input_per_mtok: self.read_nonneg_i64()?,
            output_per_mtok: self.read_nonneg_i64()?,
            cached_input_per_mtok: self.opt_nonneg_i64(f & RATE_CACHED_INPUT != 0)?,
            cache_write_per_mtok: self.opt_nonneg_i64(f & RATE_CACHE_WRITE != 0)?,
            cache_write_1h_per_mtok: self.opt_nonneg_i64(f & RATE_CACHE_WRITE_1H != 0)?,
            reasoning_per_mtok: self.opt_nonneg_i64(f & RATE_REASONING_PER_MTOK != 0)?,
            context_tokens: self.opt_u32(f & RATE_CONTEXT_TOKENS != 0)?,
            reasoning: has_reasoning.then_some(is_reasoning),
            supports_tools: has_tools.then_some(is_tools),
            effort_levels: self.opt_effort(f & RATE_EFFORT_LEVELS != 0)?,
            max_output_tokens: self.opt_u32(f & RATE_MAX_OUTPUT_TOKENS != 0)?,
            input_modalities: self.opt_modality(f & RATE_INPUT_MODALITIES != 0)?,
            output_modalities: self.opt_modality(f & RATE_OUTPUT_MODALITIES != 0)?,
            per_image_micros: self.opt_nonneg_i64(f & RATE_PER_IMAGE != 0)?,
            per_video_second_micros: self.opt_nonneg_i64(f & RATE_PER_VIDEO_SEC != 0)?,
            max_video_seconds: self.opt_u32(f & RATE_MAX_VIDEO_SECS != 0)?,
            per_mchar_micros: self.opt_nonneg_i64(f & RATE_PER_MCHAR != 0)?,
            image_output_per_mtok: self.opt_nonneg_i64(f & RATE_IMAGE_OUT != 0)?,
            audio_output_per_mtok: self.opt_nonneg_i64(f & RATE_AUDIO_OUT != 0)?,
            per_search_micros: self.opt_nonneg_i64(f & RATE_PER_SEARCH != 0)?,
            per_code_session_micros: self.opt_nonneg_i64(f & RATE_PER_CODE_SESSION != 0)?,
            tiers: if f & RATE_TIERS != 0 {
                Some(Box::new(self.read_tiers()?))
            } else {
                None
            },
        })
    }

    fn read_extras(&mut self) -> DecodeResult<ModelExtras> {
        let f = self.read_u8()?;
        if f & !VALID_EXTRAS_FLAGS != 0 {
            return Err(());
        }
        let voice = if f & EXTRAS_VOICE != 0 {
            Some(self.read_str()?)
        } else {
            None
        };
        let aspect_ratios = if f & EXTRAS_ASPECT_RATIOS != 0 {
            self.read_str_vec()?
        } else {
            Vec::new()
        };
        let resolutions = if f & EXTRAS_RESOLUTIONS != 0 {
            self.read_str_vec()?
        } else {
            Vec::new()
        };
        let durations_s = if f & EXTRAS_DURATIONS_S != 0 {
            let count = self.read_len(MAX_EXTRAS_VEC_LEN)?;
            let mut out = Vec::with_capacity(count.min(self.bytes.len() / 4));
            for _ in 0..count {
                out.push(self.read_u32()?);
            }
            out
        } else {
            Vec::new()
        };
        Ok(ModelExtras {
            voice,
            aspect_ratios,
            resolutions,
            durations_s,
        })
    }
}

fn decode_inner(bytes: &[u8]) -> DecodeResult<PriceCache> {
    if bytes.len() > MAX_CACHE_BYTES {
        return Err(());
    }
    let mut dec = Decoder::new(bytes);
    if dec.read_array::<4>()? != MAGIC {
        return Err(());
    }
    let format = dec.read_u32()?;
    if format != PRICE_CACHE_FORMAT {
        return Err(());
    }
    let fetched_at_ms = dec.read_i64()?;

    let rate_count = dec.read_len(MAX_RATE_ENTRIES)?;
    let mut rates = HashMap::with_capacity(rate_count.min(dec.bytes.len() / 21));
    for _ in 0..rate_count {
        let key = dec.read_nonempty_str()?;
        let val = dec.read_rates()?;
        if rates.insert(key, val).is_some() {
            return Err(());
        }
    }

    let extras_count = dec.read_len(MAX_EXTRAS_ENTRIES)?;
    let mut extras = HashMap::with_capacity(extras_count.min(dec.bytes.len() / 2));
    for _ in 0..extras_count {
        let key = dec.read_nonempty_str()?;
        let val = dec.read_extras()?;
        if extras.insert(key, val).is_some() {
            return Err(());
        }
    }

    let ns_count = dec.read_len(MAX_NAMESPACES)?;
    let mut namespaces = BTreeSet::new();
    for _ in 0..ns_count {
        if !namespaces.insert(dec.read_nonempty_str()?) {
            return Err(());
        }
    }

    rates.shrink_to_fit();
    extras.shrink_to_fit();

    dec.bytes
        .is_empty()
        .then_some(PriceCache {
            format,
            fetched_at_ms,
            rates,
            extras,
            namespaces,
        })
        .ok_or(())
}

/// Validates the fixed 16-byte header and returns `fetched_at_ms` without decoding the table.
pub(super) fn decode_price_cache_header(bytes: &[u8]) -> Option<i64> {
    if bytes.len() < CACHE_HEADER_BYTES {
        return None;
    }
    let mut dec = Decoder::new(bytes);
    let Ok(magic) = dec.read_array::<4>() else {
        return None;
    };
    if magic != MAGIC {
        return None;
    }
    let Ok(format) = dec.read_u32() else {
        return None;
    };
    if format != PRICE_CACHE_FORMAT {
        return None;
    }
    match dec.read_i64() {
        Ok(ts) => Some(ts),
        Err(()) => None,
    }
}

pub(super) fn decode_price_cache(bytes: &[u8]) -> Option<PriceCache> {
    match decode_inner(bytes) {
        Ok(cache) => Some(cache),
        Err(()) => None,
    }
}
