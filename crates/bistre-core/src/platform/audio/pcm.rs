//! Pure-Rust RIFF/WAVE parsing, sample-format conversion, channel remixing,
//! streaming capture resampling (16 kHz 16-bit signed LE mono PCM), volume/mute
//! scaling, and normalized RMS input level metering.

/// Target microphone capture sample rate required by Bistre STT and Live Voice.
pub const CAPTURE_SAMPLE_RATE_HZ: u32 = 16_000;
/// Target microphone chunk size: 100 ms at 16 kHz, 16-bit mono signed LE PCM.
pub const CAPTURE_CHUNK_BYTES: usize = 3_200;
/// Maximum accepted WAV clip size in bytes (32 MiB).
pub const MAX_WAV_CLIP_BYTES: usize = 32 * 1024 * 1024;

const WAV_TAG_PCM: u16 = 0x0001;
const WAV_TAG_IEEE_FLOAT: u16 = 0x0003;
const WAV_TAG_EXTENSIBLE: u16 = 0xFFFE;
const MAX_CHANNELS: u16 = 16;
const MIN_SAMPLE_RATE_HZ: u32 = 8_000;
const MAX_SAMPLE_RATE_HZ: u32 = 384_000;

const SUBFORMAT_PCM_GUID: [u8; 16] = [
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];
const SUBFORMAT_FLOAT_GUID: [u8; 16] = [
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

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

fn read_u16_le(bytes: &[u8], at: usize) -> Option<u16> {
    let pair = bytes.get(at..at.checked_add(2)?)?;
    match pair {
        [a, b] => Some(u16::from_le_bytes([*a, *b])),
        _ => None,
    }
}

fn read_u32_le(bytes: &[u8], at: usize) -> Option<u32> {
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

#[inline]
fn clamp_unit(x: f32) -> f32 {
    if x.is_nan() { 0.0 } else { x.clamp(-1.0, 1.0) }
}

#[inline]
fn float_to_s16(sample: f32) -> i16 {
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

fn decode_sample(slice: &[u8], kind: PcmSampleKind) -> f32 {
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

fn encode_sample(out: &mut Vec<u8>, sample: f32, kind: PcmSampleKind) {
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

fn remix_frame(src: &[f32], dst: &mut [f32]) {
    if src.len() == dst.len() {
        dst.copy_from_slice(src);
        return;
    }
    if dst.len() == 1 {
        let sum: f32 = src.iter().copied().sum();
        #[expect(clippy::cast_precision_loss, reason = "channel count is at most 16")]
        let denom = (src.len().max(1)) as f32;
        if let Some(slot) = dst.first_mut() {
            *slot = sum / denom;
        }
        return;
    }
    dst.fill(0.0);
    if src.len() == 1 {
        let mono = src.first().copied().unwrap_or(0.0);
        if let Some(l) = dst.first_mut() {
            *l = mono;
        }
        if let Some(r) = dst.get_mut(1) {
            *r = mono;
        }
        return;
    }
    let copy_len = src.len().min(dst.len());
    if let (Some(s), Some(d)) = (src.get(..copy_len), dst.get_mut(..copy_len)) {
        d.copy_from_slice(s);
    }
}

/// Converts interleaved PCM from `src_fmt` to `dst_fmt`, applying channel remixing,
/// linear resampling, and linear gain (`gain` in `0.0..=1.0`, `0.0` when muted).
#[must_use]
pub fn convert_pcm(src_fmt: PcmFormat, src_data: &[u8], dst_fmt: PcmFormat, gain: f32) -> Vec<u8> {
    let src_align = usize::from(src_fmt.block_align);
    let src_frames = src_data.len() / src_align;
    if src_frames == 0 {
        return Vec::new();
    }
    let gain = clamp_unit(gain.max(0.0));
    if src_fmt == dst_fmt && (gain - 1.0).abs() < f32::EPSILON {
        return src_data
            .get(..src_frames * src_align)
            .unwrap_or(&[])
            .to_vec();
    }

    let src_ch = usize::from(src_fmt.channels);
    let dst_ch = usize::from(dst_fmt.channels);
    let src_bps = src_fmt.sample_kind.bytes_per_sample();
    let mut remixed = vec![0.0_f32; src_frames.saturating_mul(dst_ch)];
    let mut src_frame = vec![0.0_f32; src_ch];
    let mut dst_frame = vec![0.0_f32; dst_ch];

    for frame_idx in 0..src_frames {
        let base = frame_idx.saturating_mul(src_align);
        for (c, slot) in src_frame.iter_mut().enumerate() {
            let at = base.saturating_add(c.saturating_mul(src_bps));
            let sample_slice = src_data.get(at..at.saturating_add(src_bps)).unwrap_or(&[]);
            *slot = decode_sample(sample_slice, src_fmt.sample_kind);
        }
        remix_frame(&src_frame, &mut dst_frame);
        let out_base = frame_idx.saturating_mul(dst_ch);
        if let Some(target) = remixed.get_mut(out_base..out_base.saturating_add(dst_ch)) {
            target.copy_from_slice(&dst_frame);
        }
    }

    let dst_frames = if src_fmt.sample_rate == dst_fmt.sample_rate {
        src_frames
    } else {
        let scaled = u128::try_from(src_frames).unwrap_or(0) * u128::from(dst_fmt.sample_rate)
            / u128::from(src_fmt.sample_rate);
        usize::try_from(scaled).unwrap_or(0).max(1)
    };

    let dst_align = usize::from(dst_fmt.block_align);
    let mut out = Vec::with_capacity(dst_frames.saturating_mul(dst_align));
    let ratio = f64::from(src_fmt.sample_rate) / f64::from(dst_fmt.sample_rate);

    for out_idx in 0..dst_frames {
        if src_fmt.sample_rate == dst_fmt.sample_rate {
            let base = out_idx.saturating_mul(dst_ch);
            for c in 0..dst_ch {
                let s = remixed.get(base + c).copied().unwrap_or(0.0) * gain;
                encode_sample(&mut out, s, dst_fmt.sample_kind);
            }
            continue;
        }
        #[expect(
            clippy::cast_precision_loss,
            reason = "frame index precision is sufficient for audio clips under 32 MiB"
        )]
        let pos = (out_idx as f64) * ratio;
        #[expect(
            clippy::cast_possible_truncation,
            clippy::cast_sign_loss,
            reason = "pos is non-negative and bounded by src_frames"
        )]
        let i0 = (pos.floor() as usize).min(src_frames.saturating_sub(1));
        let i1 = i0.saturating_add(1).min(src_frames.saturating_sub(1));
        #[expect(
            clippy::cast_possible_truncation,
            reason = "fractional interpolation weight in [0.0, 1.0]"
        )]
        let frac = (pos - pos.floor()) as f32;
        let b0 = i0.saturating_mul(dst_ch);
        let b1 = i1.saturating_mul(dst_ch);
        for c in 0..dst_ch {
            let s0 = remixed.get(b0 + c).copied().unwrap_or(0.0);
            let s1 = remixed.get(b1 + c).copied().unwrap_or(s0);
            let interp = (s0 + (s1 - s0) * frac) * gain;
            encode_sample(&mut out, interp, dst_fmt.sample_kind);
        }
    }
    out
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

