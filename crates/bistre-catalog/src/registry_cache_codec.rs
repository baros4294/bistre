//! Zero-DOM, zero-`serde_derive` compact binary codec for the on-disk [`PriceCache`].
//!
//! Format layout (little-endian primitives, canonical LEB128 `u32` lengths/counts):
//! - Header: `b"BPRC"` (4 B) | `format: u32` (4 B) | `fetched_at_ms: i64` (8 B)
//! - `rates`: count + `(key: str, ModelRates)` pairs
//! - `extras`: count + `(key: str, ModelExtras)` pairs
//! - `namespaces`: count + `str` items

use std::collections::{BTreeSet, HashMap};
use std::io;

#[cfg(test)]
use super::registry::PriceCache;
use super::registry::{ModalitySet, ModelExtras, ModelRates, RateTable, TierRates};
pub(super) use super::registry_cache_decode::{decode_price_cache, decode_price_cache_header};
use crate::effort_levels::EffortSet;

pub(super) const MAGIC: [u8; 4] = *b"BPRC";
pub(super) const CACHE_HEADER_BYTES: usize = 16;
pub(super) const MAX_CACHE_BYTES: usize = 4 * 1024 * 1024;
pub(super) const MAX_RATE_ENTRIES: usize = 65_536;
pub(super) const MAX_EXTRAS_ENTRIES: usize = 32_768;
pub(super) const MAX_NAMESPACES: usize = 4_096;
pub(super) const MAX_STRING_LEN: usize = 4_096;
pub(super) const MAX_EXTRAS_VEC_LEN: usize = 1_024;

pub(super) const VALID_MODALITY_BITS: u8 = 0x3F;
pub(super) const VALID_EFFORT_BITS: u8 = 0x7F;

pub(super) const RATE_CACHED_INPUT: u32 = 1 << 0;
pub(super) const RATE_CACHE_WRITE: u32 = 1 << 1;
pub(super) const RATE_CACHE_WRITE_1H: u32 = 1 << 2;
pub(super) const RATE_REASONING_PER_MTOK: u32 = 1 << 3;
pub(super) const RATE_CONTEXT_TOKENS: u32 = 1 << 4;
pub(super) const RATE_REASONING_PRESENT: u32 = 1 << 5;
pub(super) const RATE_REASONING_TRUE: u32 = 1 << 6;
pub(super) const RATE_EFFORT_LEVELS: u32 = 1 << 7;
pub(super) const RATE_MAX_OUTPUT_TOKENS: u32 = 1 << 8;
pub(super) const RATE_INPUT_MODALITIES: u32 = 1 << 9;
pub(super) const RATE_OUTPUT_MODALITIES: u32 = 1 << 10;
pub(super) const RATE_PER_IMAGE: u32 = 1 << 11;
pub(super) const RATE_PER_VIDEO_SEC: u32 = 1 << 12;
pub(super) const RATE_MAX_VIDEO_SECS: u32 = 1 << 13;
pub(super) const RATE_PER_MCHAR: u32 = 1 << 14;
pub(super) const RATE_IMAGE_OUT: u32 = 1 << 15;
pub(super) const RATE_AUDIO_OUT: u32 = 1 << 16;
pub(super) const RATE_PER_SEARCH: u32 = 1 << 17;
pub(super) const RATE_PER_CODE_SESSION: u32 = 1 << 18;
pub(super) const RATE_TIERS: u32 = 1 << 19;
pub(super) const RATE_TOOLS_PRESENT: u32 = 1 << 20;
pub(super) const RATE_TOOLS_TRUE: u32 = 1 << 21;
pub(super) const VALID_RATE_FLAGS: u32 = (1 << 22) - 1;

pub(super) const TIER_PRIORITY_IN: u16 = 1 << 0;
pub(super) const TIER_PRIORITY_OUT: u16 = 1 << 1;
pub(super) const TIER_FLEX_IN: u16 = 1 << 2;
pub(super) const TIER_FLEX_OUT: u16 = 1 << 3;
pub(super) const TIER_FAST_SPEED_BPS: u16 = 1 << 4;
pub(super) const TIER_LONG_CTX_THRESHOLD: u16 = 1 << 5;
pub(super) const TIER_LONG_CTX_IN: u16 = 1 << 6;
pub(super) const TIER_LONG_CTX_OUT: u16 = 1 << 7;
pub(super) const TIER_LONG_CTX_CACHED_IN: u16 = 1 << 8;
pub(super) const TIER_LONG_CTX_CACHE_WRITE: u16 = 1 << 9;
pub(super) const VALID_TIER_FLAGS: u16 = (1 << 10) - 1;

pub(super) const EXTRAS_VOICE: u8 = 1 << 0;
pub(super) const EXTRAS_ASPECT_RATIOS: u8 = 1 << 1;
pub(super) const EXTRAS_RESOLUTIONS: u8 = 1 << 2;
pub(super) const EXTRAS_DURATIONS_S: u8 = 1 << 3;
pub(super) const VALID_EXTRAS_FLAGS: u8 = (1 << 4) - 1;

