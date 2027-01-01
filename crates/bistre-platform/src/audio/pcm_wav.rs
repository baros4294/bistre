//! RIFF/WAVE header parsing and silent WAV synthesis for desktop audio playback.

use super::pcm::{CAPTURE_SAMPLE_RATE_HZ, MAX_WAV_CLIP_BYTES, PcmFormat, PcmSampleKind};

const WAV_TAG_PCM: u16 = 0x0001;
const WAV_TAG_IEEE_FLOAT: u16 = 0x0003;
const WAV_TAG_EXTENSIBLE: u16 = 0xFFFE;

const SUBFORMAT_PCM_GUID: [u8; 16] = [
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];
const SUBFORMAT_FLOAT_GUID: [u8; 16] = [
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

/// Validated RIFF/WAVE clip with its PCM format and raw sample payload slice bounds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedWav {
    pub format: PcmFormat,
    pub data_offset: usize,
    pub data_size: usize,
}

impl ParsedWav {
    /// Returns the raw interleaved sample payload slice from `source`.
    #[must_use]
    pub fn data_slice<'a>(&self, source: &'a [u8]) -> &'a [u8] {
        let end = self.data_offset.saturating_add(self.data_size);
        source.get(self.data_offset..end).unwrap_or(&[])
    }
}

pub(super) fn read_u16_le(bytes: &[u8], at: usize) -> Option<u16> {
    let pair = bytes.get(at..at.checked_add(2)?)?;
    match pair {
        [a, b] => Some(u16::from_le_bytes([*a, *b])),
        _ => None,
    }
}

pub(super) fn read_u32_le(bytes: &[u8], at: usize) -> Option<u32> {
    let quad = bytes.get(at..at.checked_add(4)?)?;
    match quad {
        [a, b, c, d] => Some(u32::from_le_bytes([*a, *b, *c, *d])),
        _ => None,
    }
}

fn parse_fmt_chunk(body: &[u8]) -> Result<PcmFormat, &'static str> {
    if body.len() < 16 {
        return Err("fmt chunk is truncated");
    }
    let tag = read_u16_le(body, 0).ok_or("fmt tag missing")?;
    let channels = read_u16_le(body, 2).ok_or("fmt channels missing")?;
    let sample_rate = read_u32_le(body, 4).ok_or("fmt sample rate missing")?;
    let block_align = read_u16_le(body, 12).ok_or("fmt block align missing")?;
    let bits_per_sample = read_u16_le(body, 14).ok_or("fmt bits per sample missing")?;

    let is_float = match tag {
        WAV_TAG_PCM => false,
        WAV_TAG_IEEE_FLOAT => true,
        WAV_TAG_EXTENSIBLE => {
            if body.len() < 40 {
                return Err("extensible fmt chunk is truncated");
            }
            let subformat = body.get(24..40).ok_or("extensible subformat missing")?;
            if subformat == SUBFORMAT_PCM_GUID {
                false
            } else if subformat == SUBFORMAT_FLOAT_GUID {
                true
            } else {
                return Err("unsupported WAVE_FORMAT_EXTENSIBLE subformat");
            }
        }
        _ => return Err("unsupported WAV format tag"),
    };

    let sample_kind =
        PcmSampleKind::from_bits(is_float, bits_per_sample).ok_or("unsupported WAV bit depth")?;
    let fmt = PcmFormat::new(sample_kind, channels, sample_rate)
        .ok_or("invalid WAV channel count or sample rate")?;
    if block_align != fmt.block_align {
        return Err("mismatched WAV block align");
    }
    Ok(fmt)
}

/// Parses a RIFF/WAVE buffer (PCM 8/16/24/32-bit, IEEE float 32-bit, or extensible).
pub fn parse_wav_buffer(bytes: &[u8]) -> Result<ParsedWav, &'static str> {
    if bytes.len() < 44 {
        return Err("WAV buffer is smaller than 44 bytes");
    }
    if bytes.len() > MAX_WAV_CLIP_BYTES {
        return Err("WAV buffer exceeds 32 MiB limit");
    }
    if bytes.get(0..4) != Some(b"RIFF".as_slice()) || bytes.get(8..12) != Some(b"WAVE".as_slice()) {
        return Err("missing RIFF/WAVE header");
    }

    let mut offset = 12_usize;
    let mut parsed_fmt: Option<PcmFormat> = None;
    let mut parsed_data: Option<(usize, usize)> = None;

    while let Some(header_end) = offset.checked_add(8) {
        if header_end > bytes.len() {
            break;
        }
        let id = bytes.get(offset..offset + 4).ok_or("chunk id missing")?;
        let raw_size = read_u32_le(bytes, offset + 4).ok_or("chunk size missing")?;
        let chunk_size = usize::try_from(raw_size).map_err(|_| "chunk size overflow")?;
        let body_end = header_end
            .checked_add(chunk_size)
            .ok_or("chunk bounds overflow")?
            .min(bytes.len());
        let actual_size = body_end.saturating_sub(header_end);

        if id == b"fmt " {
            let body = bytes.get(header_end..body_end).ok_or("fmt body missing")?;
            parsed_fmt = Some(parse_fmt_chunk(body)?);
        } else if id == b"data" && parsed_data.is_none() {
            parsed_data = Some((header_end, actual_size));
        }

        let pad = chunk_size & 1;
        offset = match header_end
            .checked_add(chunk_size)
            .and_then(|n| n.checked_add(pad))
        {
            Some(next) if next > offset => next,
            _ => break,
        };
    }

    let format = parsed_fmt.ok_or("missing fmt chunk")?;
    let (data_offset, raw_data_size) = parsed_data.ok_or("missing data chunk")?;
    let align = usize::from(format.block_align);
    let data_size = raw_data_size - (raw_data_size % align);
    if data_size == 0 {
        return Err("WAV data chunk is empty");
    }
    Ok(ParsedWav {
        format,
        data_offset,
        data_size,
    })
}

/// Builds a minimal valid 16 kHz mono 16-bit PCM WAV buffer of `duration_ms` silence.
#[must_use]
pub fn build_silent_wav(duration_ms: u32) -> Vec<u8> {
    let frames =
        (CAPTURE_SAMPLE_RATE_HZ as usize).saturating_mul(duration_ms.max(1) as usize) / 1_000;
    let data_len = frames.max(1).saturating_mul(2);
    let data_u32 = u32::try_from(data_len).unwrap_or(u32::MAX - 36);
    let mut wav = Vec::with_capacity(44 + data_len);
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&data_u32.saturating_add(36).to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16_u32.to_le_bytes());
    wav.extend_from_slice(&WAV_TAG_PCM.to_le_bytes());
    wav.extend_from_slice(&1_u16.to_le_bytes());
    wav.extend_from_slice(&CAPTURE_SAMPLE_RATE_HZ.to_le_bytes());
    wav.extend_from_slice(&CAPTURE_SAMPLE_RATE_HZ.saturating_mul(2).to_le_bytes());
    wav.extend_from_slice(&2_u16.to_le_bytes());
    wav.extend_from_slice(&16_u16.to_le_bytes());
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_u32.to_le_bytes());
    wav.resize(44 + data_len, 0);
    wav
}
