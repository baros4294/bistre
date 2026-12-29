//! Pure-Rust PCM sample-format descriptors, sample codec helpers, and
//! normalized RMS input level metering. Re-exports RIFF/WAVE parsing from
//! `pcm_wav` and channel remixing / resampling from `pcm_resample`.

use super::pcm_wav::{read_u16_le, read_u32_le};

pub use super::pcm_resample::{StreamingCaptureResampler, convert_pcm};
pub use super::pcm_wav::{ParsedWav, build_silent_wav, parse_wav_buffer};

/// Target microphone capture sample rate required by Bistre STT and Live Voice.
pub const CAPTURE_SAMPLE_RATE_HZ: u32 = 16_000;
/// Target microphone chunk size: 100 ms at 16 kHz, 16-bit mono signed LE PCM.
pub const CAPTURE_CHUNK_BYTES: usize = 3_200;
/// Maximum accepted WAV clip size in bytes (32 MiB).
pub const MAX_WAV_CLIP_BYTES: usize = 32 * 1024 * 1024;

const MAX_CHANNELS: u16 = 16;
pub(super) const MIN_SAMPLE_RATE_HZ: u32 = 8_000;
const MAX_SAMPLE_RATE_HZ: u32 = 384_000;

/// Supported interleaved PCM / IEEE float sample encodings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PcmSampleKind {
    U8,
    S16,
    S24,
    S32,
    F32,
}

impl PcmSampleKind {
    /// Bytes per individual channel sample.
    #[must_use]
    pub const fn bytes_per_sample(self) -> usize {
        match self {
            Self::U8 => 1,
            Self::S16 => 2,
            Self::S24 => 3,
            Self::S32 | Self::F32 => 4,
        }
    }

    /// Bits per individual channel sample.
    #[must_use]
    pub const fn bits_per_sample(self) -> u16 {
        match self {
            Self::U8 => 8,
            Self::S16 => 16,
            Self::S24 => 24,
            Self::S32 | Self::F32 => 32,
        }
    }

    /// Classifies sample encoding from float flag and bit depth.
    #[must_use]
    pub const fn from_bits(is_float: bool, bits_per_sample: u16) -> Option<Self> {
        if is_float {
            return if bits_per_sample == 32 {
                Some(Self::F32)
            } else {
                None
            };
        }
        match bits_per_sample {
            8 => Some(Self::U8),
            16 => Some(Self::S16),
            24 => Some(Self::S24),
            32 => Some(Self::S32),
            _ => None,
        }
    }
}

/// Validated interleaved PCM stream format descriptor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PcmFormat {
    pub sample_kind: PcmSampleKind,
    pub channels: u16,
    pub sample_rate: u32,
    pub block_align: u16,
}

impl PcmFormat {
    /// Constructs and validates a `PcmFormat`.
    #[must_use]
    pub const fn new(sample_kind: PcmSampleKind, channels: u16, sample_rate: u32) -> Option<Self> {
        if channels == 0
            || channels > MAX_CHANNELS
            || sample_rate < MIN_SAMPLE_RATE_HZ
            || sample_rate > MAX_SAMPLE_RATE_HZ
        {
            return None;
        }
        let bps: u16 = match sample_kind {
            PcmSampleKind::U8 => 1,
            PcmSampleKind::S16 => 2,
            PcmSampleKind::S24 => 3,
            PcmSampleKind::S32 | PcmSampleKind::F32 => 4,
        };
        let Some(block_align) = channels.checked_mul(bps) else {
            return None;
        };
        if block_align == 0 {
            return None;
        }
        Some(Self {
            sample_kind,
            channels,
            sample_rate,
            block_align,
        })
    }

    /// Target 16 kHz, 16-bit signed LE mono PCM format for dictation and live voice.
    #[must_use]
    pub const fn capture_target() -> Self {
        Self {
            sample_kind: PcmSampleKind::S16,
            channels: 1,
            sample_rate: CAPTURE_SAMPLE_RATE_HZ,
            block_align: 2,
        }
    }
}

#[inline]
pub(super) fn clamp_unit(x: f32) -> f32 {
    if x.is_nan() { 0.0 } else { x.clamp(-1.0, 1.0) }
}

#[inline]
pub(super) fn float_to_s16(sample: f32) -> i16 {
    let clamped = clamp_unit(sample);
    let scaled = if clamped >= 0.0 {
        clamped * 32_767.0
    } else {
        clamped * 32_768.0
    };
    let rounded = scaled.round();
    #[expect(
        clippy::cast_possible_truncation,
        reason = "clamped to [-32768.0, 32767.0] before casting to i16"
    )]
    {
        rounded.clamp(-32_768.0, 32_767.0) as i16
    }
}

