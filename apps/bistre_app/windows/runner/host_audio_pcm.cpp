#include "host_audio_pcm.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace {

constexpr uint16_t kWavTagPcm = 0x0001;
constexpr uint16_t kWavTagIeeeFloat = 0x0003;
constexpr uint16_t kWavTagExtensible = 0xFFFE;
constexpr uint16_t kMaxChannels = 16;
constexpr uint32_t kMinSampleRateHz = 8000;
constexpr uint32_t kMaxSampleRateHz = 384000;

// KSDATAFORMAT_SUBTYPE_PCM: 00000001-0000-0010-8000-00aa00389b71
constexpr uint8_t kSubformatPcmGuid[16] = {
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
};

// KSDATAFORMAT_SUBTYPE_IEEE_FLOAT: 00000003-0000-0010-8000-00aa00389b71
constexpr uint8_t kSubformatFloatGuid[16] = {
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
};

uint16_t ReadU16Le(const uint8_t* data, size_t at) {
  return static_cast<uint16_t>(static_cast<uint16_t>(data[at]) |
                               (static_cast<uint16_t>(data[at + 1]) << 8));
}

uint32_t ReadU32Le(const uint8_t* data, size_t at) {
  return static_cast<uint32_t>(data[at]) |
         (static_cast<uint32_t>(data[at + 1]) << 8) |
         (static_cast<uint32_t>(data[at + 2]) << 16) |
         (static_cast<uint32_t>(data[at + 3]) << 24);
}

void WriteS16Le(uint8_t* dst, int16_t v) {
  const uint16_t u = static_cast<uint16_t>(v);
  dst[0] = static_cast<uint8_t>(u & 0xFFU);
  dst[1] = static_cast<uint8_t>((u >> 8) & 0xFFU);
}

void WriteS24Le(uint8_t* dst, int32_t v) {
  const uint32_t u = static_cast<uint32_t>(v);
  dst[0] = static_cast<uint8_t>(u & 0xFFU);
  dst[1] = static_cast<uint8_t>((u >> 8) & 0xFFU);
  dst[2] = static_cast<uint8_t>((u >> 16) & 0xFFU);
}

void WriteS32Le(uint8_t* dst, int32_t v) {
  const uint32_t u = static_cast<uint32_t>(v);
  dst[0] = static_cast<uint8_t>(u & 0xFFU);
  dst[1] = static_cast<uint8_t>((u >> 8) & 0xFFU);
  dst[2] = static_cast<uint8_t>((u >> 16) & 0xFFU);
  dst[3] = static_cast<uint8_t>((u >> 24) & 0xFFU);
}

float ClampUnit(float x) {
  if (!(x == x)) return 0.0f;  // NaN guard
  if (x < -1.0f) return -1.0f;
  if (x > 1.0f) return 1.0f;
  return x;
}

int16_t FloatToS16(float sample) {
  const float clamped = ClampUnit(sample);
  const float scaled = clamped >= 0.0f ? clamped * 32767.0f : clamped * 32768.0f;
  const long rounded = std::lround(scaled);
  if (rounded < -32768) return -32768;
  if (rounded > 32767) return 32767;
  return static_cast<int16_t>(rounded);
}

float DecodeSample(const uint8_t* ptr, PcmSampleKind kind) {
  switch (kind) {
    case PcmSampleKind::kU8:
      return (static_cast<float>(ptr[0]) - 128.0f) / 128.0f;
    case PcmSampleKind::kS16: {
      const int16_t s = static_cast<int16_t>(ReadU16Le(ptr, 0));
      return static_cast<float>(s) / 32768.0f;
    }
    case PcmSampleKind::kS24: {
      int32_t v = static_cast<int32_t>(ptr[0]) |
                  (static_cast<int32_t>(ptr[1]) << 8) |
                  (static_cast<int32_t>(ptr[2]) << 16);
      if ((v & 0x00800000) != 0) {
        v |= ~0x00FFFFFF;
      }
      return static_cast<float>(v) / 8388608.0f;
    }
    case PcmSampleKind::kS32: {
      const int32_t s = static_cast<int32_t>(ReadU32Le(ptr, 0));
      return static_cast<float>(static_cast<double>(s) / 2147483648.0);
    }
    case PcmSampleKind::kF32: {
      float f = 0.0f;
      std::memcpy(&f, ptr, sizeof(float));
      return ClampUnit(f);
    }
    case PcmSampleKind::kUnknown:
      return 0.0f;
  }
  return 0.0f;
}

