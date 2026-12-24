#ifndef RUNNER_HOST_AUDIO_CHANNEL_H_
#define RUNNER_HOST_AUDIO_CHANNEL_H_

#include <flutter/encodable_value.h>
#include <flutter/method_call.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>
#include <windows.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "host_audio.h"
#include "host_speech.h"

// Shared `bistre/desktop_host` audio and speech handler bridging one `HostAudio`
// and one `HostSpeech` instance across both `FlutterWindow` and `QuickAskWindow`.
// Marshals worker-thread callbacks onto the Win32 UI thread via a message-only HWND.
class HostAudioChannel {
 public:
  explicit HostAudioChannel(std::function<void()> on_stop_extra = nullptr);
  ~HostAudioChannel();
  HostAudioChannel(const HostAudioChannel&) = delete;
  HostAudioChannel& operator=(const HostAudioChannel&) = delete;

  // Returns true if `method` is routed to HostAudioChannel.
  static bool HandlesMethod(const std::string& method);

  // Handles `startMicCapture`, `stopMicCapture`, `playWavBytes`, `speakTextAloud`,
  // and `stopAudioPlayback`. Returns true if the method was handled.
  bool TryHandleMethodCall(
      flutter::MethodChannel<flutter::EncodableValue>* channel,
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>& result);

  // Detaches a window's channel before it is destroyed so no callbacks invoke it.
  void DetachChannel(flutter::MethodChannel<flutter::EncodableValue>* channel);

  void StopAll();
  void Shutdown();

 private:
  struct PendingCall {
    flutter::MethodChannel<flutter::EncodableValue>* owner = nullptr;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  };

  struct CompletedCall {
    uint64_t id = 0;
    AudioResult outcome;
  };

  struct SpeechDone {
    uint32_t generation = 0;
    bool ok = false;
  };

  static LRESULT CALLBACK MessageWndProc(HWND hwnd,
                                         UINT message,
                                         WPARAM wparam,
                                         LPARAM lparam) noexcept;
  bool EnsureDispatchWindow();
  HostAudio* EnsureAudio();
  HostSpeech* EnsureSpeech();
  void PostDispatch();
  void DrainOnUiThread();

  uint64_t RegisterPending(
      flutter::MethodChannel<flutter::EncodableValue>* owner,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void ResolvePending(uint64_t id, const AudioResult& outcome);
  void EnqueueCompletion(uint64_t id, const AudioResult& outcome);
  void EnqueueMicChunk(std::vector<uint8_t> pcm);
  void EnqueueSpeechDone(uint32_t generation, bool ok);
  void StopSpeakingOnUiThread();

  std::function<void()> on_stop_extra_;
  std::unique_ptr<HostAudio> audio_;
  std::unique_ptr<HostSpeech> speech_;
  HWND msg_hwnd_ = nullptr;
  std::atomic<bool> shutting_down_{false};

  flutter::MethodChannel<flutter::EncodableValue>* active_mic_channel_ = nullptr;
  uint64_t next_call_id_ = 1;
  std::unordered_map<uint64_t, PendingCall> pending_calls_;

  uint32_t active_speech_gen_ = 0;
  flutter::MethodChannel<flutter::EncodableValue>* speech_owner_ = nullptr;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> pending_speech_;

  std::mutex queue_mutex_;
  std::deque<CompletedCall> completed_calls_;
  std::deque<std::vector<uint8_t>> mic_chunks_;
  std::deque<SpeechDone> speech_completions_;
};

#endif  // RUNNER_HOST_AUDIO_CHANNEL_H_