pub(super) fn decode_sample(slice: &[u8], kind: PcmSampleKind) -> f32 {
    match kind {
        PcmSampleKind::U8 => {
            let b = slice.first().copied().unwrap_or(128);
            (f32::from(b) - 128.0) / 128.0
        }
        PcmSampleKind::S16 => {
            let s = read_u16_le(slice, 0).map_or(0_i16, |u| i16::from_le_bytes(u.to_le_bytes()));
            f32::from(s) / 32_768.0
        }
        PcmSampleKind::S24 => {
            let b0 = i32::from(slice.first().copied().unwrap_or(0));
            let b1 = i32::from(slice.get(1).copied().unwrap_or(0));
            let b2 = i32::from(slice.get(2).copied().unwrap_or(0));
            let mut v = b0 | (b1 << 8) | (b2 << 16);
            if (v & 0x0080_0000) != 0 {
                v |= !0x00FF_FFFF;
            }
            #[expect(
                clippy::cast_precision_loss,
                reason = "24-bit integer fits within f32 24-bit mantissa"
            )]
            {
                (v as f32) / 8_388_608.0
            }
        }
        PcmSampleKind::S32 => {
            let s = read_u32_le(slice, 0).map_or(0_i32, |u| i32::from_le_bytes(u.to_le_bytes()));
            #[expect(
                clippy::cast_possible_truncation,
                reason = "normalizing 32-bit PCM into [-1.0, 1.0] f32"
            )]
            {
                (f64::from(s) / 2_147_483_648.0) as f32
            }
        }
        PcmSampleKind::F32 => {
            let bits = read_u32_le(slice, 0).unwrap_or(0);
            clamp_unit(f32::from_bits(bits))
        }
    }
}

pub(super) fn encode_sample(out: &mut Vec<u8>, sample: f32, kind: PcmSampleKind) {
    let clamped = clamp_unit(sample);
    match kind {
        PcmSampleKind::U8 => {
            #[expect(
                clippy::cast_possible_truncation,
                clippy::cast_sign_loss,
                reason = "clamped to [0.0, 255.0] before casting to u8"
            )]
            let v = ((clamped * 127.0) + 128.0).round().clamp(0.0, 255.0) as u8;
            out.push(v);
        }
        PcmSampleKind::S16 => out.extend_from_slice(&float_to_s16(clamped).to_le_bytes()),
        PcmSampleKind::S24 => {
            let scaled = if clamped >= 0.0 {
                f64::from(clamped) * 8_388_607.0
            } else {
                f64::from(clamped) * 8_388_608.0
            };
            #[expect(
                clippy::cast_possible_truncation,
                reason = "clamped to 24-bit signed range"
            )]
            let v = scaled.round().clamp(-8_388_608.0, 8_388_607.0) as i32;
            let bytes = v.to_le_bytes();
            out.extend_from_slice(bytes.get(..3).unwrap_or(&[0, 0, 0]));
        }
        PcmSampleKind::S32 => {
            let scaled = if clamped >= 0.0 {
                f64::from(clamped) * 2_147_483_647.0
            } else {
                f64::from(clamped) * 2_147_483_648.0
            };
            #[expect(
                clippy::cast_possible_truncation,
                reason = "clamped to 32-bit signed range"
            )]
            let v = scaled.round().clamp(-2_147_483_648.0, 2_147_483_647.0) as i32;
            out.extend_from_slice(&v.to_le_bytes());
        }
        PcmSampleKind::F32 => out.extend_from_slice(&clamped.to_le_bytes()),
    }
}

/// Computes normalized RMS input level in `[0.0, 1.0]` for signed 16-bit LE mono PCM.
#[must_use]
pub fn compute_pcm16_rms_level(pcm16_le: &[u8]) -> f32 {
    let even_len = pcm16_le.len() & !1;
    let Some(aligned) = pcm16_le.get(..even_len) else {
        return 0.0;
    };
    let (pairs, _) = aligned.as_chunks::<2>();
    if pairs.is_empty() {
        return 0.0;
    }
    let mut sum_sq = 0.0_f64;
    for &pair in pairs {
        let norm = f64::from(i16::from_le_bytes(pair)) / 32_768.0;
        sum_sq += norm * norm;
    }
    #[expect(
        clippy::cast_precision_loss,
        clippy::cast_possible_truncation,
        reason = "normalized RMS value in [0.0, 1.0]"
    )]
    let rms = (sum_sq / (pairs.len() as f64)).sqrt() as f32;
    (rms.sqrt() * 1.45).clamp(0.0, 1.0)
}