void EncodeSample(uint8_t* dst, float sample, PcmSampleKind kind) {
  const float clamped = ClampUnit(sample);
  switch (kind) {
    case PcmSampleKind::kU8: {
      const long v = std::lround((clamped * 127.0f) + 128.0f);
      dst[0] = static_cast<uint8_t>((std::max)(0L, (std::min)(255L, v)));
      return;
    }
    case PcmSampleKind::kS16:
      WriteS16Le(dst, FloatToS16(clamped));
      return;
    case PcmSampleKind::kS24: {
      const double scaled =
          clamped >= 0.0f ? clamped * 8388607.0 : clamped * 8388608.0;
      const long long v = std::llround(scaled);
      const int32_t clamped24 = static_cast<int32_t>(
          (std::max)(-8388608LL, (std::min)(8388607LL, v)));
      WriteS24Le(dst, clamped24);
      return;
    }
    case PcmSampleKind::kS32: {
      const double scaled =
          clamped >= 0.0f ? clamped * 2147483647.0 : clamped * 2147483648.0;
      const long long v = std::llround(scaled);
      const int32_t clamped32 = static_cast<int32_t>(
          (std::max)(-2147483648LL, (std::min)(2147483647LL, v)));
      WriteS32Le(dst, clamped32);
      return;
    }
    case PcmSampleKind::kF32:
      std::memcpy(dst, &clamped, sizeof(float));
      return;
    case PcmSampleKind::kUnknown:
      return;
  }
}

PcmSampleKind ClassifySampleKind(bool is_float, uint16_t bits_per_sample) {
  if (is_float) {
    return bits_per_sample == 32 ? PcmSampleKind::kF32 : PcmSampleKind::kUnknown;
  }
  switch (bits_per_sample) {
    case 8:
      return PcmSampleKind::kU8;
    case 16:
      return PcmSampleKind::kS16;
    case 24:
      return PcmSampleKind::kS24;
    case 32:
      return PcmSampleKind::kS32;
    default:
      return PcmSampleKind::kUnknown;
  }
}

void RemixFrame(const float* src_frame,
                uint16_t src_ch,
                float* dst_frame,
                uint16_t dst_ch) {
  if (src_ch == dst_ch) {
    for (uint16_t c = 0; c < dst_ch; ++c) {
      dst_frame[c] = src_frame[c];
    }
    return;
  }
  if (dst_ch == 1) {
    float sum = 0.0f;
    for (uint16_t c = 0; c < src_ch; ++c) {
      sum += src_frame[c];
    }
    dst_frame[0] = sum / static_cast<float>(src_ch);
    return;
  }
  for (uint16_t c = 0; c < dst_ch; ++c) {
    dst_frame[c] = 0.0f;
  }
  if (src_ch == 1) {
    // Route mono cleanly to front-left and front-right (channels 0 and 1).
    dst_frame[0] = src_frame[0];
    if (dst_ch >= 2) {
      dst_frame[1] = src_frame[0];
    }
    return;
  }
  const uint16_t copy_ch = (std::min)(src_ch, dst_ch);
  for (uint16_t c = 0; c < copy_ch; ++c) {
    dst_frame[c] = src_frame[c];
  }
}

}  // namespace

