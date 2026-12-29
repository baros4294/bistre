//! Channel remixing, linear PCM resampling, and stateful streaming capture
//! resampling into 16 kHz, 16-bit signed LE mono PCM.

use super::pcm::{
    MIN_SAMPLE_RATE_HZ, PcmFormat, clamp_unit, decode_sample, encode_sample, float_to_s16,
};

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
