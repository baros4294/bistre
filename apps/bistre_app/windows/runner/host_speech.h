#ifndef RUNNER_HOST_SPEECH_H_
#define RUNNER_HOST_SPEECH_H_

#include <windows.h>

#include <condition_variable>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

#include "host_error.h"

// Thin serialized SAPI system TTS (`ISpVoice`) worker so stop/restart calls never
// contend, overlap, or re-enter COM STA on the Flutter UI thread.
class HostSpeech {
 public:
  using CompletionCallback = std::function<
      void(uint32_t generation, bool ok, std::optional<HostError> error)>;

  explicit HostSpeech(CompletionCallback on_done);
  ~HostSpeech();
  HostSpeech(const HostSpeech&) = delete;
  HostSpeech& operator=(const HostSpeech&) = delete;

  // Cancels any active speech and queues `text`; returns a non-zero generation token
  // passed back to `on_done` when the utterance completes or fails. Populates `out_error`
  // if the worker cannot accept the utterance.
  uint32_t Speak(const std::wstring& text, HostError* out_error = nullptr);
  void StopSpeaking();
  void Shutdown();

 private:
  void TtsWorkerLoop();

  CompletionCallback on_done_;

  mutable std::mutex tts_mutex_;
  std::condition_variable tts_cv_;
  HANDLE tts_cancel_event_ = nullptr;
  std::thread tts_thread_;
  bool tts_thread_started_ = false;
  bool tts_shutdown_ = false;
  uint32_t tts_generation_ = 0;
  bool tts_has_pending_ = false;
  uint32_t tts_pending_gen_ = 0;
  std::wstring tts_pending_text_;
};

#endif  // RUNNER_HOST_SPEECH_H_