bool PcmFormat::IsValid() const {
  if (sample_kind == PcmSampleKind::kUnknown || channels == 0 ||
      channels > kMaxChannels || sample_rate < kMinSampleRateHz ||
      sample_rate > kMaxSampleRateHz) {
    return false;
  }
  const uint16_t expected_bytes_per_sample = static_cast<uint16_t>(bits_per_sample / 8);
  if (expected_bytes_per_sample == 0 || (bits_per_sample % 8) != 0) {
    return false;
  }
  return block_align == static_cast<uint16_t>(channels * expected_bytes_per_sample);
}

bool SamePcmFormat(const PcmFormat& a, const PcmFormat& b) {
  return a.sample_kind == b.sample_kind && a.channels == b.channels &&
         a.sample_rate == b.sample_rate &&
         a.bits_per_sample == b.bits_per_sample &&
         a.block_align == b.block_align;
}

PcmFormat BuildTargetCapturePcmFormat() {
  PcmFormat fmt{};
  fmt.sample_kind = PcmSampleKind::kS16;
  fmt.channels = 1;
  fmt.sample_rate = 16000;
  fmt.bits_per_sample = 16;
  fmt.valid_bits_per_sample = 16;
  fmt.block_align = 2;
  fmt.channel_mask = 0x4;  // SPEAKER_FRONT_CENTER
  return fmt;
}

bool ParseWavBuffer(const uint8_t* data,
                    size_t size,
                    ParsedWavBuffer* out,
                    std::string* error_detail) {
  auto fail = [&](const char* msg) {
    if (error_detail != nullptr) *error_detail = msg;
    return false;
  };
  if (data == nullptr || out == nullptr || size < 12) {
    return fail("buffer too small");
  }
  if (std::memcmp(data, "RIFF", 4) != 0 ||
      std::memcmp(data + 8, "WAVE", 4) != 0) {
    return fail("missing RIFF/WAVE header");
  }

  PcmFormat fmt{};
  bool has_fmt = false;
  size_t data_offset = 0;
  size_t data_size = 0;

  for (size_t at = 12; at + 8 <= size;) {
    const uint32_t len = ReadU32Le(data, at + 4);
    const size_t body = at + 8;
    if (len > size - body) {
      break;
    }
    if (std::memcmp(data + at, "fmt ", 4) == 0 && len >= 16) {
      const uint16_t tag = ReadU16Le(data, body);
      const uint16_t channels = ReadU16Le(data, body + 2);
      const uint32_t sample_rate = ReadU32Le(data, body + 4);
      const uint16_t bits_per_sample = ReadU16Le(data, body + 14);
      bool is_float = false;
      bool tag_ok = false;
      uint16_t valid_bits = bits_per_sample;
      uint32_t channel_mask = 0;

      if (tag == kWavTagPcm) {
        tag_ok = true;
      } else if (tag == kWavTagIeeeFloat) {
        tag_ok = true;
        is_float = true;
      } else if (tag == kWavTagExtensible && len >= 40) {
        valid_bits = ReadU16Le(data, body + 18);
        channel_mask = ReadU32Le(data, body + 20);
        const uint8_t* subformat = data + body + 24;
        if (std::memcmp(subformat, kSubformatPcmGuid, 16) == 0) {
          tag_ok = true;
        } else if (std::memcmp(subformat, kSubformatFloatGuid, 16) == 0) {
          tag_ok = true;
          is_float = true;
        }
      }

      if (tag_ok) {
        fmt = PcmFormat{};
        fmt.sample_kind = ClassifySampleKind(is_float, bits_per_sample);
        fmt.channels = channels;
        fmt.sample_rate = sample_rate;
        fmt.bits_per_sample = bits_per_sample;
        fmt.valid_bits_per_sample = valid_bits > 0 ? valid_bits : bits_per_sample;
        fmt.block_align =
            static_cast<uint16_t>(channels * (bits_per_sample / 8));
        fmt.channel_mask = channel_mask;
        has_fmt = true;
      }
    } else if (std::memcmp(data + at, "data", 4) == 0) {
      data_offset = body;
      data_size = len;
    }
    const size_t padded = static_cast<size_t>(len) + (len & 1U);
    if (padded > size - body) {
      break;
    }
    at = body + padded;
  }

  if (!has_fmt || !fmt.IsValid()) {
    return fail("unsupported or invalid WAV fmt chunk");
  }
  if (data_size < fmt.block_align) {
    return fail("empty WAV data chunk");
  }
  data_size -= (data_size % fmt.block_align);
  if (data_size == 0) {
    return fail("zero aligned WAV frames");
  }

  out->format = fmt;
  out->data_offset = data_offset;
  out->data_size = data_size;
  return true;
}