/// Stateful resampler converting arbitrary interleaved capture packets into
/// continuous 16 kHz, 16-bit signed LE mono PCM without packet-boundary clicks.
#[derive(Debug)]
pub struct StreamingCaptureResampler {
    input_format: PcmFormat,
    step: f64,
    phase: f64,
    prev_sample: f32,
    has_prev: bool,
    mono_scratch: Vec<f32>,
}

impl StreamingCaptureResampler {
    /// Creates a new capture resampler targeting `output_rate` Hz mono PCM16.
    #[must_use]
    pub fn new(input_format: PcmFormat, output_rate: u32) -> Self {
        let out_hz = output_rate.max(MIN_SAMPLE_RATE_HZ);
        Self {
            input_format,
            step: f64::from(input_format.sample_rate) / f64::from(out_hz),
            phase: 0.0,
            prev_sample: 0.0,
            has_prev: false,
            mono_scratch: Vec::new(),
        }
    }

    /// Processes `frame_count` input frames (or silence when `silent` is true)
    /// and appends resampled 16-bit signed LE mono PCM bytes to `out_pcm`.
    pub fn process_frames(
        &mut self,
        data: &[u8],
        frame_count: usize,
        silent: bool,
        out_pcm: &mut Vec<u8>,
    ) {
        if frame_count == 0 {
            return;
        }
        self.mono_scratch.clear();
        self.mono_scratch.reserve(frame_count);
        if silent {
            self.mono_scratch.resize(frame_count, 0.0);
        } else {
            let ch = usize::from(self.input_format.channels);
            let align = usize::from(self.input_format.block_align);
            let bps = self.input_format.sample_kind.bytes_per_sample();
            #[expect(clippy::cast_precision_loss, reason = "channel count is <= 16")]
            let inv_ch = 1.0_f32 / (ch.max(1) as f32);
            for frame_idx in 0..frame_count {
                let base = frame_idx.saturating_mul(align);
                let mut sum = 0.0_f32;
                for c in 0..ch {
                    let at = base.saturating_add(c.saturating_mul(bps));
                    let sample_slice = data.get(at..at.saturating_add(bps)).unwrap_or(&[]);
                    sum += decode_sample(sample_slice, self.input_format.sample_kind);
                }
                self.mono_scratch.push(sum * inv_ch);
            }
        }

        #[expect(
            clippy::cast_precision_loss,
            reason = "packet frame count is small (< 1M)"
        )]
        let count_f = self.mono_scratch.len() as f64;
        while self.phase < count_f {
            let s = if self.phase < 0.0 {
                let next = self.mono_scratch.first().copied().unwrap_or(0.0);
                #[expect(clippy::cast_possible_truncation, reason = "frac in [0.0, 1.0]")]
                let frac = (self.phase + 1.0) as f32;
                let prev = if self.has_prev {
                    self.prev_sample
                } else {
                    next
                };
                prev + (next - prev) * frac
            } else {
                #[expect(
                    clippy::cast_possible_truncation,
                    clippy::cast_sign_loss,
                    reason = "phase is non-negative and < count_f"
                )]
                let i0 = (self.phase.floor() as usize).min(self.mono_scratch.len() - 1);
                let s0 = self.mono_scratch.get(i0).copied().unwrap_or(0.0);
                let s1 = self.mono_scratch.get(i0 + 1).copied().unwrap_or(s0);
                #[expect(clippy::cast_possible_truncation, reason = "frac in [0.0, 1.0]")]
                let frac = (self.phase - self.phase.floor()) as f32;
                s0 + (s1 - s0) * frac
            };
            out_pcm.extend_from_slice(&float_to_s16(s).to_le_bytes());
            self.phase += self.step;
        }
        self.prev_sample = self.mono_scratch.last().copied().unwrap_or(0.0);
        self.has_prev = true;
        self.phase -= count_f;
    }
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
