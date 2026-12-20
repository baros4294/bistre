//! Pure-Rust PCM16 audio resampling, RIFF/WAVE header wrapping & parsing, MIME sample-rate
//! parsing, and audio-duration token estimators shared by Live Voice, TTS, and STT billing.

/// Default PCM sample rate when a provider MIME omits an explicit `rate=` parameter.
pub(crate) const DEFAULT_PCM_SAMPLE_RATE_HZ: u32 = 24_000;
/// Conservative audio token rate per second used when estimating or billing audio duration.
pub(crate) const AUDIO_TOKENS_PER_SECOND: u64 = 32;

/// Parsed RIFF/WAVE PCM header metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct WavInfo {
    pub sample_rate_hz: u32,
    pub channels: u16,
    pub bits_per_sample: u16,
    pub byte_rate: u32,
    pub data_bytes: u32,
    pub duration_ms: u64,
}

/// Wraps raw 16-bit signed little-endian mono PCM into a valid 44-byte RIFF/WAVE container.
pub(crate) fn wrap_pcm16_as_wav(pcm: &[u8], sample_rate_hz: u32) -> Vec<u8> {
    let data_len = u32::try_from(pcm.len()).unwrap_or(u32::MAX - 36);
    let byte_rate = sample_rate_hz.saturating_mul(2);
    let mut wav = Vec::with_capacity(44 + pcm.len());
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&data_len.saturating_add(36).to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16_u32.to_le_bytes());
    wav.extend_from_slice(&1_u16.to_le_bytes());
    wav.extend_from_slice(&1_u16.to_le_bytes());
    wav.extend_from_slice(&sample_rate_hz.to_le_bytes());
    wav.extend_from_slice(&byte_rate.to_le_bytes());
    wav.extend_from_slice(&2_u16.to_le_bytes());
    wav.extend_from_slice(&16_u16.to_le_bytes());
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_len.to_le_bytes());
    wav.extend_from_slice(pcm);
    wav
}

/// Resamples signed 16-bit little-endian mono PCM from `src_hz` to `dst_hz` using exact
/// fixed-point linear interpolation (zero floats).
pub(crate) fn resample_pcm16_mono(pcm16_le: &[u8], src_hz: u32, dst_hz: u32) -> Vec<u8> {
    let even_len = pcm16_le.len() & !1;
    let Some(aligned) = pcm16_le.get(..even_len) else {
        return Vec::new();
    };
    if src_hz == 0 || dst_hz == 0 || src_hz == dst_hz || aligned.is_empty() {
        return aligned.to_vec();
    }
    let samples: Vec<i32> = aligned
        .chunks_exact(2)
        .filter_map(|pair| match pair {
            [lo, hi] => Some(i32::from(i16::from_le_bytes([*lo, *hi]))),
            _ => None,
        })
        .collect();
    if samples.is_empty() {
        return Vec::new();
    }
    let in_count = u128::try_from(samples.len()).unwrap_or(0);
    let out_count =
        usize::try_from(in_count * u128::from(dst_hz) / u128::from(src_hz)).unwrap_or(0);
    let mut out = Vec::with_capacity(out_count.saturating_mul(2));
    let denom = i64::from(dst_hz);
    let half = denom / 2;
    for k in 0..out_count {
        let num = u128::try_from(k).unwrap_or(0) * u128::from(src_hz);
        let idx = usize::try_from(num / u128::from(dst_hz)).unwrap_or(0);
        let rem = i64::try_from(num % u128::from(dst_hz)).unwrap_or(0);
        let s0 = i64::from(samples.get(idx).copied().unwrap_or(0));
        let s1 = samples
            .get(idx.saturating_add(1))
            .copied()
            .map_or(s0, i64::from);
        let numer = s0
            .saturating_mul(denom - rem)
            .saturating_add(s1.saturating_mul(rem));
        let rounded = if numer >= 0 {
            (numer.saturating_add(half)) / denom
        } else {
            (numer.saturating_sub(half)) / denom
        };
        let clamped = rounded.clamp(i64::from(i16::MIN), i64::from(i16::MAX));
        let sample = i16::try_from(clamped).unwrap_or(0);
        out.extend_from_slice(&sample.to_le_bytes());
    }
    out
}

/// Resamples 16 kHz mono PCM16 (desktop/mobile capture rate) to 24 kHz for `OpenAI` Realtime.
pub(crate) fn resample_pcm16_16k_to_24k(pcm16_le: &[u8]) -> Vec<u8> {
    resample_pcm16_mono(pcm16_le, 16_000, 24_000)
}

/// Extracts `rate=<Hz>` from a PCM MIME string such as `audio/L16;rate=24000`, defaulting to 24 kHz.
pub(crate) fn parse_pcm_sample_rate_hz(mime: &str) -> u32 {
    for part in mime.split(';').skip(1) {
        if let Some((k, v)) = part.split_once('=')
            && k.trim().eq_ignore_ascii_case("rate")
            && let Ok(hz) = v.trim().parse::<u32>()
            && (8_000..=192_000).contains(&hz)
        {
            return hz;
        }
    }
    DEFAULT_PCM_SAMPLE_RATE_HZ
}

