#ifndef RUNNER_HOST_MEDIA_H_
#define RUNNER_HOST_MEDIA_H_

#include <windows.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

#include <vector>

#include "host_error.h"

struct MediaCallbackState;

struct HostMediaCallbacks {
  std::function<void(const std::string& detail)> on_failed;
  std::function<void(int64_t position_ms, int64_t duration_ms, bool is_playing)>
      on_progress;
  std::function<void()> on_completed;
};

struct HostAudioProbeResult {
  bool ok = false;
  int64_t duration_ms = 0;
  std::vector<double> bars;
  HostError error;
};

// Plays one local sound or video file at a time with the Media Foundation Media Engine. A
// video shows in its own window owned by Bistre's (Space pauses, Esc closes); the end of the
// file, Stop, or closing that window ends playback. Lives on the UI thread; callbacks run
// there on progress, completion, or decode failure.
class HostMedia {
 public:
  explicit HostMedia(HostMediaCallbacks callbacks);
  ~HostMedia();
  HostMedia(const HostMedia&) = delete;
  HostMedia& operator=(const HostMedia&) = delete;

  // Starts `path`; returns false and populates `out_error` when Media Foundation
  // cannot start it.
  bool Play(HWND owner,
            const std::wstring& path,
            const std::wstring& title,
            bool video,
            int64_t start_position_ms = 0,
            double playback_rate = 1.0,
            HostError* out_error = nullptr);
  bool Pause();
  bool Resume();
  bool Seek(int64_t position_ms);
  bool SetRate(double rate);
  void Stop();

  // Probes `path` on a background thread and invokes `on_done` with decoded duration
  // and normalized amplitude peaks.
  static void ProbeAudioFileAsync(
      const std::wstring& path,
      int bar_count,
      std::function<void(HostAudioProbeResult)> on_done);

 private:
  static LRESULT CALLBACK EventProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam);
  static LRESULT CALLBACK VideoProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam);
  void OnEngineEvent(DWORD event, uint32_t generation);
  void EmitProgress();
  void StartProgressTimer();
  void StopProgressTimer();
  void FitVideoWindow();
  void UpdateVideoRect();

  HostMediaCallbacks callbacks_;
  std::shared_ptr<MediaCallbackState> callback_state_;
  HWND event_window_ = nullptr;
  HWND video_window_ = nullptr;
  struct IMFMediaEngine* engine_ = nullptr;
  bool mf_started_ = false;
  uint32_t generation_ = 0;
  int64_t pending_start_position_ms_ = 0;
  double playback_rate_ = 1.0;
};

#endif  // RUNNER_HOST_MEDIA_H_