bool ConvertPcmToFormat(const PcmFormat& src_fmt,
                        const uint8_t* src_data,
                        size_t src_bytes,
                        const PcmFormat& dst_fmt,
                        std::vector<uint8_t>* out) {
  if (out == nullptr || src_data == nullptr || !src_fmt.IsValid() ||
      !dst_fmt.IsValid()) {
    return false;
  }
  const size_t src_frames = src_bytes / src_fmt.block_align;
  if (src_frames == 0) {
    out->clear();
    return false;
  }

  // Exact identity fast path.
  if (SamePcmFormat(src_fmt, dst_fmt)) {
    const size_t copy_bytes = src_frames * src_fmt.block_align;
    out->assign(src_data, src_data + copy_bytes);
    return true;
  }

  const size_t src_sample_bytes = src_fmt.bits_per_sample / 8;
  const size_t dst_sample_bytes = dst_fmt.bits_per_sample / 8;
  const uint16_t src_ch = src_fmt.channels;
  const uint16_t dst_ch = dst_fmt.channels;

  // Decode + remix into float interleaved at source sample rate.
  std::vector<float> remixed(src_frames * dst_ch, 0.0f);
  float src_frame[kMaxChannels]{};
  for (size_t i = 0; i < src_frames; ++i) {
    const uint8_t* frame_ptr = src_data + i * src_fmt.block_align;
    for (uint16_t c = 0; c < src_ch; ++c) {
      src_frame[c] =
          DecodeSample(frame_ptr + c * src_sample_bytes, src_fmt.sample_kind);
    }
    RemixFrame(src_frame, src_ch, remixed.data() + i * dst_ch, dst_ch);
  }

  // Resample if sample rates differ.
  const size_t dst_frames =
      (src_fmt.sample_rate == dst_fmt.sample_rate)
          ? src_frames
          : (std::max)(
                size_t{1},
                static_cast<size_t>(std::llround(
                    static_cast<double>(src_frames) *
                    static_cast<double>(dst_fmt.sample_rate) /
                    static_cast<double>(src_fmt.sample_rate))));

  out->resize(dst_frames * dst_fmt.block_align);
  const double ratio = static_cast<double>(src_fmt.sample_rate) /
                       static_cast<double>(dst_fmt.sample_rate);

  for (size_t j = 0; j < dst_frames; ++j) {
    uint8_t* dst_ptr = out->data() + j * dst_fmt.block_align;
    if (src_fmt.sample_rate == dst_fmt.sample_rate) {
      const float* row = remixed.data() + j * dst_ch;
      for (uint16_t c = 0; c < dst_ch; ++c) {
        EncodeSample(dst_ptr + c * dst_sample_bytes, row[c], dst_fmt.sample_kind);
      }
      continue;
    }

    const double pos = static_cast<double>(j) * ratio;
    const size_t idx0 = (std::min)(static_cast<size_t>(pos), src_frames - 1);
    const size_t idx1 = (std::min)(idx0 + 1, src_frames - 1);
    const float frac = static_cast<float>(pos - static_cast<double>(idx0));
    const float* r0 = remixed.data() + idx0 * dst_ch;
    const float* r1 = remixed.data() + idx1 * dst_ch;
    for (uint16_t c = 0; c < dst_ch; ++c) {
      const float v = r0[c] + (r1[c] - r0[c]) * frac;
      EncodeSample(dst_ptr + c * dst_sample_bytes, v, dst_fmt.sample_kind);
    }
  }
  return true;
}

