#ifndef RUNNER_AUDIO_PCM_H_
#define RUNNER_AUDIO_PCM_H_

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace bistre_audio {

enum class SampleEncoding {
  kPcmInt,
  kIeeeFloat,
};

struct PcmFormat {
  SampleEncoding encoding = SampleEncoding::kPcmInt;
  uint16_t channels = 1;
  uint32_t sample_rate = 16000;
  uint16_t bits_per_sample = 16;

  uint32_t BytesPerSample() const noexcept {
    return static_cast<uint32_t>(bits_per_sample / 8);
  }
  uint32_t FrameBytes() const noexcept {
    return static_cast<uint32_t>(channels) * BytesPerSample();
  }
  bool IsValid() const noexcept;
};

struct ParsedWav {
  PcmFormat format;
  size_t data_offset = 0;
  size_t data_length = 0;
};

// Parses a RIFF/WAVE buffer supporting PCM (8/16/24/32-bit), 32-bit IEEE Float,
// and WAVE_FORMAT_EXTENSIBLE (PCM or IEEE Float subformats). Skips unknown chunks.
bool ParseWavBuffer(const std::vector<uint8_t>& wav,
                    ParsedWav* out,
                    std::string* error);

// Converts interleaved PCM or float32 audio between arbitrary sample rates,
// channel counts, and supported encodings (PCM8/16/24/32 <-> Float32 / PCM16 / PCM32).
bool ConvertAudioToTargetFormat(const uint8_t* src,
                                size_t src_bytes,
                                const PcmFormat& src_fmt,
                                const PcmFormat& dst_fmt,
                                std::vector<uint8_t>* out,
                                std::string* error);

// Formats a Win32 HRESULT or MMRESULT code into a compact diagnostic string.
std::string FormatErrorCode(const char* step, uint32_t code);

enum class DictationLifecycle {
  kIdle,
  kPending,
  kActive,
  kStopping,
};

enum class DictationStartStatus {
  kStarted,
  kBusy,
  kShutdown,
};

struct DictationStopResult {
  bool was_pending = false;
  bool was_active = false;
  uint32_t cancelled_generation = 0;
};

// Pure state machine governing Windows dictation lifecycle transitions so
// busy/teardown states are never collapsed into user-cancelled outcomes.
class DictationStateMachine {
 public:
  DictationStartStatus BeginStart(uint32_t* out_generation);
  bool WorkerClaim(uint32_t* out_generation);
  void WorkerFinish();
  DictationStopResult RequestStop();
  void Shutdown();

  bool IsBusy() const noexcept {
    return state_ == DictationLifecycle::kPending ||
           state_ == DictationLifecycle::kActive ||
           state_ == DictationLifecycle::kStopping;
  }
  DictationLifecycle State() const noexcept { return state_; }
  uint32_t Generation() const noexcept { return generation_; }

 private:
  DictationLifecycle state_ = DictationLifecycle::kIdle;
  bool shutdown_ = false;
  uint32_t generation_ = 0;
  uint32_t pending_generation_ = 0;
};

}  // namespace bistre_audio

#endif  // RUNNER_AUDIO_PCM_H_
