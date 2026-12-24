#ifndef RUNNER_HOST_AUDIO_H_
#define RUNNER_HOST_AUDIO_H_

#include <windows.h>

#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// Native Windows WASAPI audio engine (with WinMM fallback) for:
// 1. Queued WAV playback (notification chimes, Read Aloud TTS, Live Voice streams)
// 2. Live microphone capture normalized to 16 kHz, 16-bit signed, mono PCM
// Runs on dedicated worker threads so playback and capture never depend on
// CALLBACK_WINDOW message routing or block the Flutter UI thread.
class HostAudio {
 public:
  using MicChunkCallback = std::function<void(std::vector<uint8_t>)>;

  HostAudio(HWND notify_hwnd,
            UINT play_done_msg,
            MicChunkCallback on_mic_chunk);
  ~HostAudio();
  HostAudio(const HostAudio&) = delete;
  HostAudio& operator=(const HostAudio&) = delete;

  // Parses and queues a WAV buffer for sequential playback. If `completion_id`
  // is non-zero, `play_done_msg` is posted (`WPARAM = completion_id`,
  // `LPARAM = 1` on success, `0` on failure) once the chunk finishes or stops.
  bool QueueWav(const std::vector<uint8_t>& wav, uint32_t completion_id);
  void StopPlayback();

  // Starts microphone capture and blocks briefly until the capture device
  // opens or fails. Emits 100 ms (3200-byte) 16 kHz 16-bit mono PCM chunks.
  bool StartMicCapture();
  void StopMicCapture();

  std::string LastError() const;
  void Shutdown();

 private:
  struct QueuedWav {
    std::vector<uint8_t> raw_wav;
    uint32_t completion_id = 0;
  };

  void PlaybackWorkerLoop();
  bool PlayChunkWasapi(const QueuedWav& item, uint64_t generation);
  bool PlayChunkWinmmFallback(const QueuedWav& item, uint64_t generation);
  void NotifyPlayDone(uint32_t completion_id, bool ok);

  void CaptureWorkerMain(bool* out_started,
                         std::mutex* start_mutex,
                         std::condition_variable* start_cv,
                         bool* start_ready);
  bool RunWasapiCapture(bool* out_started,
                        std::mutex* start_mutex,
                        std::condition_variable* start_cv,
                        bool* start_ready);
  bool RunWinmmCaptureFallback(bool* out_started,
                               std::mutex* start_mutex,
                               std::condition_variable* start_cv,
                               bool* start_ready);
  void SetLastError(const std::string& detail);

  HWND notify_hwnd_ = nullptr;
  UINT play_done_msg_ = 0;
  MicChunkCallback on_mic_chunk_;

  mutable std::mutex error_mutex_;
  std::string last_error_;

  // Playback worker state.
  std::mutex play_mutex_;
  std::condition_variable play_cv_;
  HANDLE play_stop_event_ = nullptr;
  std::thread play_thread_;
  bool play_thread_started_ = false;
  bool play_shutdown_ = false;
  uint64_t play_generation_ = 0;
  std::deque<QueuedWav> play_queue_;

  // Capture worker state.
  std::mutex mic_lifecycle_mutex_;
  HANDLE mic_stop_event_ = nullptr;
  std::thread mic_thread_;
};

#endif  // RUNNER_HOST_AUDIO_H_