fn le_u16(slice: &[u8], offset: usize) -> Option<u16> {
    let pair = slice.get(offset..offset.saturating_add(2))?;
    match pair {
        [a, b] => Some(u16::from_le_bytes([*a, *b])),
        _ => None,
    }
}

fn le_u32(slice: &[u8], offset: usize) -> Option<u32> {
    let quad = slice.get(offset..offset.saturating_add(4))?;
    match quad {
        [a, b, c, d] => Some(u32::from_le_bytes([*a, *b, *c, *d])),
        _ => None,
    }
}

/// Parses a RIFF/WAVE container (`fmt ` and `data` chunks) to extract sample rate and exact duration.
pub(crate) fn parse_wav_info(bytes: &[u8]) -> Option<WavInfo> {
    if bytes.len() < 44
        || bytes.get(0..4) != Some(b"RIFF".as_slice())
        || bytes.get(8..12) != Some(b"WAVE".as_slice())
    {
        return None;
    }
    let mut offset = 12_usize;
    let mut fmt_meta: Option<(u16, u32, u32, u16)> = None;
    let mut data_bytes: Option<u32> = None;
    while offset.saturating_add(8) <= bytes.len() {
        let id = bytes.get(offset..offset.saturating_add(4))?;
        let chunk_size = le_u32(bytes, offset.saturating_add(4))?;
        let body_start = offset.saturating_add(8);
        let Ok(size_usize) = usize::try_from(chunk_size) else {
            return None;
        };
        let body_end = body_start.checked_add(size_usize)?.min(bytes.len());
        if id == b"fmt " && body_end.saturating_sub(body_start) >= 16 {
            let channels = le_u16(bytes, body_start.saturating_add(2))?;
            let sample_rate_hz = le_u32(bytes, body_start.saturating_add(4))?;
            let byte_rate = le_u32(bytes, body_start.saturating_add(8))?;
            let bits_per_sample = le_u16(bytes, body_start.saturating_add(14))?;
            fmt_meta = Some((channels, sample_rate_hz, byte_rate, bits_per_sample));
        } else if id == b"data" {
            let actual = u32::try_from(body_end.saturating_sub(body_start)).unwrap_or(chunk_size);
            data_bytes = Some(actual);
        }
        let pad = size_usize & 1;
        offset = body_start.checked_add(size_usize)?.checked_add(pad)?;
    }
    let (channels, sample_rate_hz, raw_byte_rate, bits_per_sample) = fmt_meta?;
    let data_bytes = data_bytes?;
    let byte_rate = if raw_byte_rate > 0 {
        raw_byte_rate
    } else {
        sample_rate_hz
            .saturating_mul(u32::from(channels))
            .saturating_mul(u32::from(bits_per_sample) / 8)
    };
    if sample_rate_hz == 0 || byte_rate == 0 {
        return None;
    }
    let duration_ms = u64::try_from(
        (u128::from(data_bytes).saturating_mul(1_000)).div_ceil(u128::from(byte_rate)),
    )
    .unwrap_or(u64::MAX);
    Some(WavInfo {
        sample_rate_hz,
        channels,
        bits_per_sample,
        byte_rate,
        data_bytes,
        duration_ms,
    })
}

/// Returns exact WAV duration in milliseconds when `bytes` is a RIFF/WAVE clip, else a
/// fail-closed conservative upper-bound estimate from compressed byte length.
pub(crate) fn estimate_audio_duration_ms(mime_type: &str, bytes: &[u8]) -> u64 {
    if bytes.is_empty() {
        return 0;
    }
    if let Some(info) = parse_wav_info(bytes)
        && info.duration_ms > 0
    {
        return info.duration_ms;
    }
    let bytes_per_sec: u128 = if mime_type.eq_ignore_ascii_case("audio/flac") {
        8_000
    } else {
        4_000
    };
    let len = u128::try_from(bytes.len()).unwrap_or(u128::MAX);
    let ms = len.saturating_mul(1_000).div_ceil(bytes_per_sec);
    u64::try_from(ms).unwrap_or(u64::MAX).max(1_000)
}

/// Converts an audio clip duration in milliseconds into estimated audio tokens.
pub(crate) fn audio_duration_to_tokens(duration_ms: u64) -> u64 {
    duration_ms
        .div_ceil(1_000)
        .max(1)
        .saturating_mul(AUDIO_TOKENS_PER_SECOND)
}

/// Converts raw 16-bit mono PCM byte count at `sample_rate_hz` into milliseconds.
pub(crate) fn pcm_bytes_to_duration_ms(bytes: u64, sample_rate_hz: u32) -> u64 {
    if bytes == 0 || sample_rate_hz == 0 {
        return 0;
    }
    let byte_rate = u128::from(sample_rate_hz).saturating_mul(2);
    u64::try_from((u128::from(bytes).saturating_mul(1_000)).div_ceil(byte_rate)).unwrap_or(u64::MAX)
}
