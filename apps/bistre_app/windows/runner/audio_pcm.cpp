#include "audio_pcm.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace bistre_audio {

namespace {

constexpr uint16_t kWaveFormatPcm = 1;
constexpr uint16_t kWaveFormatIeeeFloat = 3;
constexpr uint16_t kWaveFormatExtensible = 0xFFFE;

// KSDATAFORMAT_SUBTYPE_PCM: 00000001-0000-0010-8000-00aa00389b71
constexpr uint8_t kSubformatPcm[16] = {
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
};

// KSDATAFORMAT_SUBTYPE_IEEE_FLOAT: 00000003-0000-0010-8000-00aa00389b71
constexpr uint8_t kSubformatIeeeFloat[16] = {
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
};

constexpr uint32_t kMinSampleRate = 8000;
constexpr uint32_t kMaxSampleRate = 192000;
constexpr uint16_t kMaxChannels = 8;

uint16_t ReadU16Le(const uint8_t* p) noexcept {
  return static_cast<uint16_t>(static_cast<uint16_t>(p[0]) |
                               (static_cast<uint16_t>(p[1]) << 8U));
}

uint32_t ReadU32Le(const uint8_t* p) noexcept {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8U) |
         (static_cast<uint32_t>(p[2]) << 16U) |
         (static_cast<uint32_t>(p[3]) << 24U);
}

void WriteI16Le(uint8_t* dst, int16_t value) noexcept {
  const uint16_t u = static_cast<uint16_t>(value);
  dst[0] = static_cast<uint8_t>(u & 0xFFU);
  dst[1] = static_cast<uint8_t>((u >> 8U) & 0xFFU);
}

void WriteI32Le(uint8_t* dst, int32_t value) noexcept {
  const uint32_t u = static_cast<uint32_t>(value);
  dst[0] = static_cast<uint8_t>(u & 0xFFU);
  dst[1] = static_cast<uint8_t>((u >> 8U) & 0xFFU);
  dst[2] = static_cast<uint8_t>((u >> 16U) & 0xFFU);
  dst[3] = static_cast<uint8_t>((u >> 24U) & 0xFFU);
}

void WriteF32Le(uint8_t* dst, float value) noexcept {
  uint32_t bits = 0;
  std::memcpy(&bits, &value, sizeof(bits));
  WriteI32Le(dst, static_cast<int32_t>(bits));
}

float ClampUnit(float v) noexcept {
  if (!std::isfinite(v)) return 0.0f;
  if (v > 1.0f) return 1.0f;
  if (v < -1.0f) return -1.0f;
  return v;
}

float DecodeSampleToFloat(const uint8_t* p, const PcmFormat& fmt) noexcept {
  if (fmt.encoding == SampleEncoding::kIeeeFloat) {
    float v = 0.0f;
    std::memcpy(&v, p, sizeof(v));
    return ClampUnit(v);
  }
  switch (fmt.bits_per_sample) {
    case 8:
      return (static_cast<float>(p[0]) - 128.0f) / 128.0f;
    case 16: {
      const int16_t s = static_cast<int16_t>(ReadU16Le(p));
      return static_cast<float>(s) / 32768.0f;
    }
    case 24: {
      int32_t s = static_cast<int32_t>(static_cast<uint32_t>(p[0]) |
                                       (static_cast<uint32_t>(p[1]) << 8U) |
                                       (static_cast<uint32_t>(p[2]) << 16U));
      if ((s & 0x00800000) != 0) {
        s |= static_cast<int32_t>(0xFF000000U);
      }
      return static_cast<float>(s) / 8388608.0f;
    }
    case 32: {
      const int32_t s = static_cast<int32_t>(ReadU32Le(p));
      return static_cast<float>(static_cast<double>(s) / 2147483648.0);
    }
    default:
      return 0.0f;
  }
}