fn invalid_input(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, msg)
}

struct Encoder {
    buf: Vec<u8>,
}

impl Encoder {
    fn with_capacity(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
        }
    }

    fn push_le<const N: usize>(&mut self, bytes: [u8; N]) {
        self.buf.extend_from_slice(&bytes);
    }

    fn patch<const N: usize>(&mut self, pos: usize, bytes: [u8; N]) {
        if let Some(slot) = self.buf.get_mut(pos..pos + N) {
            slot.copy_from_slice(&bytes);
        }
    }

    fn write_var_u32(&mut self, mut value: u32) {
        loop {
            let [mut byte, _, _, _] = (value & 0x7F).to_le_bytes();
            value >>= 7;
            if value != 0 {
                byte |= 0x80;
            }
            self.buf.push(byte);
            if value == 0 {
                break;
            }
        }
    }

    fn write_len(&mut self, len: usize, max: usize) -> io::Result<()> {
        if len > max {
            return Err(invalid_input("price cache collection exceeds limit"));
        }
        let Ok(n) = u32::try_from(len) else {
            return Err(invalid_input("price cache length overflows u32"));
        };
        self.write_var_u32(n);
        Ok(())
    }

    fn write_str(&mut self, text: &str) -> io::Result<()> {
        self.write_len(text.len(), MAX_STRING_LEN)?;
        self.buf.extend_from_slice(text.as_bytes());
        Ok(())
    }

    fn write_str_slice(&mut self, items: &[String]) -> io::Result<()> {
        self.write_len(items.len(), MAX_EXTRAS_VEC_LEN)?;
        for item in items {
            self.write_str(item)?;
        }
        Ok(())
    }

    fn f16_i64(&mut self, f: &mut u16, bit: u16, v: Option<i64>) {
        if let Some(val) = v {
            *f |= bit;
            self.push_le(val.to_le_bytes());
        }
    }

    fn f32_i64(&mut self, f: &mut u32, bit: u32, v: Option<i64>) {
        if let Some(val) = v {
            *f |= bit;
            self.push_le(val.to_le_bytes());
        }
    }

    fn f32_u32(&mut self, f: &mut u32, bit: u32, v: Option<u32>) {
        if let Some(val) = v {
            *f |= bit;
            self.push_le(val.to_le_bytes());
        }
    }

    fn f32_u8(&mut self, f: &mut u32, bit: u32, v: Option<u8>) {
        if let Some(val) = v {
            *f |= bit;
            self.buf.push(val);
        }
    }

    fn write_tiers(&mut self, t: &TierRates) {
        let pos = self.buf.len();
        self.push_le(0u16.to_le_bytes());
        let mut f = 0u16;
        self.f16_i64(&mut f, TIER_PRIORITY_IN, t.priority_input_per_mtok);
        self.f16_i64(&mut f, TIER_PRIORITY_OUT, t.priority_output_per_mtok);
        self.f16_i64(&mut f, TIER_FLEX_IN, t.flex_input_per_mtok);
        self.f16_i64(&mut f, TIER_FLEX_OUT, t.flex_output_per_mtok);
        if let Some(v) = t.fast_speed_bps {
            f |= TIER_FAST_SPEED_BPS;
            self.push_le(v.to_le_bytes());
        }
        if let Some(v) = t.long_context_threshold_tokens {
            f |= TIER_LONG_CTX_THRESHOLD;
            self.push_le(v.to_le_bytes());
        }
        self.f16_i64(&mut f, TIER_LONG_CTX_IN, t.long_context_input_per_mtok);
        self.f16_i64(&mut f, TIER_LONG_CTX_OUT, t.long_context_output_per_mtok);
        self.f16_i64(
            &mut f,
            TIER_LONG_CTX_CACHED_IN,
            t.long_context_cached_input_per_mtok,
        );
        self.f16_i64(
            &mut f,
            TIER_LONG_CTX_CACHE_WRITE,
            t.long_context_cache_write_per_mtok,
        );
        self.patch(pos, f.to_le_bytes());
    }

    fn write_rates(&mut self, r: &ModelRates) {
        let pos = self.buf.len();
        self.push_le(0u32.to_le_bytes());
        let mut f = match r.reasoning {
            Some(true) => RATE_REASONING_PRESENT | RATE_REASONING_TRUE,
            Some(false) => RATE_REASONING_PRESENT,
            None => 0,
        };
        f |= match r.supports_tools {
            Some(true) => RATE_TOOLS_PRESENT | RATE_TOOLS_TRUE,
            Some(false) => RATE_TOOLS_PRESENT,
            None => 0,
        };
        self.push_le(r.input_per_mtok.to_le_bytes());
        self.push_le(r.output_per_mtok.to_le_bytes());
        self.f32_i64(&mut f, RATE_CACHED_INPUT, r.cached_input_per_mtok);
        self.f32_i64(&mut f, RATE_CACHE_WRITE, r.cache_write_per_mtok);
        self.f32_i64(&mut f, RATE_CACHE_WRITE_1H, r.cache_write_1h_per_mtok);
        self.f32_i64(&mut f, RATE_REASONING_PER_MTOK, r.reasoning_per_mtok);
        self.f32_u32(&mut f, RATE_CONTEXT_TOKENS, r.context_tokens);
        self.f32_u8(
            &mut f,
            RATE_EFFORT_LEVELS,
            r.effort_levels.map(EffortSet::bits),
        );
        self.f32_u32(&mut f, RATE_MAX_OUTPUT_TOKENS, r.max_output_tokens);
        self.f32_u8(
            &mut f,
            RATE_INPUT_MODALITIES,
            r.input_modalities.map(ModalitySet::bits),
        );
        self.f32_u8(
            &mut f,
            RATE_OUTPUT_MODALITIES,
            r.output_modalities.map(ModalitySet::bits),
        );
        self.f32_i64(&mut f, RATE_PER_IMAGE, r.per_image_micros);
        self.f32_i64(&mut f, RATE_PER_VIDEO_SEC, r.per_video_second_micros);
        self.f32_u32(&mut f, RATE_MAX_VIDEO_SECS, r.max_video_seconds);
        self.f32_i64(&mut f, RATE_PER_MCHAR, r.per_mchar_micros);
        self.f32_i64(&mut f, RATE_IMAGE_OUT, r.image_output_per_mtok);
        self.f32_i64(&mut f, RATE_AUDIO_OUT, r.audio_output_per_mtok);
        self.f32_i64(&mut f, RATE_PER_SEARCH, r.per_search_micros);
        self.f32_i64(&mut f, RATE_PER_CODE_SESSION, r.per_code_session_micros);
        if let Some(tiers) = &r.tiers {
            f |= RATE_TIERS;
            self.write_tiers(tiers);
        }
        self.patch(pos, f.to_le_bytes());
    }

    fn write_extras(&mut self, e: &ModelExtras) -> io::Result<()> {
        let pos = self.buf.len();
        self.buf.push(0);
        let mut f = 0u8;
        if let Some(voice) = &e.voice {
            f |= EXTRAS_VOICE;
            self.write_str(voice)?;
        }
        if !e.aspect_ratios.is_empty() {
            f |= EXTRAS_ASPECT_RATIOS;
            self.write_str_slice(&e.aspect_ratios)?;
        }
        if !e.resolutions.is_empty() {
            f |= EXTRAS_RESOLUTIONS;
            self.write_str_slice(&e.resolutions)?;
        }
        if !e.durations_s.is_empty() {
            f |= EXTRAS_DURATIONS_S;
            self.write_len(e.durations_s.len(), MAX_EXTRAS_VEC_LEN)?;
            for &d in &e.durations_s {
                self.push_le(d.to_le_bytes());
            }
        }
        self.patch(pos, [f]);
        Ok(())
    }
    fn ensure_within_limit(&self) -> io::Result<()> {
        if self.buf.len() > MAX_CACHE_BYTES {
            return Err(invalid_input("encoded price cache exceeds size limit"));
        }
        Ok(())
    }
}

