#ifndef RUNNER_HOST_AUDIO_PCM_H_
#define RUNNER_HOST_AUDIO_PCM_H_

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

// Pure portable PCM/WAV parsing, channel remixing, sample format conversion, and
// linear resampling for Windows WASAPI shared-mode audio streams.
// Zero Win32 dependencies and zero C++ exceptions so it compiles under MSVC
// (_HAS_EXCEPTIONS=0, /W4 /WX) and portable C++17 toolchains alike.

enum class PcmSampleKind {
  kUnknown = 0,
  kU8,
  kS16,
  kS24,
  kS32,
  kF32,
};

struct PcmFormat {
  PcmSampleKind sample_kind = PcmSampleKind::kUnknown;
  uint16_t channels = 0;
  uint32_t sample_rate = 0;
  uint16_t bits_per_sample = 0;
  uint16_t valid_bits_per_sample = 0;
  uint16_t block_align = 0;
  uint32_t channel_mask = 0;

  bool IsValid() const;
};

struct ParsedWavBuffer {
  PcmFormat format{};
  size_t data_offset = 0;
  size_t data_size = 0;
};

// Returns true if two PcmFormat descriptors have identical layout and sample rate.
bool SamePcmFormat(const PcmFormat& a, const PcmFormat& b);

// Builds the 16 kHz, 16-bit signed LE mono PCM format required by Bistre STT/Live Voice.
PcmFormat BuildTargetCapturePcmFormat();

// Parses a RIFF/WAVE buffer supporting PCM (8/16/24/32-bit), IEEE float (32-bit),
// and WAVE_FORMAT_EXTENSIBLE (PCM or IEEE float subformat).
bool ParseWavBuffer(const uint8_t* data,
                    size_t size,
                    ParsedWavBuffer* out,
                    std::string* error_detail);

// Converts an interleaved PCM/float buffer from `src_fmt` to `dst_fmt`, handling
// sample-format conversion, channel remixing, and linear sample-rate conversion.
bool ConvertPcmToFormat(const PcmFormat& src_fmt,
                        const uint8_t* src_data,
                        size_t src_bytes,
                        const PcmFormat& dst_fmt,
                        std::vector<uint8_t>* out);

// Stateful capture resampler that converts arbitrary WASAPI shared-mode MixFormat
// packets (any channel count, sample rate, PCM8/16/24/32 or IEEE float32) into
// continuous 16 kHz, 16-bit signed LE mono PCM without packet-boundary clicks.
class StreamingCaptureResampler {
 public:
  bool Reset(const PcmFormat& input_format, uint32_t output_rate = 16000);

  // Appends `frame_count` frames from `data` (or silence if `silent` is true)
  // and appends resulting 16-bit mono PCM bytes to `out_pcm`.
  void ProcessFrames(const uint8_t* data,
                     size_t frame_count,
                     bool silent,
                     std::vector<uint8_t>* out_pcm);

  const PcmFormat& input_format() const { return input_format_; }
  uint32_t output_rate() const { return output_rate_; }

 private:
  PcmFormat input_format_{};
  uint32_t output_rate_ = 16000;
  double step_ = 1.0;
  double phase_ = 0.0;
  float prev_sample_ = 0.0f;
  bool has_prev_ = false;
  std::vector<float> mono_scratch_;
};

#endif  // RUNNER_HOST_AUDIO_PCM_H_