void EncodeFloatSample(uint8_t* dst, float v, const PcmFormat& fmt) noexcept {
  const float c = ClampUnit(v);
  if (fmt.encoding == SampleEncoding::kIeeeFloat) {
    WriteF32Le(dst, c);
    return;
  }
  if (fmt.bits_per_sample == 16) {
    const double scaled = std::round(static_cast<double>(c) * 32767.0);
    const int32_t clamped = static_cast<int32_t>(
        (std::max)(-32768.0, (std::min)(32767.0, scaled)));
    WriteI16Le(dst, static_cast<int16_t>(clamped));
  } else if (fmt.bits_per_sample == 32) {
    const double scaled = std::round(static_cast<double>(c) * 2147483647.0);
    const int64_t clamped = static_cast<int64_t>(
        (std::max)(-2147483648.0, (std::min)(2147483647.0, scaled)));
    WriteI32Le(dst, static_cast<int32_t>(clamped));
  }
}

void SetError(std::string* error, const char* msg) {
  if (error != nullptr) {
    *error = msg;
  }
}

}  // namespace

bool PcmFormat::IsValid() const noexcept {
  if (channels == 0 || channels > kMaxChannels) return false;
  if (sample_rate < kMinSampleRate || sample_rate > kMaxSampleRate) return false;
  if (encoding == SampleEncoding::kIeeeFloat) {
    return bits_per_sample == 32;
  }
  return bits_per_sample == 8 || bits_per_sample == 16 ||
         bits_per_sample == 24 || bits_per_sample == 32;
}

bool ParseWavBuffer(const std::vector<uint8_t>& wav,
                    ParsedWav* out,
                    std::string* error) {
  if (out == nullptr) {
    SetError(error, "null_output");
    return false;
  }
  *out = ParsedWav{};
  if (wav.size() < 12 || std::memcmp(wav.data(), "RIFF", 4) != 0 ||
      std::memcmp(wav.data() + 8, "WAVE", 4) != 0) {
    SetError(error, "invalid_riff_wave_header");
    return false;
  }

  bool found_fmt = false;
  bool found_data = false;
  PcmFormat fmt{};
  size_t data_offset = 0;
  size_t data_length = 0;

  for (size_t at = 12; at + 8 <= wav.size();) {
    const uint32_t chunk_len = ReadU32Le(wav.data() + at + 4);
    const size_t body = at + 8;
    const size_t available = wav.size() - body;
    if (chunk_len > available) {
      if (std::memcmp(wav.data() + at, "data", 4) == 0 && available > 0) {
        // Tolerate streaming WAV headers whose data chunk length is capped or 0xFFFFFFFF.
        data_offset = body;
        data_length = available;
        found_data = true;
      }
      break;
    }

    if (std::memcmp(wav.data() + at, "fmt ", 4) == 0) {
      if (chunk_len < 16) {
        SetError(error, "truncated_fmt_chunk");
        return false;
      }
      const uint16_t tag = ReadU16Le(wav.data() + body);
      fmt.channels = ReadU16Le(wav.data() + body + 2);
      fmt.sample_rate = ReadU32Le(wav.data() + body + 4);
      fmt.bits_per_sample = ReadU16Le(wav.data() + body + 14);
      if (tag == kWaveFormatPcm) {
        fmt.encoding = SampleEncoding::kPcmInt;
      } else if (tag == kWaveFormatIeeeFloat) {
        fmt.encoding = SampleEncoding::kIeeeFloat;
      } else if (tag == kWaveFormatExtensible) {
        if (chunk_len < 40) {
          SetError(error, "truncated_extensible_fmt_chunk");
          return false;
        }
        const uint8_t* subformat = wav.data() + body + 24;
        if (std::memcmp(subformat, kSubformatPcm, 16) == 0) {
          fmt.encoding = SampleEncoding::kPcmInt;
        } else if (std::memcmp(subformat, kSubformatIeeeFloat, 16) == 0) {
          fmt.encoding = SampleEncoding::kIeeeFloat;
        } else {
          SetError(error, "unsupported_extensible_subformat");
          return false;
        }
      } else {
        SetError(error, "unsupported_wav_format_tag");
        return false;
      }
      found_fmt = true;
    } else if (std::memcmp(wav.data() + at, "data", 4) == 0) {
      data_offset = body;
      data_length = chunk_len;
      found_data = true;
    }

    const size_t padded = static_cast<size_t>(chunk_len) + (chunk_len & 1U);
    if (padded > wav.size() - body) {
      break;
    }
    at = body + padded;
  }

  if (!found_fmt) {
    SetError(error, "missing_fmt_chunk");
    return false;
  }
  if (!fmt.IsValid()) {
    SetError(error, "invalid_pcm_format");
    return false;
  }
  if (!found_data || data_length == 0) {
    SetError(error, "empty_data_chunk");
    return false;
  }
  const size_t frame_bytes = fmt.FrameBytes();
  const size_t aligned_len = (data_length / frame_bytes) * frame_bytes;
  if (aligned_len == 0) {
    SetError(error, "data_shorter_than_one_frame");
    return false;
  }

  out->format = fmt;
  out->data_offset = data_offset;
  out->data_length = aligned_len;
  return true;
}