fn encode_parts(
    format: u32,
    fetched_at_ms: i64,
    rates: &HashMap<String, ModelRates>,
    extras: &HashMap<String, ModelExtras>,
    namespaces: &BTreeSet<String>,
) -> io::Result<Vec<u8>> {
    let est = 32 + rates.len().saturating_mul(64) + extras.len().saturating_mul(32);
    let mut enc = Encoder::with_capacity(est.min(MAX_CACHE_BYTES));
    enc.push_le(MAGIC);
    enc.push_le(format.to_le_bytes());
    enc.push_le(fetched_at_ms.to_le_bytes());

    enc.write_len(rates.len(), MAX_RATE_ENTRIES)?;
    for (key, rate) in rates {
        enc.write_str(key)?;
        enc.write_rates(rate);
        enc.ensure_within_limit()?;
    }

    enc.write_len(extras.len(), MAX_EXTRAS_ENTRIES)?;
    for (key, extra) in extras {
        enc.write_str(key)?;
        enc.write_extras(extra)?;
        enc.ensure_within_limit()?;
    }

    enc.write_len(namespaces.len(), MAX_NAMESPACES)?;
    for ns in namespaces {
        enc.write_str(ns)?;
        enc.ensure_within_limit()?;
    }

    enc.ensure_within_limit()?;
    Ok(enc.buf)
}

pub(super) fn encode_rate_table(
    format: u32,
    fetched_at_ms: i64,
    table: &RateTable,
) -> io::Result<Vec<u8>> {
    encode_parts(
        format,
        fetched_at_ms,
        &table.rates,
        &table.extras,
        &table.namespaces,
    )
}

#[cfg(test)]
pub(super) fn encode_price_cache(cache: &PriceCache) -> io::Result<Vec<u8>> {
    encode_parts(
        cache.format,
        cache.fetched_at_ms,
        &cache.rates,
        &cache.extras,
        &cache.namespaces,
    )
}

#[cfg(test)]
#[path = "registry_cache_codec_tests.rs"]
mod tests;
