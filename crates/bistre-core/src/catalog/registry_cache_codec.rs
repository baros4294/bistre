//! Zero-DOM, zero-`serde_derive` compact binary codec for the on-disk [`PriceCache`].
//!
//! Format layout (little-endian primitives, canonical LEB128 `u32` lengths/counts):
//! - Header: `b"BPRC"` (4 B) | `format: u32` (4 B) | `fetched_at_ms: i64` (8 B)
//! - `rates`: count + `(key: str, ModelRates)` pairs
//! - `extras`: count + `(key: str, ModelExtras)` pairs
//! - `namespaces`: count + `str` items

use std::collections::{BTreeSet, HashMap};
use std::io;

use super::registry::{
    ModalitySet, ModelExtras, ModelRates, PRICE_CACHE_FORMAT, PriceCache, TierRates,
};
use crate::effort_levels::EffortSet;

type DecodeResult<T> = Result<T, ()>;

const MAGIC: [u8; 4] = *b"BPRC";
const MAX_CACHE_BYTES: usize = 16 * 1024 * 1024;
const MAX_RATE_ENTRIES: usize = 65_536;
const MAX_EXTRAS_ENTRIES: usize = 32_768;
const MAX_NAMESPACES: usize = 4_096;
const MAX_STRING_LEN: usize = 4_096;
const MAX_EXTRAS_VEC_LEN: usize = 1_024;

const VALID_MODALITY_BITS: u8 = 0x3F;
const VALID_EFFORT_BITS: u8 = 0x7F;

const RATE_CACHED_INPUT: u32 = 1 << 0;
const RATE_CACHE_WRITE: u32 = 1 << 1;
const RATE_CACHE_WRITE_1H: u32 = 1 << 2;
const RATE_REASONING_PER_MTOK: u32 = 1 << 3;
const RATE_CONTEXT_TOKENS: u32 = 1 << 4;
const RATE_REASONING_PRESENT: u32 = 1 << 5;
const RATE_REASONING_TRUE: u32 = 1 << 6;
const RATE_EFFORT_LEVELS: u32 = 1 << 7;
const RATE_MAX_OUTPUT_TOKENS: u32 = 1 << 8;
const RATE_INPUT_MODALITIES: u32 = 1 << 9;
const RATE_OUTPUT_MODALITIES: u32 = 1 << 10;
const RATE_PER_IMAGE: u32 = 1 << 11;
const RATE_PER_VIDEO_SEC: u32 = 1 << 12;
const RATE_MAX_VIDEO_SECS: u32 = 1 << 13;
const RATE_PER_MCHAR: u32 = 1 << 14;
const RATE_IMAGE_OUT: u32 = 1 << 15;
const RATE_AUDIO_OUT: u32 = 1 << 16;
const RATE_PER_SEARCH: u32 = 1 << 17;
const RATE_PER_CODE_SESSION: u32 = 1 << 18;
const RATE_TIERS: u32 = 1 << 19;
const RATE_TOOLS_PRESENT: u32 = 1 << 20;
const RATE_TOOLS_TRUE: u32 = 1 << 21;
const VALID_RATE_FLAGS: u32 = (1 << 22) - 1;

const TIER_PRIORITY_IN: u16 = 1 << 0;
const TIER_PRIORITY_OUT: u16 = 1 << 1;
const TIER_FLEX_IN: u16 = 1 << 2;
const TIER_FLEX_OUT: u16 = 1 << 3;
const TIER_FAST_SPEED_BPS: u16 = 1 << 4;
const TIER_LONG_CTX_THRESHOLD: u16 = 1 << 5;
const TIER_LONG_CTX_IN: u16 = 1 << 6;
const TIER_LONG_CTX_OUT: u16 = 1 << 7;
const TIER_LONG_CTX_CACHED_IN: u16 = 1 << 8;
const TIER_LONG_CTX_CACHE_WRITE: u16 = 1 << 9;
const VALID_TIER_FLAGS: u16 = (1 << 10) - 1;