bool ConvertAudioToTargetFormat(const uint8_t* src,
                                size_t src_bytes,
                                const PcmFormat& src_fmt,
                                const PcmFormat& dst_fmt,
                                std::vector<uint8_t>* out,
                                std::string* error) {
  if (out == nullptr) {
    SetError(error, "null_output");
    return false;
  }
  out->clear();
  if (!src_fmt.IsValid() || !dst_fmt.IsValid()) {
    SetError(error, "invalid_audio_format");
    return false;
  }
  if (dst_fmt.encoding == SampleEncoding::kPcmInt &&
      dst_fmt.bits_per_sample != 16 && dst_fmt.bits_per_sample != 32) {
    SetError(error, "unsupported_target_bit_depth");
    return false;
  }
  const size_t src_frame_bytes = src_fmt.FrameBytes();
  if (src == nullptr || src_bytes < src_frame_bytes) {
    return true;
  }

  // Fast path: identical format, copy aligned frames directly.
  if (src_fmt.encoding == dst_fmt.encoding &&
      src_fmt.channels == dst_fmt.channels &&
      src_fmt.sample_rate == dst_fmt.sample_rate &&
      src_fmt.bits_per_sample == dst_fmt.bits_per_sample) {
    const size_t aligned = (src_bytes / src_frame_bytes) * src_frame_bytes;
    out->assign(src, src + aligned);
    return true;
  }

  const size_t src_frames = src_bytes / src_frame_bytes;
  const size_t src_bps = src_fmt.BytesPerSample();
  std::vector<float> src_float(src_frames * src_fmt.channels);
  for (size_t f = 0; f < src_frames; ++f) {
    const uint8_t* frame_ptr = src + f * src_frame_bytes;
    for (uint16_t ch = 0; ch < src_fmt.channels; ++ch) {
      src_float[f * src_fmt.channels + ch] =
          DecodeSampleToFloat(frame_ptr + ch * src_bps, src_fmt);
    }
  }

  // Channel remap in float domain before resampling.
  std::vector<float> remapped(src_frames * dst_fmt.channels, 0.0f);
  for (size_t f = 0; f < src_frames; ++f) {
    const float* in_f = src_float.data() + f * src_fmt.channels;
    float* out_f = remapped.data() + f * dst_fmt.channels;
    if (src_fmt.channels == dst_fmt.channels) {
      for (uint16_t ch = 0; ch < dst_fmt.channels; ++ch) {
        out_f[ch] = in_f[ch];
      }
    } else if (dst_fmt.channels == 1) {
      float sum = 0.0f;
      for (uint16_t ch = 0; ch < src_fmt.channels; ++ch) {
        sum += in_f[ch];
      }
      out_f[0] = sum / static_cast<float>(src_fmt.channels);
    } else if (src_fmt.channels == 1) {
      for (uint16_t ch = 0; ch < dst_fmt.channels; ++ch) {
        out_f[ch] = in_f[0];
      }
    } else {
      const uint16_t copy_ch = (std::min)(src_fmt.channels, dst_fmt.channels);
      for (uint16_t ch = 0; ch < copy_ch; ++ch) {
        out_f[ch] = in_f[ch];
      }
    }
  }

  // Linear resampling if sample rates differ.
  const size_t dst_frames =
      (src_fmt.sample_rate == dst_fmt.sample_rate)
          ? src_frames
          : (std::max)(
                static_cast<size_t>(1),
                static_cast<size_t>(std::llround(
                    static_cast<double>(src_frames) *
                    static_cast<double>(dst_fmt.sample_rate) /
                    static_cast<double>(src_fmt.sample_rate))));

  const size_t dst_frame_bytes = dst_fmt.FrameBytes();
  const size_t dst_bps = dst_fmt.BytesPerSample();
  out->resize(dst_frames * dst_frame_bytes);

  if (src_fmt.sample_rate == dst_fmt.sample_rate) {
    for (size_t f = 0; f < dst_frames; ++f) {
      uint8_t* dst_ptr = out->data() + f * dst_frame_bytes;
      for (uint16_t ch = 0; ch < dst_fmt.channels; ++ch) {
        EncodeFloatSample(dst_ptr + ch * dst_bps,
                          remapped[f * dst_fmt.channels + ch], dst_fmt);
      }
    }
    return true;
  }

  const double ratio = static_cast<double>(src_fmt.sample_rate) /
                       static_cast<double>(dst_fmt.sample_rate);
  for (size_t f = 0; f < dst_frames; ++f) {
    const double src_pos = static_cast<double>(f) * ratio;
    const size_t idx0 = (std::min)(
        static_cast<size_t>(src_pos), src_frames - 1);
    const size_t idx1 = (std::min)(idx0 + 1, src_frames - 1);
    const float frac = static_cast<float>(src_pos - static_cast<double>(idx0));
    uint8_t* dst_ptr = out->data() + f * dst_frame_bytes;
    for (uint16_t ch = 0; ch < dst_fmt.channels; ++ch) {
      const float s0 = remapped[idx0 * dst_fmt.channels + ch];
      const float s1 = remapped[idx1 * dst_fmt.channels + ch];
      const float sample = s0 + (s1 - s0) * frac;
      EncodeFloatSample(dst_ptr + ch * dst_bps, sample, dst_fmt);
    }
  }
  return true;
}

