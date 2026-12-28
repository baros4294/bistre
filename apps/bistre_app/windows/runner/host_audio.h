#ifndef RUNNER_HOST_AUDIO_H_
#define RUNNER_HOST_AUDIO_H_

#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>

#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "host_audio_pcm.h"

struct AudioResult {
  bool ok = false;
  HRESULT hr = S_OK;
  std::string stage;
  std::string message;

  static AudioResult Ok() {
    AudioResult r;
    r.ok = true;
    r.hr = S_OK;
    return r;
  }

  static AudioResult Fail(const char* fail_stage,
                          HRESULT code,
                          const std::string& detail = std::string());
};

// Formats an HRESULT as an uppercase 0xXXXXXXXX hex string.
std::string FormatHResultHex(HRESULT hr);

// Returns true for WASAPI errors that warrant reopening the endpoint once.
bool IsRecoverableWasapiError(HRESULT hr);

// Builds the 16 kHz, 16-bit, mono PCM WAVEFORMATEX descriptor.
WAVEFORMATEX BuildCaptureWaveFormat();

// Converts a Windows WAVEFORMATEX / WAVEFORMATEXTENSIBLE descriptor to PcmFormat.
bool WaveFormatExToPcmFormat(const WAVEFORMATEX* wfx, PcmFormat* out);

// Validates a RIFF/WAVE buffer (PCM, IEEE float, or extensible) and extracts format + data.
AudioResult ParsePcmWav(const uint8_t* data, size_t size, ParsedWavBuffer* out);

// Shared classic-COM WASAPI audio service (shared-mode render + 16 kHz mono capture).
// Uses each endpoint's native MixFormat with in-process format conversion and resampling,
// eliminating dependence on AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM.
// All COM initialization (COINIT_MULTITHREADED) and WASAPI I/O run on dedicated
// worker threads so the Win32 UI message loop is never blocked.
class HostAudio {
 public:
  using EnumeratorFactory = HRESULT (*)(IMMDeviceEnumerator** out_enumerator);
  using ResultCallback = std::function<void(const AudioResult&)>;
  using PcmChunkCallback = std::function<void(std::vector<uint8_t>)>;

  static constexpr size_t kMicChunkBytes = 3200;  // 100 ms @ 16 kHz, 16-bit mono PCM
  static constexpr size_t kMaxQueuedWavChunks = 256;

  explicit HostAudio(EnumeratorFactory enumerator_factory = nullptr);
  ~HostAudio();
  HostAudio(const HostAudio&) = delete;
  HostAudio& operator=(const HostAudio&) = delete;

  // Verifies WASAPI COM MTA activation (MMDeviceEnumerator) on a worker thread.
  AudioResult ProbeWasapiComActivation() const;

  // Parses and queues a WAV clip for shared-mode WASAPI playback.
  // - When `wait_for_completion` is false, `on_complete` fires once the stream opens,
  //   pre-fills its initial buffer, and starts (or fails) while playback finishes async.
  // - When `wait_for_completion` is true, `on_complete` fires after the render buffer drains.
  void PlayWavBytes(const std::vector<uint8_t>& wav,
                    bool wait_for_completion,
                    ResultCallback on_complete);

  // Stops any active or queued WAV playback and resolves pending completions cleanly.
  void StopPlayback();

  // Starts 16 kHz 16-bit mono PCM capture on the default or first active input endpoint.
  // `on_started` receives the open/start outcome; `on_chunk` receives 100 ms PCM chunks.
  void StartMicCapture(ResultCallback on_started, PcmChunkCallback on_chunk);

  // Stops any active microphone capture and suppresses further chunk callbacks.
  void StopMicCapture();

  // Stops all streams and joins worker threads. Safe to call multiple times.
  void Shutdown();

 private:
  struct RenderStream {
    IAudioClient* client = nullptr;
    IAudioRenderClient* render = nullptr;
    UINT32 buffer_frames = 0;
    PcmFormat format{};
    bool use_event = true;
    DWORD poll_ms = 10;
    bool started = false;
  };

  struct CaptureStream {
    IAudioClient* client = nullptr;
    IAudioCaptureClient* capture = nullptr;
    PcmFormat format{};
    bool use_event = true;
    DWORD poll_ms = 10;
  };

  struct RenderItem {
    uint32_t generation = 0;
    PcmFormat format{};
    std::vector<uint8_t> pcm;
    bool wait_for_completion = false;
    ResultCallback on_complete;
  };

  struct CaptureRequest {
    uint32_t generation = 0;
    ResultCallback on_started;
    PcmChunkCallback on_chunk;
  };

  HRESULT CreateEnumerator(IMMDeviceEnumerator** out_enumerator) const;
  AudioResult SelectAudioEndpoint(IMMDeviceEnumerator* enumerator,
                                  EDataFlow flow,
                                  IMMDevice** out_device) const;
  AudioResult InitializeSharedClient(IMMDevice* device,
                                     const PcmFormat& fallback_format,
                                     HANDLE audio_event,
                                     const char* activate_stage,
                                     const char* init_stage,
                                     IAudioClient** out_client,
                                     PcmFormat* out_format,
                                     bool* out_use_event,
                                     DWORD* out_poll_ms) const;
  AudioResult OpenRenderStream(IMMDeviceEnumerator* enumerator,
                               const PcmFormat& clip_format,
                               HANDLE audio_event,
                               RenderStream* out_stream) const;
  AudioResult OpenCaptureStream(IMMDeviceEnumerator* enumerator,
                                HANDLE audio_event,
                                CaptureStream* out_stream) const;

  void RenderWorkerLoop();
  void CaptureWorkerLoop();
  bool IsRenderCancelled(uint32_t generation) const;
  bool IsCaptureCancelled(uint32_t generation) const;

  EnumeratorFactory enumerator_factory_ = nullptr;

  mutable std::mutex render_mutex_;
  std::condition_variable render_cv_;
  HANDLE render_stop_event_ = nullptr;
  std::thread render_thread_;
  bool render_thread_started_ = false;
  bool render_shutdown_ = false;
  std::atomic<uint32_t> render_generation_{0};
  std::deque<RenderItem> render_queue_;

  mutable std::mutex capture_mutex_;
  std::condition_variable capture_cv_;
  HANDLE capture_stop_event_ = nullptr;
  std::thread capture_thread_;
  bool capture_thread_started_ = false;
  bool capture_shutdown_ = false;
  std::atomic<uint32_t> capture_generation_{0};
  bool has_capture_request_ = false;
  CaptureRequest pending_capture_;
};

#endif  // RUNNER_HOST_AUDIO_H_