const EXTRAS_VOICE: u8 = 1 << 0;
const EXTRAS_ASPECT_RATIOS: u8 = 1 << 1;
const EXTRAS_RESOLUTIONS: u8 = 1 << 2;
const EXTRAS_DURATIONS_S: u8 = 1 << 3;
const VALID_EXTRAS_FLAGS: u8 = (1 << 4) - 1;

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
}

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

    fn opt_i64(&mut self, on: bool) -> DecodeResult<Option<i64>> {
        if on {
            Ok(Some(self.read_i64()?))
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
            priority_input_per_mtok: self.opt_i64(f & TIER_PRIORITY_IN != 0)?,
            priority_output_per_mtok: self.opt_i64(f & TIER_PRIORITY_OUT != 0)?,
            flex_input_per_mtok: self.opt_i64(f & TIER_FLEX_IN != 0)?,
            flex_output_per_mtok: self.opt_i64(f & TIER_FLEX_OUT != 0)?,
            fast_speed_bps: self.opt_u32(f & TIER_FAST_SPEED_BPS != 0)?,
            long_context_threshold_tokens: self.opt_u64(f & TIER_LONG_CTX_THRESHOLD != 0)?,
            long_context_input_per_mtok: self.opt_i64(f & TIER_LONG_CTX_IN != 0)?,
            long_context_output_per_mtok: self.opt_i64(f & TIER_LONG_CTX_OUT != 0)?,
            long_context_cached_input_per_mtok: self.opt_i64(f & TIER_LONG_CTX_CACHED_IN != 0)?,
            long_context_cache_write_per_mtok: self.opt_i64(f & TIER_LONG_CTX_CACHE_WRITE != 0)?,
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
            input_per_mtok: self.read_i64()?,
            output_per_mtok: self.read_i64()?,
            cached_input_per_mtok: self.opt_i64(f & RATE_CACHED_INPUT != 0)?,
            cache_write_per_mtok: self.opt_i64(f & RATE_CACHE_WRITE != 0)?,
            cache_write_1h_per_mtok: self.opt_i64(f & RATE_CACHE_WRITE_1H != 0)?,
            reasoning_per_mtok: self.opt_i64(f & RATE_REASONING_PER_MTOK != 0)?,
            context_tokens: self.opt_u32(f & RATE_CONTEXT_TOKENS != 0)?,
            reasoning: has_reasoning.then_some(is_reasoning),
            supports_tools: has_tools.then_some(is_tools),
            effort_levels: self.opt_effort(f & RATE_EFFORT_LEVELS != 0)?,
            max_output_tokens: self.opt_u32(f & RATE_MAX_OUTPUT_TOKENS != 0)?,
            input_modalities: self.opt_modality(f & RATE_INPUT_MODALITIES != 0)?,
            output_modalities: self.opt_modality(f & RATE_OUTPUT_MODALITIES != 0)?,
            per_image_micros: self.opt_i64(f & RATE_PER_IMAGE != 0)?,
            per_video_second_micros: self.opt_i64(f & RATE_PER_VIDEO_SEC != 0)?,
            max_video_seconds: self.opt_u32(f & RATE_MAX_VIDEO_SECS != 0)?,
            per_mchar_micros: self.opt_i64(f & RATE_PER_MCHAR != 0)?,
            image_output_per_mtok: self.opt_i64(f & RATE_IMAGE_OUT != 0)?,
            audio_output_per_mtok: self.opt_i64(f & RATE_AUDIO_OUT != 0)?,
            per_search_micros: self.opt_i64(f & RATE_PER_SEARCH != 0)?,
            per_code_session_micros: self.opt_i64(f & RATE_PER_CODE_SESSION != 0)?,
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

pub(super) fn encode_price_cache(cache: &PriceCache) -> io::Result<Vec<u8>> {
    let est = 32 + cache.rates.len().saturating_mul(64) + cache.extras.len().saturating_mul(32);
    let mut enc = Encoder::with_capacity(est.min(MAX_CACHE_BYTES));
    enc.push_le(MAGIC);
    enc.push_le(cache.format.to_le_bytes());
    enc.push_le(cache.fetched_at_ms.to_le_bytes());

    enc.write_len(cache.rates.len(), MAX_RATE_ENTRIES)?;
    for (key, rates) in &cache.rates {
        enc.write_str(key)?;
        enc.write_rates(rates);
    }

    enc.write_len(cache.extras.len(), MAX_EXTRAS_ENTRIES)?;
    for (key, extras) in &cache.extras {
        enc.write_str(key)?;
        enc.write_extras(extras)?;
    }

    enc.write_len(cache.namespaces.len(), MAX_NAMESPACES)?;
    for ns in &cache.namespaces {
        enc.write_str(ns)?;
    }

    if enc.buf.len() > MAX_CACHE_BYTES {
        return Err(invalid_input("encoded price cache exceeds size limit"));
    }
    Ok(enc.buf)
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
        let key = dec.read_str()?;
        let val = dec.read_rates()?;
        rates.insert(key, val);
    }

    let extras_count = dec.read_len(MAX_EXTRAS_ENTRIES)?;
    let mut extras = HashMap::with_capacity(extras_count.min(dec.bytes.len() / 2));
    for _ in 0..extras_count {
        let key = dec.read_str()?;
        let val = dec.read_extras()?;
        extras.insert(key, val);
    }

    let ns_count = dec.read_len(MAX_NAMESPACES)?;
    let mut namespaces = BTreeSet::new();
    for _ in 0..ns_count {
        namespaces.insert(dec.read_str()?);
    }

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

pub(super) fn decode_price_cache(bytes: &[u8]) -> Option<PriceCache> {
    match decode_inner(bytes) {
        Ok(cache) => Some(cache),
        Err(()) => None,
    }
}

#[cfg(test)]
#[path = "registry_cache_codec_tests.rs"]
mod tests;