std::string FormatErrorCode(const char* step, uint32_t code) {
  char buf[96] = {};
  std::snprintf(buf, sizeof(buf), "%s=0x%08X",
                step != nullptr ? step : "err",
                static_cast<unsigned int>(code));
  return std::string(buf);
}

DictationStartStatus DictationStateMachine::BeginStart(
    uint32_t* out_generation) {
  if (shutdown_) {
    return DictationStartStatus::kShutdown;
  }
  if (IsBusy()) {
    return DictationStartStatus::kBusy;
  }
  uint32_t gen = ++generation_;
  if (gen == 0) {
    gen = ++generation_;
  }
  pending_generation_ = gen;
  state_ = DictationLifecycle::kPending;
  if (out_generation != nullptr) {
    *out_generation = gen;
  }
  return DictationStartStatus::kStarted;
}

bool DictationStateMachine::WorkerClaim(uint32_t* out_generation) {
  if (shutdown_ || state_ != DictationLifecycle::kPending) {
    return false;
  }
  if (pending_generation_ != generation_) {
    state_ = DictationLifecycle::kIdle;
    return false;
  }
  state_ = DictationLifecycle::kActive;
  if (out_generation != nullptr) {
    *out_generation = pending_generation_;
  }
  return true;
}

void DictationStateMachine::WorkerFinish() {
  state_ = DictationLifecycle::kIdle;
}

DictationStopResult DictationStateMachine::RequestStop() {
  DictationStopResult res{};
  if (state_ == DictationLifecycle::kPending) {
    res.was_pending = true;
    res.cancelled_generation = pending_generation_;
    ++generation_;
    state_ = DictationLifecycle::kIdle;
    return res;
  }
  if (state_ == DictationLifecycle::kActive) {
    res.was_active = true;
    res.cancelled_generation = generation_;
    ++generation_;
    state_ = DictationLifecycle::kStopping;
    return res;
  }
  ++generation_;
  return res;
}

void DictationStateMachine::Shutdown() {
  shutdown_ = true;
  ++generation_;
  if (state_ == DictationLifecycle::kPending) {
    state_ = DictationLifecycle::kIdle;
  }
}

}  // namespace bistre_audio