bool StreamingCaptureResampler::Reset(const PcmFormat& input_format,
                                      uint32_t output_rate) {
  if (!input_format.IsValid() || output_rate < kMinSampleRateHz ||
      output_rate > kMaxSampleRateHz) {
    return false;
  }
  input_format_ = input_format;
  output_rate_ = output_rate;
  step_ = static_cast<double>(input_format.sample_rate) /
          static_cast<double>(output_rate);
  phase_ = 0.0;
  prev_sample_ = 0.0f;
  has_prev_ = false;
  mono_scratch_.clear();
  return true;
}

void StreamingCaptureResampler::ProcessFrames(const uint8_t* data,
                                              size_t frame_count,
                                              bool silent,
                                              std::vector<uint8_t>* out_pcm) {
  if (out_pcm == nullptr || frame_count == 0 || !input_format_.IsValid()) {
    return;
  }

  // Fast path: input is already 16-bit mono PCM at target output_rate.
  if (input_format_.sample_kind == PcmSampleKind::kS16 &&
      input_format_.channels == 1 &&
      input_format_.sample_rate == output_rate_) {
    const size_t byte_count = frame_count * 2;
    if (silent || data == nullptr) {
      out_pcm->insert(out_pcm->end(), byte_count, 0);
    } else {
      out_pcm->insert(out_pcm->end(), data, data + byte_count);
    }
    return;
  }

  mono_scratch_.resize(frame_count);
  if (silent || data == nullptr) {
    std::fill(mono_scratch_.begin(), mono_scratch_.end(), 0.0f);
  } else {
    const size_t sample_bytes = input_format_.bits_per_sample / 8;
    const uint16_t ch = input_format_.channels;
    const float inv_ch = 1.0f / static_cast<float>(ch);
    for (size_t i = 0; i < frame_count; ++i) {
      const uint8_t* frame_ptr = data + i * input_format_.block_align;
      float sum = 0.0f;
      for (uint16_t c = 0; c < ch; ++c) {
        sum += DecodeSample(frame_ptr + c * sample_bytes,
                            input_format_.sample_kind);
      }
      mono_scratch_[i] = sum * inv_ch;
    }
  }

  // Linear streaming resample with exact continuous phase across packets.
  // Virtual index -1 maps to prev_sample_ (last sample of prior packet).
  const double limit = static_cast<double>(frame_count);
  const double last_index = limit - 1.0;
  while (phase_ <= last_index) {
    float out_sample = 0.0f;
    if (phase_ < 0.0) {
      const float frac = static_cast<float>(phase_ + 1.0);
      const float s0 = has_prev_ ? prev_sample_ : mono_scratch_[0];
      out_sample = s0 + (mono_scratch_[0] - s0) * frac;
    } else {
      const size_t idx0 = static_cast<size_t>(phase_);
      const float frac = static_cast<float>(phase_ - static_cast<double>(idx0));
      const float s0 = mono_scratch_[idx0];
      const float s1 = (idx0 + 1 < frame_count) ? mono_scratch_[idx0 + 1] : s0;
      out_sample = s0 + (s1 - s0) * frac;
    }
    uint8_t bytes[2];
    WriteS16Le(bytes, FloatToS16(out_sample));
    out_pcm->push_back(bytes[0]);
    out_pcm->push_back(bytes[1]);
    phase_ += step_;
  }
  phase_ -= limit;
  prev_sample_ = mono_scratch_.back();
  has_prev_ = true;
}
